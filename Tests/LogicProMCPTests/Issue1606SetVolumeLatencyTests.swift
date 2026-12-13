@preconcurrency import ApplicationServices
import Foundation
import Testing
@testable import LogicProMCP

// #1606: mixer.set_volume spent most of its time in fixed sleeps and in a whole-window header walk.
// These tests pin the replacement: a settle that does not wait for a value that has already
// moved but still waits out a slow one. The header-fader cache that was part of this change is gone:
// every call locates the fader in the current window again.

@Suite("Issue1606 set_volume latency")
struct Issue1606SetVolumeLatencyTests {
    @Test("settle returns at once when the value already moved")
    func settleExitsEarly() {
        var sleeps: [UInt32] = []
        let value = MixerSettle.read(after: 10, sleep: { sleeps.append($0) }, read: { 20 })
        #expect(value == 20)
        // One confirming read a step later, nothing more.
        #expect(sleeps == [2_000])
    }

    @Test("settle waits for a slow value and stops when it arrives")
    func settleWaitsForSlowValue() {
        var sleeps: [UInt32] = []
        var reads = 0
        let value = MixerSettle.read(after: 10, sleep: { sleeps.append($0) }, read: {
            reads += 1
            return reads < 5 ? 10 : 20
        })
        #expect(value == 20)
        #expect(sleeps.count == 5)
    }

    @Test("settle gives up at the bound and reports the unchanged value")
    func settleStopsAtBound() {
        var slept: UInt32 = 0
        let value = MixerSettle.read(after: 10, step: 2_000, bound: 25_000, sleep: { slept += $0 }, read: { 10 })
        #expect(value == 10)
        #expect(slept >= 25_000 && slept <= 26_000)
    }

    @Test("settle passes a failed read through")
    func settleNilRead() {
        #expect(MixerSettle.read(after: 10, sleep: { _ in }, read: { nil }) == nil)
    }

    @Test("settle does not accept a value that passes through and moves on")
    func settleRejectsTransient() {
        var reads = [20.0, 30.0, 30.0]
        let value = MixerSettle.read(after: 10, sleep: { _ in }, read: { reads.count > 1 ? reads.removeFirst() : reads[0] })
        #expect(value == 30)
    }

    @Test("settle accepts a changed value only after a second agreeing read")
    func settleNeedsConfirmingRead() {
        var sleeps = 0
        let value = MixerSettle.read(after: 10, sleep: { _ in sleeps += 1 }, read: { 20 })
        #expect(value == 20)
        #expect(sleeps == 1)
    }

    @Test("settle keeps polling a changing value to the bound, then returns the last read")
    func settleChangingToBound() {
        var n = 0.0
        var slept: UInt32 = 0
        let value = MixerSettle.read(after: 10, step: 2_000, bound: 25_000, sleep: { slept += $0 }, read: { n += 1; return 100 + n })
        #expect(slept <= 27_000)
        #expect(value == 100 + n)
    }

    private final class Scripted: @unchecked Sendable {
        var script: [Double] = []
        var rest: Double
        init(rest: Double) { self.rest = rest }
        func next() -> Double { script.isEmpty ? rest : script.removeFirst() }
    }

    private func runVolume(transient: Bool) throws -> [String: Any] {
        let range = AXValueExtractors.SliderRange(min: 0, max: 200)
        let target = AXValueExtractors.logicMixerFaderContractToRaw(0.5, range: range)
        let start = target - 40
        let b = FakeAXRuntimeBuilder()
        let app = b.element(1_606_100), window = b.element(1_606_101)
        b.setAttribute(app, kAXMainWindowAttribute as String, window)
        let rail = b.element(1_606_110)
        b.setAttribute(rail, kAXRoleAttribute as String, kAXListRole as String)
        b.setAttribute(rail, kAXIdentifierAttribute as String, "Track Headers")
        let header = b.element(1_606_120), slider = b.element(1_606_121)
        b.setAttribute(header, kAXRoleAttribute as String, kAXLayoutItemRole as String)
        b.setAttribute(slider, kAXRoleAttribute as String, kAXSliderRole as String)
        b.setAttribute(slider, kAXDescriptionAttribute as String, "Volume")
        b.setAttribute(slider, kAXMinValueAttribute as String, 0.0)
        b.setAttribute(slider, kAXMaxValueAttribute as String, 200.0)
        b.setChildren(header, [slider]); b.setChildren(rail, [header]); b.setChildren(window, [rail])
        // The slider reads `start`; after an increment it passes through the target once and, in the
        // transient case, settles ten raw units past it; otherwise it settles on the target.
        let state = Scripted(rest: start)
        let runtime = b.makeLogicRuntime(
            appElement: app,
            attributeValueHandler: { element, attribute in
                guard CFEqual(element, slider), attribute == kAXValueAttribute as String else { return nil }
                return .some(NSNumber(value: state.next()) as AnyObject)
            },
            setAttributeHandler: { _, _, _ in true },
            performActionHandler: { element, action in
                if CFEqual(element, slider), action == kAXIncrementAction as String {
                    state.rest = transient ? target + 10 : target
                    state.script = [target]
                }
                return true
            })
        let result = AccessibilityChannel.defaultSetMixerValue(
            params: ["index": "0", "value": "0.5"], target: .volume, runtime: runtime)
        return try #require(try JSONSerialization.jsonObject(with: Data(result.message.utf8)) as? [String: Any])
    }

    @Test("a value that settles on the target is State A")
    func settledOnTargetIsA() throws {
        let body = try runVolume(transient: false)
        #expect(body["state"] as? String == "A")
        let verified = try #require(body["verified"] as? Bool)
        #expect(verified)
    }

    @Test("a value that passes through the target and settles elsewhere is not State A")
    func transientThroughTargetIsNotA() throws {
        let body = try runVolume(transient: true)
        #expect(body["state"] as? String != "A")
        let verified = (body["verified"] as? Bool) ?? false
        #expect(!verified)
    }

    @Test("header volume uses one scale for the starting position, direction and receipt",
          arguments: [88.0, 108.0], [0, 1, 4])
    func headerVolumeStartsFromOneObservation(start: Double, incompleteReads: Int) throws {
        let b = FakeAXRuntimeBuilder()
        let app = b.element(1_606_300), window = b.element(1_606_301), rail = b.element(1_606_310)
        let header = b.element(1_606_320), slider = b.element(1_606_321)
        b.setRole(window, kAXWindowRole as String)
        b.setAttribute(app, kAXMainWindowAttribute as String, window)
        b.setRole(rail, kAXListRole as String)
        b.setAttribute(rail, kAXIdentifierAttribute as String, "Track Headers")
        b.setRole(header, kAXLayoutItemRole as String)
        b.setRole(slider, kAXSliderRole as String)
        b.setAttribute(slider, kAXDescriptionAttribute as String, "Volume")
        b.setChildren(window, [rail]); b.setChildren(rail, [header]); b.setChildren(header, [slider])
        let base = b.makeAXRuntime(appElement: app)
        // At 0.5 the live target is 98. A lagging scalar maximum puts the target
        // on the other side of the fader in both directions.
        final class Fader: @unchecked Sendable {
            var raw: Double
            var moves: [String] = []
            var batches = 0
            var separateOpeningReads: [String] = []
            init(_ raw: Double) { self.raw = raw }
        }
        let fader = Fader(start)
        let ax = AXHelpers.Runtime(axApp: base.axApp, attributeValue: { element, name in
            guard CFEqual(element, slider), MixerRangeTestSupport.sliderAttributes.contains(name) else {
                return base.attributeValue(element, name)
            }
            if fader.moves.isEmpty { fader.separateOpeningReads.append(name) }
            if name == kAXValueAttribute as String { return NSNumber(value: fader.raw) }
            if name == kAXMinValueAttribute as String { return NSNumber(value: 0) }
            return NSNumber(value: start < 98 ? 200 : 266)
        }, setAttributeValue: { _, _, _ in
            fader.moves.append("set")
            return false
        }, children: base.children, performAction: { element, action in
            guard CFEqual(element, slider) else { return false }
            fader.moves.append(action)
            fader.raw += action == kAXIncrementAction as String ? 10 : -10
            return true
        }, childCount: base.childCount, childrenResult: base.childrenResult,
           attributeValueResult: base.attributeValueResult, attributeValuesResult: { element, names in
            if CFEqual(element, slider), names == MixerRangeTestSupport.sliderAttributes {
                fader.batches += 1
                return MixerRangeTestSupport.batchResult(fader.batches <= incompleteReads
                    ? .missingMaximum(raw: fader.raw, min: 0)
                    : .snapshot(raw: fader.raw, min: 0, max: 233))
            }
            return .success(names.map { name -> AnyObject in
                if name == kAXChildrenAttribute as String { return base.children(element) as CFArray }
                if let value = base.attributeValue(element, name) { return value }
                var error = AXError.noValue
                return AXValueCreate(.axError, &error)!
            })
        })
        let result = AccessibilityChannel.defaultSetMixerValue(
            params: ["index": "0", "value": "0.5"], target: .volume,
            runtime: .init(logicProPID: { 1 }, ax: ax), sleep: { _ in })
        let body = try #require(try JSONSerialization.jsonObject(with: Data(result.message.utf8)) as? [String: Any])
        try #require(body["error"] as? String != "element_not_found", "\(body)")
        // The selector may still read each bound once to identify the control.
        #expect(!fader.separateOpeningReads.contains(kAXValueAttribute as String))
        #expect(fader.separateOpeningReads.count <= 2)
        if incompleteReads == 4 {
            #expect(fader.moves.isEmpty)
            #expect(fader.batches == 4)
            #expect(body["state"] as? String == "C")
            #expect(body["error"] as? String == "readback_unavailable")
            let attempted = try #require(body["write_attempted"] as? Bool)
            #expect(!attempted)
            return
        }
        let direction = start < 98 ? kAXIncrementAction as String : kAXDecrementAction as String
        #expect(fader.moves == [direction])
        #expect(fader.batches == incompleteReads + 3, "opening plus two independent final samples")
        #expect(fader.raw == 98)
        #expect(body["state"] as? String == "A")
        let before = AXValueExtractors.logicMixerFaderValue(raw: start, range: .init(min: 0, max: 233))
        let reported = try #require(body["observed_before"] as? Double)
        #expect(abs(reported - before) < 1e-9)
    }

    /// Runs one `set_volume` to 0.5 on a header fader that already sits on the target. The slider
    /// answers `reading(n, target)` to its n-th value read (1-based): reads 1 to 3 belong to the
    /// opening reads (before value, start position, fine-phase guard) and the later ones are the
    /// final verification, whatever shape it has.
    private func runVolumeAtTarget(
        maxValueFromRead: (read: Int, max: Double)? = nil,
        batch: (@Sendable (_ call: Int, _ target: Double) -> MixerRangeTestSupport.BatchAnswer)? = nil,
        _ reading: @escaping @Sendable (Int, Double) -> Double
    ) throws -> (body: [String: Any], target: Double, range: AXValueExtractors.SliderRange, reads: Int) {
        let range = AXValueExtractors.SliderRange(min: 0, max: 200)
        let target = AXValueExtractors.logicMixerFaderContractToRaw(0.5, range: range)
        let b = FakeAXRuntimeBuilder()
        let app = b.element(1_606_200), window = b.element(1_606_201)
        b.setAttribute(app, kAXMainWindowAttribute as String, window)
        let rail = b.element(1_606_210)
        b.setAttribute(rail, kAXRoleAttribute as String, kAXListRole as String)
        b.setAttribute(rail, kAXIdentifierAttribute as String, "Track Headers")
        let header = b.element(1_606_220), slider = b.element(1_606_221)
        b.setAttribute(header, kAXRoleAttribute as String, kAXLayoutItemRole as String)
        b.setAttribute(slider, kAXRoleAttribute as String, kAXSliderRole as String)
        b.setAttribute(slider, kAXDescriptionAttribute as String, "Volume")
        b.setAttribute(slider, kAXMinValueAttribute as String, 0.0)
        b.setAttribute(slider, kAXMaxValueAttribute as String, 200.0)
        b.setChildren(header, [slider]); b.setChildren(rail, [header]); b.setChildren(window, [rail])
        final class Counter: @unchecked Sendable { var reads = 0 }
        let counter = Counter()
        let runtime = b.makeLogicRuntime(
            appElement: app,
            attributeValueHandler: { element, attribute in
                guard CFEqual(element, slider) else { return nil }
                // The slider's scale changes during the call: from read `read` on it answers a new max.
                if attribute == kAXMaxValueAttribute as String, let change = maxValueFromRead,
                   counter.reads >= change.read {
                    return .some(NSNumber(value: change.max) as AnyObject)
                }
                guard attribute == kAXValueAttribute as String else { return nil }
                counter.reads += 1
                return .some(NSNumber(value: reading(counter.reads, target)) as AnyObject)
            },
            setAttributeHandler: { _, _, _ in true },
            performActionHandler: { _, _ in true })
        let calls = MixerRangeTestSupport.BatchCalls()
        var sliderBatch: (@Sendable (AXUIElement, [String]) -> Result<[AnyObject], AXHelpers.AXStatusError>)? = nil
        if let answer = batch {
            sliderBatch = { element, names in
                guard CFEqual(element, slider), names == MixerRangeTestSupport.sliderAttributes else {
                    return .failure(AXHelpers.AXStatusError(raw: AXError.cannotComplete.rawValue))
                }
                calls.count += 1
                return MixerRangeTestSupport.batchResult(answer(calls.count, target))
            }
        }
        let result = AccessibilityChannel.defaultSetMixerValue(
            params: ["index": "0", "value": "0.5"], target: .volume, runtime: runtime, sliderBatch: sliderBatch)
        let body = try #require(try JSONSerialization.jsonObject(with: Data(result.message.utf8)) as? [String: Any])
        return (body, target, range, counter.reads)
    }

    /// The public value a receipt reports must be the one its raw reading converts to.
    private func expectCoherent(_ body: [String: Any], range: AXValueExtractors.SliderRange) {
        guard let raw = body["observed_raw"] as? Double, let observed = body["observed"] as? Double else { return }
        #expect(abs(observed - AXValueExtractors.logicMixerFaderValue(raw: raw, range: range)) < 1e-9,
                "observed \(observed) does not belong to observed_raw \(raw)")
    }

    @Test("a slider that alternates between the target and ten units off is not State A and reports one position")
    func alternatingFinalReadsAreNotA() throws {
        // MIXER-01: target, target + 10, target, target + 10 ... Two reads per sample used to pair a
        // raw reading of the target with a public value of the other position.
        let run = try runVolumeAtTarget { n, target in n < 4 || n % 2 == 0 ? target : target + 10 }
        #expect(run.body["state"] as? String != "A")
        let verified = (run.body["verified"] as? Bool) ?? false
        #expect(!verified)
        expectCoherent(run.body, range: run.range)
    }

    @Test("a slider that is on the target for one sample and then moves off is not State A")
    func finalConfirmationCannotBeBypassed() throws {
        // The first final sample reads the target; every later read is ten units off. Believing the
        // first sample (no second agreeing sample) would answer State A here.
        let run = try runVolumeAtTarget { n, target in n <= 4 ? target : target + 10 }
        #expect(run.body["state"] as? String != "A")
        let verified = (run.body["verified"] as? Bool) ?? false
        #expect(!verified)
        expectCoherent(run.body, range: run.range)
        let raw = try #require(run.body["observed_raw"] as? Double)
        #expect(abs(raw - (run.target + 10)) < 1e-9, "the verdict must be on where the slider settled")
    }
    @Test("a header volume slider whose scale changes during the call is not State A and reports the live scale")
    func headerVolumeRangeChangeIsNotA() throws {
        // MIXER-03: the slider answers 0...200 when the write is computed and 0...233 from the
        // final samples on, while its raw value holds on the target. Read against the scale the
        // write was computed for it looks like 0.5; read against the live scale it is not.
        let dry = try runVolumeAtTarget { _, target in target }
        #expect(dry.body["state"] as? String == "A", "the dry run must be State A for the next run to mean anything")
        let run = try runVolumeAtTarget(maxValueFromRead: (read: dry.reads - 1, max: 233)) { _, target in target }
        #expect(run.reads == dry.reads, "the second run must follow the same reads")
        #expect(run.body["state"] as? String != "A")
        let verified = (run.body["verified"] as? Bool) ?? false
        #expect(!verified)
        let raw = try #require(run.body["observed_raw"] as? Double)
        let observed = try #require(run.body["observed"] as? Double)
        let live = AXValueExtractors.SliderRange(min: 0, max: 233)
        #expect(abs(observed - AXValueExtractors.logicMixerFaderValue(raw: raw, range: live)) < 1e-9,
                "observed \(observed) must come from the live scale")
    }
    @Test("a header volume whose minimum changes within the final samples is not State A")
    func headerVolumeEndpointChangeWithinTheFinalSamplesIsNotA() throws {
        // MIXER-RANGE-01: the slider's own per-attribute reads keep answering 0...200 (a lagging
        // view), the one batched message answers what the slider is now. From the second final
        // sample on its minimum is 20, so the same raw value is another public value.
        let dry = try runVolumeAtTarget(batch: { _, target in .snapshot(raw: target, min: 0, max: 200) }) { _, target in target }
        #expect(dry.body["state"] as? String == "A", "the dry run must be State A: \(dry.body)")
        let run = try runVolumeAtTarget(batch: { call, target in
            .snapshot(raw: target, min: call >= 2 ? 20 : 0, max: 200) }) { _, target in target }
        #expect(run.body["state"] as? String != "A", "\(run.body)")
        let flagrunbodyrangechanged = try #require(run.body["range_changed"] as? Bool)
        #expect(flagrunbodyrangechanged)
        let flagrunbodyreachedtarget = try #require(run.body["reached_target"] as? Bool)
        #expect(!flagrunbodyreachedtarget)
        let raw = try #require(run.body["observed_raw"] as? Double)
        let observed = try #require(run.body["observed"] as? Double)
        let live = AXValueExtractors.SliderRange(min: 20, max: 200)
        #expect(abs(observed - AXValueExtractors.logicMixerFaderValue(raw: raw, range: live)) < 1e-9)
    }

    @Test("a header volume on alternating scales in the final samples does not settle")
    func headerVolumeAlternatingScalesDoNotSettle() throws {
        let run = try runVolumeAtTarget(batch: { call, target in
            .snapshot(raw: target, min: 0, max: call % 2 == 1 ? 233 : 200) }) { _, target in target }
        #expect(run.body["state"] as? String != "A", "\(run.body)")
    }

    @Test("a header volume whose slider reports a non-finite maximum keeps its State B receipt")
    func headerVolumeNonFiniteMaximumKeepsTheReceipt() throws {
        let run = try runVolumeAtTarget(batch: { _, target in .snapshot(raw: target, min: 0, max: .infinity) }) { _, target in target }
        #expect(run.body["error"] as? String != "honest_contract_encode_failed", "\(run.body)")
        #expect(run.body["state"] as? String == "B")
        #expect(run.body["reason"] as? String == "readback_unavailable")
        let flagrunbodyrangeunusable = try #require(run.body["range_unusable"] as? Bool)
        #expect(flagrunbodyrangeunusable)
    }
}
