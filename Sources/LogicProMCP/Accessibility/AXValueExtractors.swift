import ApplicationServices
import Foundation

/// Extract typed values from AX elements.
/// These handle the various ways Logic Pro represents values in its AX tree.
enum AXValueExtractors {
    /// Extract a numeric value from a slider (volume fader, pan knob, etc.)
    /// Returns the AXValue as a Double, or nil if unavailable.
    static func extractSliderValue(_ element: AXUIElement, runtime: AXHelpers.Runtime = .production) -> Double? {
        guard let value = AXHelpers.getValue(element, runtime: runtime) else { return nil }
        // AXSlider values can come as NSNumber or CFNumber
        if let number = value as? NSNumber {
            return number.doubleValue
        }
        // Try string-based value and parse
        if let str = value as? String, let parsed = Double(str) {
            return parsed
        }
        return nil
    }

    /// Read an AX slider's `AXValueDescription` — the human-readable, unit-bearing
    /// rendering of its value (e.g. Logic plugin-window Threshold reads "60 %").
    /// Returns nil when the attribute is absent. Verified-plugin readback (R6
    /// step 12) surfaces this verbatim as `observed_display`.
    static func extractValueDescription(_ element: AXUIElement, runtime: AXHelpers.Runtime = .production) -> String? {
        AXHelpers.getAttribute(element, kAXValueDescriptionAttribute, runtime: runtime)
    }

    /// Set an AX slider's `AXValue` to `value`. Logic plugin-window parameter
    /// sliders accept a numeric `AXValue` write (T0 spike: `set AXValue 60`
    /// lands and reads back). Returns true on a successful AX write. The value is
    /// bridged to `NSNumber` so it crosses the `CFTypeRef` boundary the same way
    /// the live AX API expects.
    @discardableResult
    static func setSliderValue(
        _ element: AXUIElement,
        _ value: Double,
        runtime: AXHelpers.Runtime = .production
    ) -> Bool {
        AXHelpers.setAttribute(element, kAXValueAttribute, NSNumber(value: value), runtime: runtime)
    }

    /// Extract a text value from a static text or text field element.
    /// Used for tempo display, position readout, track names, etc.
    static func extractTextValue(_ element: AXUIElement, runtime: AXHelpers.Runtime = .production) -> String? {
        // Try kAXValueAttribute first (text fields, static text)
        if let value = AXHelpers.getValue(element, runtime: runtime) as? String {
            return value
        }
        // Fallback to kAXTitleAttribute
        return AXHelpers.getTitle(element, runtime: runtime)
    }

    /// Extract a boolean state from a button or checkbox element.
    /// For toggle buttons (mute, solo, arm, cycle, metronome), the value
    /// indicates pressed/active state.
    static func extractButtonState(_ element: AXUIElement, runtime: AXHelpers.Runtime = .production) -> Bool? {
        switch extractButtonStateResult(element, runtime: runtime) {
        case let .success(observed):
            return observed
        case .failure:
            return nil
        }
    }

    /// Status-preserving checkbox/button state reader. A failed AXValue read is
    /// distinct from a readable absent, mixed, or malformed value; writers that
    /// decide whether to compensate must surface that distinction rather than
    /// treating it as an observed state.
    static func extractButtonStateResult(
        _ element: AXUIElement,
        runtime: AXHelpers.Runtime = .production
    ) -> Result<Bool?, AXHelpers.AXStatusError> {
        let value: AnyObject?
        switch AXHelpers.getAttributeResult(
            element,
            kAXValueAttribute as String,
            runtime: runtime
        ) as Result<AnyObject?, AXHelpers.AXStatusError> {
        case let .success(observed):
            value = observed
        case let .failure(error) where error.isDefinitiveAbsence:
            // A checkbox with no AXValue cannot establish a Boolean state,
            // but `noValue` / `attributeUnsupported` are still an observed
            // absent attribute rather than a transport/read failure.
            value = nil
        case let .failure(error):
            return .failure(error)
        }
        return .success(buttonState(from: value))
    }

    /// Single and paired AX reads must agree on mixed and malformed states.
    static func buttonState(from value: AnyObject?) -> Bool? {
        guard let value else { return nil }
        // Toggle buttons typically report 0/1 as NSNumber. Do not use
        // `boolValue`: an AX checkbox may report 2 for its mixed state, which
        // is neither a confirmed on nor a confirmed off reading.
        if let number = value as? NSNumber {
            switch number.doubleValue {
            case 0:
                return false
            case 1:
                return true
            default:
                return nil
            }
        }
        if let bool = value as? Bool {
            return bool
        }
        // Some buttons use string "1"/"0". Unknown strings are not false.
        if let str = value as? String {
            switch str.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
            case "1", "true":
                return true
            case "0", "false":
                return false
            default:
                return nil
            }
        }
        return nil
    }

    /// Extract the selected state of an element.
    static func extractSelectedState(_ element: AXUIElement, runtime: AXHelpers.Runtime = .production) -> Bool? {
        guard let value: AnyObject = AXHelpers.getAttribute(element, kAXSelectedAttribute, runtime: runtime) else {
            return nil
        }
        guard let number = value as? NSNumber else { return nil }
        // Selection authorizes held-target navigation and restoration. A nonzero
        // number is not necessarily a Boolean selected state (for example 2 or
        // 0.9), so preserve malformed readback as unknown, not selected.
        switch number.doubleValue {
        case 0: return false
        case 1: return true
        default: return nil
        }
    }

    /// Extract slider range (min/max) for interpreting fader values.
    struct SliderRange {
        let min: Double
        let max: Double
    }

    static func extractSliderRange(_ element: AXUIElement, runtime: AXHelpers.Runtime = .production) -> SliderRange? {
        guard let minVal: AnyObject = AXHelpers.getAttribute(element, kAXMinValueAttribute, runtime: runtime),
              let maxVal: AnyObject = AXHelpers.getAttribute(element, kAXMaxValueAttribute, runtime: runtime),
              let min = (minVal as? NSNumber)?.doubleValue,
              let max = (maxVal as? NSNumber)?.doubleValue else {
            return nil
        }
        return SliderRange(min: min, max: max)
    }

    /// Normalize a unipolar Logic AX slider to 0.0...1.0 using its live
    /// AXMin/AXMax range. Logic Pro 12.2 exposes mixer faders as raw values
    /// like 70 in a 0...233 range, while the public MCP mixer contract uses
    /// normalized 0...1 values.
    static func extractNormalizedSliderValue(
        _ element: AXUIElement,
        runtime: AXHelpers.Runtime = .production
    ) -> Double? {
        guard let value = extractSliderValue(element, runtime: runtime),
              let range = extractSliderRange(element, runtime: runtime),
              range.max > range.min else {
            // Fail-closed (audit #17): without a usable range we cannot normalize,
            // so BOUND the raw reading to the widest valid slider contract this
            // primitive serves — [-1, 1] — instead of leaking an unbounded raw
            // value. This is the fallback for the bipolar `extractCenteredSliderValue`
            // (a rangeless pan slider reports its value already in the -1...1 pan
            // contract), so the bound MUST admit negatives; a [0, 1] clamp here
            // silently zeroed real left-pan readings.
            return extractSliderValue(element, runtime: runtime).map { min(max($0, -1.0), 1.0) }
        }
        let normalized = (value - range.min) / (range.max - range.min)
        return min(max(normalized, 0.0), 1.0)
    }

    /// Convert Logic's AX fader-position value into the public mixer volume
    /// contract used by `mixer.set_volume`. Logic's AX slider range is not a
    /// linear mirror of the MCU 14-bit fader position; live Logic 12.2 reads
    /// show a stable fader taper (e.g. MCP 0.4 reads as AX 70/233). Interpolate
    /// the observed taper so AX readback and `logic://mixer` speak the same
    /// units as mixer writes.
    static func extractLogicMixerFaderValue(
        _ element: AXUIElement,
        runtime: AXHelpers.Runtime = .production
    ) -> Double? {
        guard let value = extractSliderValue(element, runtime: runtime) else {
            return nil
        }
        guard let range = extractSliderRange(element, runtime: runtime),
              range.max > range.min else {
            // Fail-closed to the 0.0...1.0 mixer-volume contract (audit #17): an
            // already-normalized slider passes through unchanged (0.8 -> 0.8),
            // but a rangeless raw reading is clamped instead of leaking out of
            // contract.
            return min(max(value, 0.0), 1.0)
        }
        return logicMixerFaderValue(raw: value, range: range)
    }

    /// The public volume contract for ONE raw slider reading and a usable range. A caller that
    /// judges a landing on a raw value and reports a public one must derive both from the same
    /// reading, so this takes the raw value instead of reading the slider again.
    static func logicMixerFaderValue(raw value: Double, range: SliderRange) -> Double {
        let position = min(max((value - range.min) / (range.max - range.min), 0.0), 1.0)
        guard isLogicMixerRawFaderRange(range) else {
            return position
        }
        return logicMixerFaderPositionToContract(position)
    }

    private static func isLogicMixerRawFaderRange(_ range: SliderRange) -> Bool {
        range.min == 0.0 && range.max > 2.0
    }

    /// Convert the public `mixer.set_volume` contract value back into the live
    /// Logic 12 raw fader position so AX writes land at the intended level.
    static func logicMixerFaderContractToPosition(_ contract: Double) -> Double {
        let clamped = min(max(contract, 0.0), 1.0)
        let points: [(contract: Double, position: Double)] = [
            (0.0, 0.0),
            (0.2, 0.1072961373390558),
            (0.4, 70.0 / 233.0),
            (0.5, 0.4206008583690987),
            (0.6, 0.48497854077253216),
            (0.8, 0.8111587982832618),
            (1.0, 1.0),
        ]
        for index in 1..<points.count {
            let lower = points[index - 1]
            let upper = points[index]
            guard clamped <= upper.contract else { continue }
            let span = upper.contract - lower.contract
            guard span > 0 else { return upper.position }
            let ratio = (clamped - lower.contract) / span
            return lower.position + ratio * (upper.position - lower.position)
        }
        return 1.0
    }

    /// Logic's own volume grid: the mixer fader's `AXValue` is an integer in `0...233`
    /// (measured; the taper points above are on it). Two contract values are the same volume
    /// exactly when they name the same raw step, which is what an AX re-read can tell apart.
    static let logicMixerFaderRawMax = 233.0

    static func logicMixerFaderRawStep(_ contract: Double) -> Int {
        Int((logicMixerFaderContractToPosition(contract) * logicMixerFaderRawMax).rounded())
    }

    static func logicMixerFaderPositionToContract(_ position: Double) -> Double {
        let clamped = min(max(position, 0.0), 1.0)
        let points: [(position: Double, contract: Double)] = [
            (0.0, 0.0),
            (0.1072961373390558, 0.2),
            (70.0 / 233.0, 0.4),
            (0.4206008583690987, 0.5),
            (0.48497854077253216, 0.6),
            (0.8111587982832618, 0.8),
            (1.0, 1.0),
        ]
        for index in 1..<points.count {
            let lower = points[index - 1]
            let upper = points[index]
            guard clamped <= upper.position else { continue }
            let span = upper.position - lower.position
            guard span > 0 else { return upper.contract }
            let ratio = (clamped - lower.position) / span
            return lower.contract + ratio * (upper.contract - lower.contract)
        }
        return 1.0
    }

    /// #107: target raw AX value for a desired public mixer volume contract,
    /// for the `AXIncrement`/`AXDecrement` nudge writer and its #973 one-raw
    /// `AXValue` fine phase. Mirrors `setLogicMixerFaderValue`'s contract→raw math.
    static func logicMixerFaderContractToRaw(_ contract: Double, range: SliderRange) -> Double {
        let clamped = min(max(contract, 0.0), 1.0)
        let position = isLogicMixerRawFaderRange(range)
            ? logicMixerFaderContractToPosition(clamped)
            : clamped
        return range.min + position * (range.max - range.min)
    }

    /// #107: read a unipolar Logic track-header pan slider (live range 0...127,
    /// electrical center at the midpoint) as the public -1.0...1.0 pan contract.
    /// The header pan slider's `AXMinValue` is 0 (not negative), so the bipolar
    /// `extractCenteredSliderValue` can't be used here.
    static func headerPanContract(_ element: AXUIElement, range: SliderRange, runtime: AXHelpers.Runtime = .production) -> Double? {
        guard let raw = extractSliderValue(element, runtime: runtime) else { return nil }
        return headerPanContract(raw: raw, range: range)
    }

    /// `headerPanContract` for one raw reading already taken.
    static func headerPanContract(raw: Double, range: SliderRange) -> Double? {
        let center = (range.min + range.max) / 2.0
        let half = (range.max - range.min) / 2.0
        guard half > 0 else { return nil }
        return min(max((raw - center) / half, -1.0), 1.0)
    }

    /// Normalize a bipolar Logic AX slider to -1.0...1.0. Pan knobs in Logic
    /// 12.2 expose asymmetric integer ranges (-64...63); treating zero as
    /// the electrical center avoids surfacing a small false right-pan offset.
    static func extractCenteredSliderValue(
        _ element: AXUIElement,
        runtime: AXHelpers.Runtime = .production
    ) -> Double? {
        guard let value = extractSliderValue(element, runtime: runtime),
              let range = extractSliderRange(element, runtime: runtime),
              range.min < 0.0,
              range.max > 0.0 else {
            return extractNormalizedSliderValue(element, runtime: runtime)
        }
        return centeredSliderValue(raw: value, range: range)
    }

    /// `extractCenteredSliderValue` for one raw reading and a range that straddles zero.
    static func centeredSliderValue(raw value: Double, range: SliderRange) -> Double {
        if value == 0.0 { return 0.0 }
        if value < 0.0 {
            return max(value / abs(range.min), -1.0)
        }
        return min(value / range.max, 1.0)
    }

    /// `extractNormalizedSliderValue` for one raw reading and a usable range.
    static func normalizedSliderValue(raw value: Double, range: SliderRange) -> Double {
        min(max((value - range.min) / (range.max - range.min), 0.0), 1.0)
    }


    /// Read a track header and extract its basic state.
    ///
    /// WS3 AC2 (value-only honesty fix): `volume`/`pan`/`automationMode` now
    /// report the REAL track-header values instead of the fabricated
    /// `0.0`/`0.0`/`.off`. The public `TrackState` fields remain unchanged —
    /// they stay non-optional `Double`/`Double`/`AutomationMode` with no
    /// sentinel, no nullable, and no new enum case. Internal AX provenance is
    /// excluded from Codable output. On a rare AX-read failure each reader
    /// returns the SAME default the resource fabricated before this fix, so no
    /// new unreadable representation is introduced (the resource's existing
    /// `source`/`ax_occluded` fields already flag degraded reads). `volume`/`pan`
    /// use the identical header-fader readback the #107 write path uses, so
    /// `logic://tracks` and the mixer speak the same contract units.
    static func extractTrackState(
        from header: AXUIElement,
        index: Int,
        runtime: AXHelpers.Runtime = .production
    ) -> TrackState {
        // With no stop there is nothing to answer true, so the read is never cut short.
        extractTrackState(from: header, index: index, runtime: runtime, stoppingBeforeHelp: { false })
            ?? TrackState(id: index, name: "", type: .unknown)
    }

    /// #1079 review R2: the same read, asking `stop` once more right before the type inference
    /// reads AXHelp -- the read measured to end an inline rename -- and returning nil, with no help
    /// read, once it answers true. The header's other reads come first and do not end one.
    static func extractTrackState(
        from header: AXUIElement,
        index: Int,
        runtime: AXHelpers.Runtime = .production,
        observingStackChildren: (([AXUIElement], AXUIElement?) -> Void)? = nil,
        observingExposure: AXTrackBinding.Exposure? = nil,
        readingTypeHelp: Bool = true,
        stoppingBeforeHelp stop: () -> Bool
    ) -> TrackState? {
        let extractedName = extractTrackName(from: header, runtime: runtime, observingExposure: observingExposure)
        // #1040: a toggle that was not found, or whose value would not read, stays nil. These ended
        // in `?? false`, which published "off" for a control nobody had read; `extractTrackStackState`
        // below refuses the same move for the stack arrow.
        let muted = extractTrackButtonState(from: header, prefix: AXLocalePolicy.trackMuteButton.canonical, runtime: runtime, observingExposure: observingExposure)
        let soloed = extractTrackButtonState(from: header, prefix: AXLocalePolicy.trackSoloButton.canonical, runtime: runtime, observingExposure: observingExposure)
        // The arm is read from the control the arm write verifies against (#1020), not by keyword.
        let armed = AXLogicProElements.trackArmControl(in: header, ax: runtime, observingExposure: observingExposure)
            .flatMap { extractButtonState($0, runtime: runtime) }
        // Input Monitoring is read the way Mute and Solo are, through its own label set (#1040), and
        // is unread (nil) on the same terms.
        let inputMonitoring = extractTrackButtonState(from: header, prefix: AXLocalePolicy.trackInputMonitoringButton.canonical, runtime: runtime, observingExposure: observingExposure)
        let selected = extractSelectedState(header, runtime: runtime)
        let trackType: TrackType
        if readingTypeHelp {
            guard let inferred = inferTrackType(from: header, runtime: runtime, observingExposure: observingExposure, stoppingBeforeHelp: stop) else {
                return nil
            }
            trackType = inferred
        } else {
            // Native AXHelp reads move Logic's focus to the queried control.
            // Fresh population observation must not perform that UI mutation.
            // Omitted type evidence is unknown, never inferred from fewer signals.
            guard !stop() else { return nil }
            trackType = .unknown
        }
        let stack = extractTrackStackState(from: header, runtime: runtime, observingChildren: observingStackChildren)

        return TrackState(
            id: index,
            name: extractedName.name,
            type: trackType,
            isMuted: muted,
            isSoloed: soloed,
            isArmed: armed,
            isInputMonitoring: inputMonitoring,
            isSelected: selected ?? false,
            selectionReadback: selected,
            volume: extractTrackHeaderVolume(from: header, runtime: runtime, observingExposure: observingExposure),
            pan: extractTrackHeaderPan(from: header, runtime: runtime, observingExposure: observingExposure),
            automationMode: extractTrackAutomationMode(from: header, runtime: runtime, observingExposure: observingExposure),
            color: extractTrackColor(from: header, runtime: runtime),
            liveIdentityBacked: extractedName.liveIdentityBacked,
            isStackHeader: stack.isStackHeader,
            stackCollapsed: stack.collapsed
        )
    }

    /// What a track header's stack disclosure arrow says about it (#448).
    ///
    /// Logic draws an `AXDisclosureTriangle` on the main track of a track stack and nowhere else —
    /// its own help text on the element reads "Track stack disclosure arrow. Show or hide
    /// subtracks." Measured on Logic 12.3: exactly one of 46 layout items in the arrange window
    /// carried one, and disclosing that stack moved the arrangement 21 -> 44 -> 21 headers with
    /// `AXValue` tracking 0 -> 1 -> 0.
    ///
    /// The arrow is READ here and never driven. Its `AXPress` is inert: measured through System
    /// Events and through a direct in-process `AXUIElementPerformAction` alike, the call answers
    /// `.success` and the value does not move. Writing `AXValue` does nothing either — the
    /// attribute reports `settable: false`. Logic's own Edit menu entry is what actuates it.
    ///
    /// A header whose children cannot be read returns `(nil, nil)` rather than `false`: "this header
    /// did not answer" is not "this is not a stack", and publishing the second for the first is how
    /// an absence becomes a claim.
    static func extractTrackStackState(
        from header: AXUIElement,
        runtime: AXHelpers.Runtime = .production,
        observingChildren: (([AXUIElement], AXUIElement?) -> Void)? = nil
    ) -> (isStackHeader: Bool?, collapsed: Bool?) {
        switch AXHelpers.childrenResult(header, runtime: runtime) {
        case .failure:
            return (nil, nil)
        case .success(let children):
            var triangle: AXUIElement?
            // A child whose ROLE will not read is a child we cannot rule out. `getRole` collapses
            // every failure into `nil`, so using it here would let "this child did not answer" pass
            // as "this child is not a disclosure arrow" and publish `is_stack_header: false` for a
            // header nobody actually inspected — the same absence-into-claim this function exists to
            // refuse one level up.
            var aChildsRoleWouldNotRead = false
            for child in children {
                switch AXHelpers.getAttributeResult(
                    child, kAXRoleAttribute as String, runtime: runtime
                ) as Result<String?, AXHelpers.AXStatusError> {
                case .success(let role):
                    guard let role else {
                        aChildsRoleWouldNotRead = true
                        continue
                    }
                    if role == (kAXDisclosureTriangleRole as String) {
                        triangle = child
                    }
                case .failure:
                    aChildsRoleWouldNotRead = true
                }
                if triangle != nil { break }
            }
            observingChildren?(children, triangle)
            guard let triangle else {
                // No arrow among the children we could identify. That is only "not a stack main
                // track" if we could identify all of them.
                return aChildsRoleWouldNotRead ? (nil, nil) : (false, nil)
            }
            // `AXValue` reads exactly 0 collapsed / 1 expanded. Any other number is a value this
            // reader has no interpretation for, and reporting it as expanded — which is what a
            // truncating `intValue == 0` does to 2, to -1 and to 0.9 — would be an invention, not a
            // reading.
            switch AXHelpers.getAttributeResult(
                triangle, kAXValueAttribute as String, runtime: runtime
            ) as Result<AnyObject?, AXHelpers.AXStatusError> {
            case .success(let value):
                guard let number = value as? NSNumber else { return (true, nil) }
                switch number.doubleValue {
                case 0: return (true, true)
                case 1: return (true, false)
                default: return (true, nil)
                }
            case .failure:
                return (true, nil)
            }
        }
    }

    /// Real track-header volume as the public mixer contract (WS3 AC2). Reads
    /// the SAME per-track header fader the #107 write path drives, via
    /// `extractLogicMixerFaderValue`. Returns `0.0` (the pre-fix fabricated
    /// default) when the fader or its value is unreadable.
    private static func extractTrackHeaderVolume(
        from header: AXUIElement,
        runtime: AXHelpers.Runtime,
        observingExposure: AXTrackBinding.Exposure?
    ) -> Double {
        trackHeaderVolumeIfReadable(from: header, runtime: runtime, observingExposure: observingExposure) ?? 0.0
    }

    /// The header volume, or nil when the fader or its value does not read (#1687: a stack
    /// flatten must not certify a fabricated 0.0 as preserved).
    static func trackHeaderVolumeIfReadable(
        from header: AXUIElement, runtime: AXHelpers.Runtime, observingExposure: AXTrackBinding.Exposure? = nil
    ) -> Double? {
        guard let fader = AXLogicProElements.findVolumeFader(in: header, runtime: runtime, observingExposure: observingExposure) else { return nil }
        return extractLogicMixerFaderValue(fader, runtime: runtime)
    }

    /// Real track-header pan as the public -1.0...1.0 contract (WS3 AC2). Uses
    /// the same `headerPanContract` mapping as the #107 write-path readback.
    /// Returns `0.0` (center — the pre-fix fabricated default) when the pan
    /// slider, its range, or its value is unreadable.
    private static func extractTrackHeaderPan(
        from header: AXUIElement,
        runtime: AXHelpers.Runtime,
        observingExposure: AXTrackBinding.Exposure?
    ) -> Double {
        trackHeaderPanIfReadable(from: header, runtime: runtime, observingExposure: observingExposure) ?? 0.0
    }

    /// The header pan, or nil when the slider, its range or its value does not read (#1687).
    static func trackHeaderPanIfReadable(
        from header: AXUIElement, runtime: AXHelpers.Runtime, observingExposure: AXTrackBinding.Exposure? = nil
    ) -> Double? {
        guard let slider = AXLogicProElements.findPanControlInHeader(header, runtime: runtime, observingExposure: observingExposure),
              let range = extractSliderRange(slider, runtime: runtime),
              range.max > range.min else { return nil }
        return headerPanContract(slider, range: range, runtime: runtime)
    }

    static func extractTrackAutomationModeIfReadable(
        from header: AXUIElement,
        runtime: AXHelpers.Runtime,
        observingExposure: AXTrackBinding.Exposure? = nil
    ) -> AutomationMode? {
        let elements = AXHelpers.findAllDescendants(of: header, maxDepth: 4, runtime: runtime,
            observingChildren: { observingExposure?.observeChildren(element: $0, children: $1) })
        let candidates = elements.filter { element in
            let role = AXHelpers.getRole(element, runtime: runtime)
            observingExposure?.observeRole(element: element, role: role)
            guard role == (kAXGroupRole as String),
                  let description = AXHelpers.getDescription(element, runtime: runtime)?
                    .trimmingCharacters(in: .whitespacesAndNewlines),
                  !description.isEmpty else { return false }
            return AXLocalePolicy.automationModeContext.labels.contains { label in
                description.caseInsensitiveCompare(label) == .orderedSame
                    || description.range(
                        of: "\(label):",
                        options: [.anchored, .caseInsensitive]
                    ) != nil
                    || description.range(
                        of: "\(label) ",
                        options: [.anchored, .caseInsensitive]
                    ) != nil
            }
        }
        guard candidates.count == 1, let element = candidates.first else { return nil }

        let value: String? = AXHelpers.getAttribute(
            element,
            kAXValueAttribute,
            runtime: runtime
        )
        let fields = [
            AXHelpers.getDescription(element, runtime: runtime),
            AXHelpers.getTitle(element, runtime: runtime),
            value,
        ].compactMap { $0?.lowercased() }
        var observed: AutomationMode?
        let modes: [(AutomationMode, AXLocalePolicy.LabelSet)] = [
            (.write, AXLocalePolicy.automationModeWrite),
            (.trim, AXLocalePolicy.automationModeTrim),
            (.touch, AXLocalePolicy.automationModeTouch),
            (.latch, AXLocalePolicy.automationModeLatch),
            (.read, AXLocalePolicy.automationModeRead),
            (.off, AXLocalePolicy.automationModeOff),
        ]
        let separators = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-")).inverted
        for field in fields {
            for token in field.components(separatedBy: separators) where !token.isEmpty {
                // A compound mode has no plain-mode equivalent. Even a second
                // field naming its suffix cannot verify the plain mode.
                let parts = token.split(separator: "-")
                for (mode, labels) in modes where labels.labels.contains(where: { label in
                    parts.contains { $0.caseInsensitiveCompare(label) == .orderedSame }
                }) {
                    guard parts.count == 1, observed == nil || observed == mode else { return nil }
                    observed = mode
                }
            }
        }
        return observed
    }

    static func extractTrackAutomationMode(
        from header: AXUIElement,
        runtime: AXHelpers.Runtime,
        observingExposure: AXTrackBinding.Exposure? = nil
    ) -> AutomationMode {
        extractTrackAutomationModeIfReadable(from: header, runtime: runtime, observingExposure: observingExposure) ?? .off
    }

    /// Read transport bar elements and build a TransportState.
    /// Whether a value is separated the way a clock time is, in any locale Logic ships.
    ///
    /// `value.contains(":")` answered this until 2026-09-16, and a Chinese Logic writes the
    /// full-width `\u{FF1A}`. The B.B.S.T branch then treated a clock reading as a dotted
    /// position. Both spellings are the same separator -- Apple's own tables carry both, which is
    /// why `docs/canon/DECORATION-RULES.json` lists them together for a field label.
    static func valueLooksLikeAClockTime(_ value: String) -> Bool {
        value.contains(":") || value.contains("\u{FF1A}")
    }

    /// Read one current key popup, without opening it or borrowing a saved project value.
    /// A partial scan cannot establish uniqueness. The bounds limit this added AX read, not the
    /// existing transport readers; an unusually large/deep bar therefore reports no key.
    private static func extractObservedKeySignature(
        from transport: AXUIElement,
        runtime: AXHelpers.Runtime
    ) -> String? {
        var visited: [AXUIElement] = []
        var candidates: [AXUIElement] = []

        func string(_ element: AXUIElement, _ attribute: String) -> Result<String?, AXHelpers.AXStatusError> {
            let read: Result<AnyObject?, AXHelpers.AXStatusError> = AXHelpers.getAttributeResult(
                element, attribute, runtime: runtime
            )
            switch read {
            case .success(nil): return .success(nil)
            case let .success(value?):
                guard let text = value as? String else { return .failure(.malformedAttribute) }
                return .success(text)
            case let .failure(error) where error.isDefinitiveAbsence: return .success(nil)
            case let .failure(error): return .failure(error)
            }
        }

        func visit(_ element: AXUIElement, remainingDepth: Int) -> Bool {
            guard visited.count < 256, !visited.contains(where: { CFEqual($0, element) }) else { return false }
            visited.append(element)
            let children: [AXUIElement]
            switch AXHelpers.childrenResult(element, runtime: runtime) {
            case let .success(value): children = value
            case let .failure(error) where error.isDefinitiveAbsence: children = []
            case .failure: return false
            }
            guard remainingDepth > 0 else { return children.isEmpty }
            for child in children {
                guard case let .success(role?) = string(child, kAXRoleAttribute as String),
                      !role.isEmpty else { return false }
                if role == kAXPopUpButtonRole as String {
                    guard case let .success(description) = string(child, kAXDescriptionAttribute as String) else {
                        return false
                    }
                    if AXLocalePolicy.keySignaturePopupLabel.matches(description, mode: .exactStrict) {
                        candidates.append(child)
                        guard candidates.count == 1 else { return false }
                    }
                }
                guard visit(child, remainingDepth: remainingDepth - 1) else { return false }
            }
            return true
        }

        guard visit(transport, remainingDepth: 8), candidates.count == 1,
              case let .success(value?) = string(candidates[0], kAXValueAttribute as String),
              !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return value
    }

    static func extractTransportState(
        from transport: AXUIElement,
        runtime: AXHelpers.Runtime = .production
    ) -> TransportState {
        var state = TransportState()

        state.keySignature = extractObservedKeySignature(from: transport, runtime: runtime)

        // Find and read transport button / checkbox states.
        let controls = AXHelpers.findAllDescendants(of: transport, role: kAXButtonRole, maxDepth: 4, runtime: runtime)
            + AXHelpers.findAllDescendants(of: transport, role: kAXCheckBoxRole, maxDepth: 4, runtime: runtime)
        for control in controls {
            let desc = [
                AXHelpers.getDescription(control, runtime: runtime),
                AXHelpers.getTitle(control, runtime: runtime),
            ].compactMap { $0 }.joined(separator: " ")
            let pressed = extractButtonState(control, runtime: runtime) ?? false
            let descLower = desc.lowercased()

            if AXLocalePolicy.transportPlayControl.containsAny(in: descLower) {
                state.isPlaying = pressed
            } else if AXLocalePolicy.transportRecordControl.containsAny(in: descLower)
                && !AXLocalePolicy.transportRecordArmExclusion.containsAny(in: descLower) {
                state.isRecording = pressed
            } else if AXLocalePolicy.transportCycleControl.containsAny(in: descLower) {
                state.isCycleEnabled = pressed
            } else if AXLocalePolicy.transportMetronomeControl.containsAny(in: descLower) {
                state.isMetronomeEnabled = pressed
            }
        }

        // Find text fields / sliders for tempo and position.
        let texts = AXHelpers.findAllDescendants(of: transport, role: kAXStaticTextRole, maxDepth: 4, runtime: runtime)
            + AXHelpers.findAllDescendants(of: transport, role: kAXTextFieldRole, maxDepth: 4, runtime: runtime)
        for text in texts {
            guard let value = extractTextValue(text, runtime: runtime) else { continue }
            let desc = AXHelpers.getDescription(text, runtime: runtime) ?? ""
            let descLower = desc.lowercased()

            if AXLocalePolicy.tempoFieldLabel.containsAny(in: descLower) {
                if let tempo = Double(value.replacingOccurrences(of: " BPM", with: "")) {
                    state.tempo = tempo
                }
            } else if AXLocalePolicy.playheadPositionFieldLabel.containsAny(in: descLower)
                || value.contains(".") && !valueLooksLikeAClockTime(value) {
                // Do not turn a partial display into an invented B.B.S.T position. A labelled
                // playhead field may faithfully expose a prefix; an unlabelled numeric string is
                // treated as a position only when it has the historical three-dot shape.
                let isLabelledPosition = AXLocalePolicy.playheadPositionFieldLabel.containsAny(in: descLower)
                if let components = observedPositionComponents(
                    in: value,
                    allowPartial: isLabelledPosition
                ), components.count > (state.positionReadback?.observedComponents.count ?? 0) {
                    state.position = value
                    state.positionReadback = TransportPositionReadback(
                        value: value,
                        observedComponents: components
                    )
                }
            } else if valueLooksLikeAClockTime(value) {
                // Time format HH:MM:SS. The full-width colon is accepted because a Chinese Logic
                // writes `\u{FF1A}` where the others write `:` -- Apple's own tables carry both
                // spellings of the same separator, which is why docs/canon/DECORATION-RULES.json
                // lists `[":", "\u{FF1A}"]` for a field label. Nobody has run a Chinese Logic here,
                // so this is not a measured reading; accepting both is safe in a way that guessing
                // which one appears is not, and it cannot regress a locale that uses the ASCII one.
                state.timePosition = value
            }
        }

        // Logic 12.3 nests the Bar/Beat controls six levels below the Control Bar. Resolve the
        // Depth 8 covers both the measured live tree (Control Bar -> group -> Playhead Position ->
        // sliders, three hops) and the deeper fixture topology. It is deliberately not locked by a
        // test: the group sits within four hops in both, so lowering the bound does not fail
        // anything. The live check that does bind it is the readback returning "37.3" rather than
        // nothing.
        // same named Playhead Position owner as the locator before scanning its subtree, so an
        // unrelated Position group cannot become a transport readback.
        let sliders = AXHelpers.findAllDescendants(
            of: transport, role: kAXSliderRole, maxDepth: 8, runtime: runtime
        )
        let playheadPositionGroups = AXHelpers.findAllDescendants(
            of: transport, role: kAXGroupRole, maxDepth: 8, runtime: runtime
        )
        let positionSliders = playheadPositionGroups
            .first(where: {
                AXLocalePolicy.playheadPositionGroupLabel.matches(
                    AXHelpers.getDescription($0, runtime: runtime), mode: .exactStrict
                )
            })
            .map {
                AXHelpers.findAllDescendants(
                    of: $0, role: kAXSliderRole, maxDepth: 8, runtime: runtime
                )
            }
            ?? []
        var barValue: Int?
        var beatValue: Int?
        var subdivisionValue: Int?
        var tickValue: Int?
        for slider in sliders {
            let desc = (AXHelpers.getDescription(slider, runtime: runtime) ?? "").lowercased()
            if AXLocalePolicy.tempoSliderContainsLabel.containsAny(in: desc), let tempo = extractSliderValue(slider, runtime: runtime) {
                state.tempo = tempo
            }
        }
        for slider in positionSliders {
            let desc = (AXHelpers.getDescription(slider, runtime: runtime) ?? "").lowercased()
            if AXLocalePolicy.barSliderLabel.containsAny(in: desc),
               let value = extractSliderValue(slider, runtime: runtime) {
                barValue = Int(exactly: value.rounded(.towardZero))
            } else if AXLocalePolicy.beatSliderLabel.containsAny(in: desc),
                      let value = extractSliderValue(slider, runtime: runtime) {
                beatValue = Int(exactly: value.rounded(.towardZero))
            } else if AXLocalePolicy.subdivisionSliderLabel.containsAny(in: desc),
                      let value = extractSliderValue(slider, runtime: runtime) {
                subdivisionValue = Int(exactly: value.rounded(.towardZero))
            } else if AXLocalePolicy.tickSliderLabel.matches(desc, mode: .exact),
                      let value = extractSliderValue(slider, runtime: runtime) {
                tickValue = Int(exactly: value.rounded(.towardZero))
            }
        }
        // HOW MANY components the Playhead Position group exposes is a property of the control
        // bar's DISPLAY MODE, not of Logic. An earlier version of this code said "the Control Bar
        // exposes bar and beat independently" and read exactly two sliders — true of the default
        // `비트 및 프로젝트` / Beats & Project mode and false of the surface. Measured live
        // 2026-09-14 on Logic 12.3 (6674): selecting the display-mode popup's `비트` / Beats item
        // BY TITLE moved the same group from two named sliders to FOUR — `마디`, `비트`, `디비전`,
        // `틱` — and its own AXValueDescription from `4 마디 1 비트 ` to
        // `4 마디 1 비트 1 디비전 1 틱 `. The two extra segments were being read and discarded.
        //
        // The boundary the old code was protecting is kept exactly: take the longest PREFIX of
        // (bar, beat, subdivision, tick) that was actually observed and stop at the first gap, so a
        // mode that shows two still reports two and a four-component request still fails to verify
        // against it. What changes is that four observed segments are now reported as four instead
        // of being truncated to a claim weaker than the reading.
        let observedSegments: [(TransportPositionComponent, Int)] = {
            var segments: [(TransportPositionComponent, Int)] = []
            for (component, value) in [
                (TransportPositionComponent.bar, barValue),
                (.beat, beatValue),
                (.subdivision, subdivisionValue),
                (.tick, tickValue),
            ] {
                guard let value else { break }
                segments.append((component, value))
            }
            return segments
        }()
        if !observedSegments.isEmpty,
           observedSegments.count > (state.positionReadback?.observedComponents.count ?? 0) {
            let value = observedSegments.map { String($0.1) }.joined(separator: ".")
            state.position = value
            state.positionReadback = TransportPositionReadback(
                value: value,
                observedComponents: observedSegments.map { $0.0 }
            )
        }

        state.lastUpdated = Date()
        return state
    }

    /// Returns exactly the leading musical-position components represented by an AX text value.
    /// This deliberately accepts partial labelled fields (`37.3`) while requiring the old
    /// four-component-like shape for unlabelled text, which avoids classifying a tempo such as
    /// `120.0` as a playhead observation.
    private static func observedPositionComponents(
        in value: String,
        allowPartial: Bool
    ) -> [TransportPositionComponent]? {
        let parts = value
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .split(separator: ".", omittingEmptySubsequences: false)
        let minimumComponentCount = allowPartial ? 1 : 3
        guard (minimumComponentCount...4).contains(parts.count),
              parts.allSatisfy({ Int($0) != nil }) else {
            return nil
        }
        return Array(TransportPositionComponent.allCases.prefix(parts.count))
    }

    // MARK: - Private helpers

    /// Name-only verified read: retains the measured metadata hierarchy of extractTrackName,
    /// but counts distinct field readings and preserves failures rather than taking tree order.
    static func extractTrackNameResult(
        from header: AXUIElement, runtime: AXHelpers.Runtime
    ) -> Result<String?, AXHelpers.AXStatusError> {
        let failures = AXPluginInstanceIdentity.FailedReads()
        let ax = AXPluginInstanceIdentity.noting(failures, over: runtime, forwardingNonHelpBatches: true)
        let fields: AXHelpers.Census
        switch AXHelpers.censusDescendantResult(of: header, role: kAXTextFieldRole as String,
                                               maxDepth: 3, runtime: ax, batchingRoleAndChildren: true) {
        case .success(let census): fields = census
        case .failure(let error): return .failure(error)
        }
        let names = fields.matches.compactMap { trackNameFieldReading($0, runtime: ax) }
        if let error = failures.firstError { return .failure(error) }
        if let name = names.first {
            guard names.allSatisfy({ $0.utf8.elementsEqual(name.utf8) }) else { return .success(nil) }
            return .success(name)
        }

        let texts: AXHelpers.Census
        switch AXHelpers.censusDescendantResult(of: header, role: kAXStaticTextRole as String,
                                               maxDepth: 3, runtime: ax, batchingRoleAndChildren: true) {
        case .success(let census): texts = census
        case .failure(let error): return .failure(error)
        }
        let staticNames = texts.matches.compactMap {
            extractTextValue($0, runtime: ax)
        }.filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        if let error = failures.firstError { return .failure(error) }
        if let name = staticNames.first {
            guard staticNames.allSatisfy({ $0.utf8.elementsEqual(name.utf8) }) else { return .success(nil) }
            return .success(name)
        }
        let description = AXHelpers.getDescription(header, runtime: ax)
        if let error = failures.firstError { return .failure(error) }
        if let name = description.flatMap({ extractQuotedTrackName(from: $0) }) { return .success(name) }
        let title = AXHelpers.getTitle(header, runtime: ax)
        if let error = failures.firstError { return .failure(error) }
        return .success(title.flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 })
    }

    private static func trackNameFieldReading(
        _ field: AXUIElement, runtime: AXHelpers.Runtime
    ) -> String? {
        func usable(_ candidate: String?) -> String? {
            guard let candidate else { return nil }
            let trimmed = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
            return !trimmed.isEmpty && trimmed != "0" ? candidate : nil
        }
        if let name = usable(AXHelpers.getDescription(field, runtime: runtime)) { return name }
        if let name = usable(AXHelpers.getTitle(field, runtime: runtime)) { return name }
        return usable(extractTextValue(field, runtime: runtime))
    }

    private static func extractTrackName(
        from header: AXUIElement,
        runtime: AXHelpers.Runtime,
        observingExposure: AXTrackBinding.Exposure? = nil
    ) -> (name: String, liveIdentityBacked: Bool) {
        // Logic 12.2 commonly exposes the authoritative live name on an
        // AXTextField's description while AXValue stays the numeric placeholder
        // "0". Prefer text-field metadata when it contains a real name; fall
        // back to static text only when the text-field path is empty/useless.
        let textFields = AXHelpers.findAllDescendants(
            of: header, role: kAXTextFieldRole, maxDepth: 3, runtime: runtime,
            observingRole: { observingExposure?.observeRole(element: $0, role: $1) },
            observingChildren: { observingExposure?.observeChildren(element: $0, children: $1) }
        )
        for field in textFields {
            if let candidate = trackNameFieldReading(field, runtime: runtime) { return (candidate, true) }
        }

        if let text = AXHelpers.findDescendant(
            of: header, role: kAXStaticTextRole, maxDepth: 3, runtime: runtime,
            observingRole: { observingExposure?.observeRole(element: $0, role: $1) },
            observingChildren: { observingExposure?.observeChildren(element: $0, children: $1) }
        ),
           let name = extractTextValue(text, runtime: runtime),
           !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return (name, true)
        }

        // AXLayoutItem headers commonly describe themselves as `4개의 ‘Holographic Squares’ 트랙`.
        if let desc = AXHelpers.getDescription(header, runtime: runtime),
           let quotedName = extractQuotedTrackName(from: desc) {
            return (quotedName, true)
        }

        if let title = AXHelpers.getTitle(header, runtime: runtime),
           !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return (title, true)
        }
        return ("Untitled", false)
    }

    static func extractTrackButtonState(
        from header: AXUIElement,
        prefix: String,
        runtime: AXHelpers.Runtime,
        observingExposure: AXTrackBinding.Exposure? = nil
    ) -> Bool? {
        let localizedKeywords: [String: AXLocalePolicy.LabelSet] = [
            AXLocalePolicy.trackMuteButton.canonical: AXLocalePolicy.trackMuteButton,
            AXLocalePolicy.trackSoloButton.canonical: AXLocalePolicy.trackSoloButton,
            AXLocalePolicy.trackInputMonitoringButton.canonical: AXLocalePolicy.trackInputMonitoringButton,
        ]
        let labels = localizedKeywords[prefix]
        var checkboxes: [AXUIElement] = []
        func observeRole(_ element: AXUIElement, _ role: String?) {
            observingExposure?.observeRole(element: element, role: role)
            if role == kAXCheckBoxRole as String { checkboxes.append(element) }
        }
        let controls = AXHelpers.findAllDescendants(of: header, role: kAXButtonRole, maxDepth: 4, runtime: runtime,
            observingRole: observeRole,
            observingChildren: { observingExposure?.observeChildren(element: $0, children: $1) })
        // One fresh census for this field; retain the legacy Button-before-Checkbox choice.
        for control in controls + checkboxes {
            let desc = (
                AXHelpers.getDescription(control, runtime: runtime)
                    ?? AXHelpers.getTitle(control, runtime: runtime)
                    ?? ""
            ).lowercased()
            let matched = labels?.containsAny(in: desc) ?? desc.contains(prefix.lowercased())
            if matched {
                return extractButtonState(control, runtime: runtime)
            }
        }
        return nil
    }

    private struct StoppedBeforeHelp: Error {}

    private static func inferTrackType(
        from header: AXUIElement, runtime: AXHelpers.Runtime,
        observingExposure: AXTrackBinding.Exposure? = nil, stoppingBeforeHelp stop: () -> Bool
    ) -> TrackType? {
        // Logic 12.2 often puts the human track name on the AXLayoutItem and
        // the type hint on a descendant icon/control, so scan both levels.
        // #766 — the aggregate is built from Logic-AUTHORED text only. A name a user typed is not
        // a reading of what the track is, and the attributes that carry it are excluded rather
        // than filtered out of the ones that do not.
        //
        // Subtracting the name string from every signal was the previous attempt and a review
        // broke it in one line: the header help reads "…되지 않은 오디오 또는 소프트웨어 악기
        // 트랙에서…", so a track renamed exactly `오디오` had that word deleted from Logic's own
        // sentence, leaving `악기` as the only candidate and turning an ambiguous header into a
        // confident `.softwareInstrument`. Subtracting a user's string from measured text destroys
        // the measurement.
        //
        // Excluded: the quoted name inside the header's AXDescription, and every descendant's
        // VALUE — the name field's contents. Kept: help, identifier, the header title, and
        // descendant descriptions and titles, which Logic writes. The icon described
        // `Audio Channel Strip` is a real signal and stays.
        // The header's AXDescription reads `1개의 ‘name’ 트랙` — a count, the name in typographic
        // quotes, and the word for track. Only the quoted part is dropped, so any type signal the
        // description carries in another locale or Logic version survives; a colour or a kind
        // written outside the quotes is untouched.
        let namelessDescription = AXHelpers.getDescription(header, runtime: runtime)
            .map { text -> String in
                guard let quoted = extractQuotedTrackName(from: text), !quoted.isEmpty else {
                    return text
                }
                return text.replacingOccurrences(of: quoted, with: " ")
            }
        // #1079: every read but help comes first, then the help reads, with `stop` asked before
        // each one. The signals keep the order they always had: each element's description, title,
        // identifier, help.
        let headerSignals = [
            namelessDescription,
            AXHelpers.getTitle(header, runtime: runtime),
            AXHelpers.getIdentifier(header, runtime: runtime)
        ]
        let descendants = AXHelpers.findAllDescendants(of: header, maxDepth: 4, runtime: runtime,
            observingChildren: { observingExposure?.observeChildren(element: $0, children: $1) })
        let descendantSignals = descendants.map { element in
            [
                AXHelpers.getDescription(element, runtime: runtime),
                AXHelpers.getTitle(element, runtime: runtime),
                AXHelpers.getIdentifier(element, runtime: runtime)
            ]
        }
        // Asked before every help read, not once before the batch: a rename opened while one
        // header's help reads were under way was lost to the rest of that batch (the French
        // subscribed runs of 2026-10-03, a rate, not every sample). Now at most one read is in flight.
        guard let helps = try? ([header] + descendants).map({ element -> String? in
            if stop() { throw StoppedBeforeHelp() }
            return AXHelpers.getHelp(element, runtime: runtime)
        }) else { return nil }
        let signals = headerSignals + [helps[0]]
            + zip(descendantSignals, helps.dropFirst()).flatMap { readFirst, help in readFirst + [help] }
        let trackName = extractTrackName(from: header, runtime: runtime, observingExposure: observingExposure).name
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        // A signal that IS the track name is the name, not a reading of the track. The name field
        // carries it verbatim in its own AXDescription — measured: a header renamed
        // `GM Device scratch` had the string in two places, the header description's quoted part
        // and that field — so dropping equal-to-the-name signals catches the second while leaving
        // every Logic-authored sentence intact. Subtracting the name from inside those sentences
        // was the earlier shape and a review broke it: renaming a track `오디오` deleted that word
        // out of Logic's own help text and made an ambiguous header confidently wrong.
        let combined = signals
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
            .filter { !$0.isEmpty }
            .filter { trackName.count < 2 || $0 != trackName }
            .joined(separator: " ")

        // #131 — Logic's multichannel SMF open creates "GM Device N" channel
        // strips that route to a General-MIDI device and bounce SILENT. The
        // live AX header for these strips can carry an "audio"-shaped signal,
        // so this check MUST precede the `.audio` branch below or GM Device
        // strips get misclassified as audio tracks and the silent-bounce risk
        // is hidden before bounce. They are external-MIDI lanes, not audio.
        // #131 keeps its early return, and #766 narrows what can trigger it.
        //
        // Logic names these strips `GM Device N`, and that name is the ONLY signal they carry —
        // the unit fixture proves it, putting the string in the title and a child's value and
        // nothing else. So the name cannot simply be excluded, which is what the first attempt
        // did: it made the fixture red and would have taken the silent-bounce guard with it.
        //
        // What CAN be excluded is a name that merely mentions the words. An outside review pointed
        // out that a track renamed `GM Device scratch` was confidently classified external MIDI,
        // and the silent-bounce guard fired on a string a user typed. The shape Logic produces is
        // the words, whitespace, and a number, and nothing else — `\\s+\\d+`, not `\\s*\\d*`,
        // which a review pointed out admitted the bare `GM Device` and `GM Device5` as well.
        let gmShape = try? NSRegularExpression(pattern: "^gm device\\s+\\d+$")
        let nameLooksGM = gmShape.map { regex in
            let range = NSRange(trackName.startIndex..., in: trackName)
            return regex.firstMatch(in: trackName, range: range) != nil
        } ?? false
        if nameLooksGM || AXLocalePolicy.trackTypeGMDevice.containsAny(in: combined) {
            return .externalMIDI
        }

        // #766 — the remaining sets are counted, not tried in order.
        //
        // Measured 2026-09-04 on Logic 12.3 (6674): three tracks created back to back — a software
        // instrument, an audio track and a drummer — all answered `.audio`, and dumping the
        // aggregate for all seven headers in the project gave IDENTICAL type-token sets. The
        // Input Monitoring button sits on every header and its help names an audio track and a
        // software instrument track in the same sentence, so `trackTypeAudio` and
        // `trackTypeInstrument` both match everywhere and whichever ran first won. Reversing the
        // order would have answered `.softwareInstrument` for every track instead: no ordering
        // repairs a signal that does not discriminate.
        //
        // Reading deeper does not help either. The same dump at depth 8 differs between an audio
        // track and a software instrument only in the track NAME and in track-stack tokens.
        //
        // So when more than one set matches, this aggregate cannot tell them apart, and
        // `.unknown` is the true answer — a caller that knows it does not know can go and look
        // somewhere else, which a confident wrong answer forecloses. Where the type signal DOES
        // live is the channel strip: an input slot marks an audio strip and a MIDI effect slot
        // marks an instrument one, measured the same day and recorded, and reading it needs the
        // Mixer revealed. That is a different read and is not attempted here.
        //
        // GM Device keeps its head start above: #131 measured that those strips carry an
        // audio-shaped signal, and the silent-bounce risk it guards is worth an early return.
        let candidates: [(AXLocalePolicy.LabelSet, TrackType)] = [
            (AXLocalePolicy.trackTypeAudio, .audio),
            (AXLocalePolicy.trackTypeInstrument, .softwareInstrument),
            (AXLocalePolicy.trackTypeDrummer, .drummer),
            (AXLocalePolicy.trackTypeExternalMIDI, .externalMIDI),
            (AXLocalePolicy.trackTypeAux, .aux),
            (AXLocalePolicy.trackTypeBus, .bus),
            (AXLocalePolicy.trackTypeMaster, .master),
        ]
        let matched = candidates.filter { $0.0.containsAny(in: combined) }
        guard matched.count == 1, let only = matched.first else { return .unknown }
        return only.1
    }

    private static func extractQuotedTrackName(from description: String) -> String? {
        let patterns = ["‘([^’]+)’", "'([^']+)'", "\"([^\"]+)\""]
        for pattern in patterns {
            if let regex = try? NSRegularExpression(pattern: pattern),
               let match = regex.firstMatch(in: description, range: NSRange(description.startIndex..., in: description)),
               let range = Range(match.range(at: 1), in: description) {
                let candidate = String(description[range])
                if !candidate.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    return candidate
                }
            }
        }
        return nil
    }

    /// Track colour is NOT readable through Accessibility. Measured, not assumed (#448).
    ///
    /// A sweep of every element in every Logic window for any attribute whose name contains
    /// `color` or `colour` returned **zero** on Logic 12.x. Not one element in the tree carries
    /// one, so there is nothing for this to read and `nil` is the only honest answer.
    ///
    /// What stood here before guessed: it lower-cased the header's `AXDescription` and, if that
    /// contained the English word "color", returned the WHOLE description as the colour. Two
    /// things were wrong with it. On a localized Logic the description is a sentence like
    /// `1개의 'Absolute Zero' 트랙`, which never contains that word, so the branch was dead and
    /// the comment's "may expose" was a hypothesis nobody had tested. And on any Logic, a track
    /// NAMED something like "Colorful Bass" WOULD match, and the caller would receive a
    /// localized sentence about track count as a colour value.
    ///
    /// Kept as a named function rather than deleting the field so the wall is stated where
    /// somebody looks for it. `set_color_verified` cannot reach State A by readback while this
    /// holds: there is nothing to read back, and AX settability has lied in this codebase before.
    private static func extractTrackColor(from header: AXUIElement, runtime: AXHelpers.Runtime) -> String? {
        nil
    }
}
