import ApplicationServices
import Foundation

/// Controls-view continuous parameter writer (`ax_controls_view_slider_axvalue`).
///
/// Measured live (Logic Pro 13.0 build 7801, fr-FR, ChromaVerb, 2026-12-28). A
/// slider row is `AXStaticText` + `AXGroup` holding the DISPLAY `AXSlider`
/// (carries `AXValueDescription`) + a BARE `AXSlider` (no description) whose
/// child is an `AXValueIndicator`:
///   - `AXValue := n` on the BARE slider moves the parameter to exactly n;
///   - `AXValue := n` on the DISPLAY slider moves it by one step only, and
///     `AXIncrement` moves it by ten raw steps. Neither is used here.
/// Record: docs/observations/2026-12-28-controls-view-two-sliders.json. The refusal of
/// 2026-09-02 for Controls-view sliders does not say which of the two was written.
///
/// Acquisition (opening the editor, switching to Controls view, restoring it)
/// belongs to the caller and is shared with the checkbox writer. This type only
/// binds the row, writes the bare slider and independently re-reads the display
/// slider. It never rolls back: after a mismatch the current state is reported,
/// not guessed.
enum ControlsViewSliderParameterWriter {
    struct Binding {
        let display: AXUIElement
        let bare: AXUIElement
        let indicator: AXUIElement
        let minimum: Double
        let maximum: Double
    }

    enum BindFailure: Error, Equatable {
        /// The row label did not bind to exactly one row of controls.
        case row(ControlsViewBooleanParameterWriter.LocatorFailure)
        /// The row bound but is not the measured display-slider + bare-slider shape.
        case shape(String)

        var observation: String {
            switch self {
            case let .row(failure): return failure.observation
            case let .shape(detail): return "the Controls-view row is not the measured slider shape: \(detail)"
            }
        }
    }

    enum Outcome {
        case bindFailed(BindFailure)
        /// Not an integer, not finite, or outside the slider's own [min, max].
        case invalidRequest(String)
        case beforeUnreadable(String)
        /// The caller's gate (target, editor, saga baseline) refused before the write.
        case notAllowed(before: Double)
        /// The row is still the same one, but its value moved or could not be read again right before the write.
        case beforeChanged(before: Double, detail: String)
        /// The independent readback matched. `wrote` is false when the value was already there.
        case verified(before: Double, observed: Double, display: String, wrote: Bool)
        /// The independent readback differs. `agreed` is false when the two sliders read different values.
        case mismatch(before: Double, observed: Double, display: String, agreed: Bool, wrote: Bool)
        /// The independent readback could not be completed.
        case readbackLost(before: Double, detail: String, wrote: Bool)
    }

    private struct ReadFailure: Error { let detail: String }

    private static let readbackRereads = 4
    private static let readbackPause: TimeInterval = 0.05

    static func isSliderWrite(_ metadata: StockPluginParameterMetadata) -> Bool {
        metadata.writeMethod == "ax_controls_view_slider_axvalue"
            && metadata.readbackMethod == "ax_controls_view_slider_display"
            && metadata.controlsViewControlRole == "AXSlider"
            && !(metadata.controlsViewRowLabel?.isEmpty ?? true)
    }

    // MARK: Binding

    static func bind(
        label: String,
        in window: AXUIElement,
        runtime: AXHelpers.Runtime
    ) -> Result<Binding, BindFailure> {
        let controls: [AXUIElement]
        switch ControlsViewBooleanParameterWriter.rowControls(label: label, in: window, runtime: runtime) {
        case let .success(found): controls = found
        case let .failure(error): return .failure(.row(error))
        }
        do {
            return .success(try binding(from: controls, runtime: runtime))
        } catch let failure as ReadFailure {
            return .failure(.shape(failure.detail))
        } catch {
            return .failure(.shape("unreadable"))
        }
    }

    private static func binding(from controls: [AXUIElement], runtime: AXHelpers.Runtime) throws -> Binding {
        guard controls.count == 3 else { throw ReadFailure(detail: "expected 3 controls, found \(controls.count)") }
        var sliders: [AXUIElement] = []
        var indicators: [AXUIElement] = []
        for control in controls {
            let role = try text(control, kAXRoleAttribute as String, runtime: runtime)
            if role == (kAXSliderRole as String) { sliders.append(control) }
            else if role == "AXValueIndicator" { indicators.append(control) }
            else { throw ReadFailure(detail: "unexpected control role") }
        }
        guard sliders.count == 2, indicators.count == 1, let indicator = indicators.first else {
            throw ReadFailure(detail: "expected two AXSlider and one AXValueIndicator")
        }
        var display: [AXUIElement] = []
        var bare: [AXUIElement] = []
        for slider in sliders {
            let description = try text(slider, kAXValueDescriptionAttribute as String, runtime: runtime)
            if description?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true {
                bare.append(slider)
            } else {
                display.append(slider)
            }
        }
        guard display.count == 1, bare.count == 1, let displaySlider = display.first,
              let bareSlider = bare.first else {
            throw ReadFailure(detail: "expected one described slider and one undescribed slider")
        }
        // The absence of AXValueIndicator-owning children is corroboration only: the
        // description is the identifier. Positive evidence that the indicator belongs
        // to the DESCRIBED slider contradicts the shape and refuses; an unreadable or
        // empty AXChildren does not.
        if ownsIndicator(displaySlider, indicator, runtime: runtime) == true {
            throw ReadFailure(detail: "the value indicator belongs to the described slider")
        }
        // Bounds come from the live sliders. One readable slider is enough; two
        // readable sliders must agree; none readable refuses (no range, no write).
        func bounds(_ slider: AXUIElement) -> (Double, Double)? {
            guard let low = try? number(slider, kAXMinValueAttribute as String, runtime: runtime),
                  let high = try? number(slider, kAXMaxValueAttribute as String, runtime: runtime) else { return nil }
            return (low, high)
        }
        let candidates = [bounds(displaySlider), bounds(bareSlider)].compactMap { $0 }
        guard let first = candidates.first else {
            throw ReadFailure(detail: "AXMinValue/AXMaxValue could not be read on either slider")
        }
        guard candidates.allSatisfy({ $0 == first }), first.0 < first.1 else {
            throw ReadFailure(detail: "the sliders disagree on [min, max]")
        }
        let displayMin = first.0, displayMax = first.1
        return Binding(display: displaySlider, bare: bareSlider, indicator: indicator,
                       minimum: displayMin, maximum: displayMax)
    }

    /// nil when AXChildren could not be read.
    private static func ownsIndicator(_ slider: AXUIElement, _ indicator: AXUIElement,
                                      runtime: AXHelpers.Runtime) -> Bool? {
        switch AXHelpers.childrenResult(slider, runtime: runtime) {
        case let .success(children): return children.contains { CFEqual($0, indicator) }
        case .failure: return nil
        }
    }

    // MARK: Reads

    private static func attribute(_ element: AXUIElement, _ name: String,
                                  runtime: AXHelpers.Runtime) throws -> AnyObject? {
        switch AXHelpers.getAttributeResult(element, name, runtime: runtime) as Result<AnyObject?, AXHelpers.AXStatusError> {
        case let .success(value): return value
        case let .failure(error) where error.isDefinitiveAbsence: return nil
        case let .failure(error): throw ReadFailure(detail: "unreadable \(name) (\(error.diagnosticLabel))")
        }
    }

    private static func text(_ element: AXUIElement, _ name: String,
                             runtime: AXHelpers.Runtime) throws -> String? {
        guard let value = try attribute(element, name, runtime: runtime) else { return nil }
        guard let text = value as? String else { throw ReadFailure(detail: "malformed") }
        return text
    }

    private static func number(_ element: AXUIElement, _ name: String = kAXValueAttribute as String,
                               runtime: AXHelpers.Runtime) throws -> Double {
        let raw = try attribute(element, name, runtime: runtime)
        let value: Double?
        if let number = raw as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() {
            value = number.doubleValue
        } else {
            value = nil
        }
        guard let value, value.isFinite else { throw ReadFailure(detail: raw == nil ? "absent" : "malformed") }
        return value
    }

    private struct Sample: Equatable {
        let displayValue: Double
        let bareValue: Double
        let display: String
    }

    private static func sample(_ binding: Binding, runtime: AXHelpers.Runtime) throws -> Sample {
        let displayValue = try number(binding.display, runtime: runtime)
        guard let description = try text(binding.display, kAXValueDescriptionAttribute as String, runtime: runtime),
              !description.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw ReadFailure(detail: "display_absent")
        }
        let bareValue = try number(binding.bare, runtime: runtime)
        return Sample(displayValue: displayValue, bareValue: bareValue, display: description)
    }

    private static func isInteger(_ value: Double) -> Bool {
        value.isFinite && value.rounded(.towardZero) == value
    }

    // MARK: Write

    /// Writes the BARE slider and reads the DISPLAY slider back through a fresh,
    /// independent row binding. `allowingWrite` is asked once before the write
    /// (with the observed before value) and once after the readback (with the
    /// observed value); it is where the caller re-proves target, editor and
    /// saga-baseline ownership.
    static func writeAndVerify(
        label: String,
        in window: AXUIElement,
        requested: Double,
        runtime: AXHelpers.Runtime,
        allowingWrite: (_ value: Double, _ beforeWrite: Bool) -> Bool
    ) -> Outcome {
        guard isInteger(requested) else {
            return .invalidRequest("the Controls-view slider takes raw integer AXValue steps")
        }
        let binding: Binding
        switch bind(label: label, in: window, runtime: runtime) {
        case let .success(found): binding = found
        case let .failure(failure): return .bindFailed(failure)
        }
        guard requested >= binding.minimum, requested <= binding.maximum else {
            return .invalidRequest("value \(requested) is outside the slider's own range [\(binding.minimum), \(binding.maximum)]")
        }
        let beforeSample: Sample
        do {
            beforeSample = try sample(binding, runtime: runtime)
        } catch let failure as ReadFailure {
            return .beforeUnreadable(failure.detail)
        } catch {
            return .beforeUnreadable("unreadable")
        }
        guard beforeSample.displayValue == beforeSample.bareValue else {
            return .beforeUnreadable("inconsistent_raw_values")
        }
        let before = beforeSample.displayValue
        guard allowingWrite(before, true), AccessibilityChannel.pluginOperationIsCurrent() else {
            return .notAllowed(before: before)
        }
        // The gate reads the Mixer and takes time: the row and its value must still be the approved ones.
        guard case let .success(current) = bind(label: label, in: window, runtime: runtime),
              CFEqual(current.display, binding.display), CFEqual(current.bare, binding.bare) else {
            return .notAllowed(before: before)
        }
        guard let still = try? sample(current, runtime: runtime) else {
            return .beforeChanged(before: before, detail: "the value could not be read again")
        }
        guard still.displayValue == before, still.bareValue == before else {
            return .beforeChanged(before: before,
                detail: "the display slider now reads \(still.displayValue) and the bare slider \(still.bareValue)")
        }
        guard AccessibilityChannel.pluginOperationIsCurrent() else {
            return .notAllowed(before: before)
        }

        let wrote = before != requested
        if wrote {
            // AX status is not evidence either way; only the readback below is.
            _ = AXValueExtractors.setSliderValue(binding.bare, requested, runtime: runtime)
        }

        // Independent readback: a new row binding, never the handles used to write.
        let fresh: Binding
        switch bind(label: label, in: window, runtime: runtime) {
        case let .success(found): fresh = found
        case let .failure(failure):
            return .readbackLost(before: before, detail: failure.observation, wrote: wrote)
        }
        guard CFEqual(fresh.display, binding.display), CFEqual(fresh.bare, binding.bare) else {
            return .readbackLost(before: before, detail: "the row's controls changed during the write", wrote: wrote)
        }
        func landed(_ sample: Sample) -> Bool {
            sample.displayValue == requested && sample.bareValue == requested
        }
        var after: Sample
        do {
            after = try sample(fresh, runtime: runtime)
            // Give the display slider a moment to follow. Reads only: nothing is written again.
            for _ in 0..<readbackRereads where !landed(after) {
                Thread.sleep(forTimeInterval: readbackPause)
                after = try sample(fresh, runtime: runtime)
            }
        } catch let failure as ReadFailure {
            return .readbackLost(before: before, detail: failure.detail, wrote: wrote)
        } catch {
            return .readbackLost(before: before, detail: "unreadable", wrote: wrote)
        }
        // The gate reads the Mixer again: what was read before it must still be there after it.
        guard allowingWrite(after.displayValue, false), let last = try? sample(fresh, runtime: runtime),
              last == after else {
            return .readbackLost(before: before,
                detail: "the editor, control or observed value changed during verification", wrote: wrote)
        }
        if landed(after) {
            return .verified(before: before, observed: after.displayValue, display: after.display, wrote: wrote)
        }
        return .mismatch(before: before, observed: after.displayValue, display: after.display,
                         agreed: after.displayValue == after.bareValue, wrote: wrote)
    }
}
