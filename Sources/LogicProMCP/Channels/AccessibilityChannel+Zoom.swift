@preconcurrency import ApplicationServices
import Foundation

extension AccessibilityChannel {
    /// The Tracks area's own Horizontal or Vertical Zoom slider, level 1 (out) to 10 (in). An open
    /// editor carries sliders of the same names in the same window (measured on Logic 13.0).
    /// The original header's split-view body and the slider toolbar must be direct
    /// siblings in the same Tracks area. A shared outer group is not Arrange identity.
    static func defaultSetZoomLevel(
        params: [String: String],
        runtime: AXLogicProElements.Runtime = .production
    ) -> ChannelResult {
        let axis = params["axis"] ?? "horizontal"
        func refused(_ reason: String) -> ChannelResult {
            .error(HonestContract.encodeStateC(error: .invalidParams, hint: reason,
                extras: ["operation": "nav.set_zoom", "axis": axis, "write_attempted": false]))
        }
        guard axis == "horizontal" || axis == "vertical",
              let text = params["level"], let level = Int(text), (1...10).contains(level) else {
            return refused("set_zoom requires level 1..10 and axis horizontal or vertical")
        }
        let label = axis == "vertical" ? AXLocalePolicy.verticalZoomSlider : AXLocalePolicy.horizontalZoomSlider
        func owned() -> Bool {
            do { try SessionPopulationObservation.requireOwnedAcquisition(); return true }
            catch { return false }
        }
        func attribute<T>(_ element: AXUIElement, _ name: String) -> T? {
            guard owned() else { return nil }
            return AXHelpers.getAttribute(element, name, runtime: runtime.ax)
        }
        func scalar(_ element: AXUIElement, _ name: String) -> Double? {
            guard let value: NSNumber = attribute(element, name),
                  CFGetTypeID(value) != CFBooleanGetTypeID(), value.doubleValue.isFinite else { return nil }
            return value.doubleValue
        }
        guard owned(), let app = AXLogicProElements.appRoot(runtime: runtime),
              let window: AXUIElement = attribute(app, kAXMainWindowAttribute as String),
              let role: String = attribute(window, kAXRoleAttribute as String), role == (kAXWindowRole as String),
              let document: String = attribute(window, kAXDocumentAttribute as String), !document.isEmpty else {
            return refused("Original project window or mutation ownership unavailable")
        }
        func windowHeld() -> Bool {
            guard owned(), let currentApp = AXLogicProElements.appRoot(runtime: runtime), CFEqual(currentApp, app),
                  let current: AXUIElement = attribute(app, kAXMainWindowAttribute as String),
                  CFEqual(current, window), let currentDocument: String = attribute(window, kAXDocumentAttribute as String)
            else { return false }
            return currentDocument == document
        }
        // Require reciprocal native ancestry all the way to this original window.
        func ancestors(_ element: AXUIElement) -> [AXUIElement]? {
            var child = element, path: [AXUIElement] = []
            for _ in 0..<32 {
                guard let parent: AXUIElement = attribute(child, kAXParentAttribute as String),
                      !path.contains(where: { CFEqual($0, parent) }), owned(),
                      case .success(let children) = AXHelpers.childrenResult(parent, runtime: runtime.ax),
                      children.filter({ CFEqual($0, child) }).count == 1 else { return nil }
                if CFEqual(parent, window) { return path }
                path.append(parent)
                child = parent
            }
            return nil
        }
        func locate() -> AXUIElement? {
            guard windowHeld(),
                  case .read(let headers) = AXLogicProElements.allTrackHeadersVerifiedRead(in: window, runtime: runtime),
                  let header = headers.first, let headerPath = ancestors(header) else { return nil }
            // Observed native structure: header rail -> scroll area -> split group(s)
            // -> body group -> area group; zoom -> toolbar group -> SAME area.
            // Neither a title match nor an arbitrary common ancestor proves this.
            var splitIndex: Int?
            for (index, ancestor) in headerPath.enumerated() {
                guard let role: String = attribute(ancestor, kAXRoleAttribute as String) else { return nil }
                if role == (kAXSplitGroupRole as String) {
                    splitIndex = index
                } else if splitIndex != nil {
                    break
                }
            }
            guard let splitIndex, splitIndex + 2 < headerPath.count,
                  let bodyRole: String = attribute(headerPath[splitIndex + 1], kAXRoleAttribute as String),
                  bodyRole == (kAXGroupRole as String),
                  let areaRole: String = attribute(headerPath[splitIndex + 2], kAXRoleAttribute as String),
                  areaRole == (kAXGroupRole as String) else { return nil }
            // Only this area's own toolbars are read: an open editor keeps its sliders in its own area.
            let area = headerPath[splitIndex + 2]
            guard case .success(let toolbars) = AXHelpers.childrenResult(area, runtime: runtime.ax) else { return nil }
            var candidates: [AXUIElement] = []
            for toolbar in toolbars where attribute(toolbar, kAXRoleAttribute as String) == (kAXGroupRole as String) {
                guard case .success(let controls) = AXHelpers.childrenResult(toolbar, runtime: runtime.ax) else { return nil }
                for control in controls {
                    guard owned(), attribute(control, kAXRoleAttribute as String) == (kAXSliderRole as String) else { continue }
                    switch AXHelpers.getAttributeResult(control, kAXDescriptionAttribute as String, runtime: runtime.ax)
                        as Result<String?, AXHelpers.AXStatusError> {
                    case .success(let text): guard let text, label.matches(text) else { continue }
                    case .failure(let error) where error.isDefinitiveAbsence: continue
                    case .failure: return nil
                    }
                    // A slider of this name that does not name its toolbar as its parent leaves open which one is meant.
                    guard let parent: AXUIElement = attribute(control, kAXParentAttribute as String),
                          CFEqual(parent, toolbar) else { return nil }
                    candidates.append(control)
                }
            }
            guard candidates.count == 1, windowHeld() else { return nil }
            return candidates[0]
        }
        guard let slider = locate(), scalar(slider, kAXMinValueAttribute as String) == 0,
              scalar(slider, kAXMaxValueAttribute as String) == 1,
              let before = scalar(slider, kAXValueAttribute as String), (0...1).contains(before), owned(),
              AXHelpers.isAttributeSettable(slider, kAXValueAttribute as String, runtime: runtime.ax) == true else {
            return refused("A unique, writable \(label.canonical) slider of the Tracks area could not be verified")
        }
        let target = Double(level - 1) / 9.0
        guard let deciding = locate(), CFEqual(deciding, slider),
              scalar(slider, kAXValueAttribute as String) == before,
              scalar(slider, kAXMinValueAttribute as String) == 0,
              scalar(slider, kAXMaxValueAttribute as String) == 1, windowHeld(), owned() else {
            return refused("The \(label.canonical) slider changed before the write")
        }
        // Logic keeps a Float: level 8 reads one step below Float(7/9), level 4 one step above
        // Float(3/9). So the step is counted from the Float, not from the exact Double request.
        // How exactly the horizontal slider lands has not been measured; 0.02 is its old tolerance.
        let precision = axis == "vertical" ? Double(Float(target).ulp) : 0.02
        func landed(_ value: Double) -> Bool {
            axis == "vertical" ? abs(Double(Float(value)) - Double(Float(target))) <= precision : abs(value - target) <= precision
        }
        let alreadyAtTarget = landed(before)
        let acknowledged = alreadyAtTarget || AXValueExtractors.setSliderValue(slider, target, runtime: runtime.ax)
        if !alreadyAtTarget {
            _ = ReadbackPoll.until(bound: 500_000) {
                scalar(slider, kAXValueAttribute as String).map(landed) ?? false
            }
        }
        let controlHeld = locate().map { CFEqual($0, slider) } == true && windowHeld()
        let after = controlHeld ? scalar(slider, kAXValueAttribute as String) : nil
        let held = controlHeld && windowHeld()
        let extras: [String: Any] = ["operation": "nav.set_zoom", "axis": axis, "level": level,
            "requested": target, "observed_before": before, "observed": after ?? NSNull(),
            "observed_after": after ?? NSNull(), "verify_source": "ax_zoom_slider",
            "write_attempted": !alreadyAtTarget, "write_acknowledged": acknowledged,
            "readback_tolerance": precision]
        if acknowledged, held, let after, (0...1).contains(after), landed(after) {
            return .success(HonestContract.encodeStateA(extras: extras))
        }
        return .success(HonestContract.encodeStateB(
            reason: after == nil || !held ? .readbackUnavailable : .readbackMismatch, extras: extras))
    }
}
