@preconcurrency import ApplicationServices
import Foundation
import Testing
@testable import LogicProMCP

/// Measured live 2026-12-28 (Logic Pro 13.0 build 7801, fr-FR, ChromaVerb Dry): AXValue set on the
/// BARE slider lands exactly; on the DISPLAY slider it moves one step only. These tests model that
/// behaviour in a fake AX tree and pin which slider is written and how the result is judged.
@Suite("Controls-view continuous slider writes")
struct ControlsViewSliderParameterWriterTests {
    private final class Recorder: @unchecked Sendable {
        private let lock = NSLock()
        private var ids: [String] = []
        func record(_ id: String) { lock.withLock { ids.append(id) } }
        var writtenIDs: [String] { lock.withLock { ids } }
    }

    private enum Behaviour {
        /// Bare write lands exactly and the display slider follows (the measured behaviour).
        case exact
        /// The write is accepted (status true) but nothing moves.
        case inert
        /// Only the display slider is moved one step, like writing the wrong slider.
        case oneStepOnly
    }

    private struct Fixture {
        let builder: FakeAXRuntimeBuilder
        let window: AXUIElement
        let runtime: AXHelpers.Runtime
        let recorder: Recorder
        let displayID = 204
        let bareID = 205
    }

    /// `labels` gives one row per entry. Row k uses element ids 200+10k.. ; the first row's
    /// display slider is 204 and its bare slider 205.
    private func fixture(labels: [String] = ["Dry :"], start: Double = 100, minimum: Double = 0,
                         maximum: Double = 100, unit: String = "%",
                         behaviour: Behaviour = .exact) -> Fixture {
        let builder = FakeAXRuntimeBuilder()
        let recorder = Recorder()
        let window = builder.element(100)
        let table = builder.element(101)
        builder.setRole(window, kAXWindowRole as String)
        builder.setRole(table, kAXTableRole as String)
        var rows: [AXUIElement] = []
        for (index, label) in labels.enumerated() {
            let base = 200 + index * 10
            let row = builder.element(base)
            let cell = builder.element(base + 1)
            let text = builder.element(base + 2)
            let group = builder.element(base + 3)
            let display = builder.element(base + 4)
            let bare = builder.element(base + 5)
            let indicator = builder.element(base + 6)
            builder.setRole(row, kAXRowRole as String)
            builder.setRole(cell, kAXCellRole as String)
            builder.setRole(text, kAXStaticTextRole as String)
            builder.setAttribute(text, kAXValueAttribute as String, label)
            builder.setRole(group, kAXGroupRole as String)
            builder.setAttribute(group, kAXDescriptionAttribute as String, "groupe de défileur")
            builder.setRole(display, kAXSliderRole as String)
            builder.setRole(bare, kAXSliderRole as String)
            builder.setRole(indicator, "AXValueIndicator")
            for slider in [display, bare] {
                builder.setAttribute(slider, kAXValueAttribute as String, start)
                builder.setAttribute(slider, kAXMinValueAttribute as String, minimum)
                builder.setAttribute(slider, kAXMaxValueAttribute as String, maximum)
            }
            builder.setAttribute(display, kAXValueDescriptionAttribute as String, "\(Int(start)) \(unit)")
            builder.setChildren(group, [display])
            builder.setChildren(bare, [indicator])
            builder.setChildren(cell, [text, group, bare])
            builder.setChildren(row, [cell])
            rows.append(row)
        }
        builder.setChildren(table, rows)
        builder.setAttribute(table, kAXRowsAttribute as String, rows)
        builder.setChildren(window, [table])

        let displayID = 204, bareID = 205
        let runtime = builder.makeAXRuntime(
            appElement: builder.element(99),
            setAttributeHandler: { element, attribute, value in
                guard attribute == (kAXValueAttribute as String),
                      let number = (value as? NSNumber)?.doubleValue else { return false }
                let isBare = CFEqual(element, builder.element(bareID))
                let isDisplay = CFEqual(element, builder.element(displayID))
                recorder.record(isBare ? "bare" : isDisplay ? "display" : "other")
                func land(_ target: Double) {
                    for slider in [builder.element(displayID), builder.element(bareID)] {
                        builder.setAttribute(slider, kAXValueAttribute as String, target)
                    }
                    builder.setAttribute(builder.element(displayID), kAXValueDescriptionAttribute as String,
                                         "\(Int(target)) \(unit)")
                }
                switch behaviour {
                case .exact:
                    if isBare { land(number) }
                    else if isDisplay {
                        let current = (builder.attributeValue(element, kAXValueAttribute as String) as? Double) ?? start
                        land(current + (number > current ? 1 : -1))
                    }
                case .inert: break
                case .oneStepOnly:
                    let current = (builder.attributeValue(element, kAXValueAttribute as String) as? Double) ?? start
                    land(current + (number > current ? 1 : -1))
                }
                return true
            },
            performActionHandler: nil
        )
        return Fixture(builder: builder, window: window, runtime: runtime, recorder: recorder)
    }

    private func write(_ f: Fixture, label: String = "Dry:", _ value: Double,
                       gate: @escaping (Double, Bool) -> Bool = { _, _ in true })
        -> ControlsViewSliderParameterWriter.Outcome {
        ControlsViewSliderParameterWriter.writeAndVerify(
            label: label, in: f.window, requested: value, runtime: f.runtime, allowingWrite: gate)
    }

    @Test(arguments: ["Dry :", "Dry:"])
    func writesTheBareSliderAndReadsTheDisplaySliderBack(rowText: String) {
        let f = fixture(labels: [rowText])
        guard case let .verified(before, observed, display, wrote) = write(f, 30) else {
            Issue.record("expected a verified write"); return
        }
        #expect(before == 100)
        #expect(observed == 30)
        #expect(display == "30 %")
        #expect(wrote)
        // Only the bare slider was ever written, never the display slider.
        #expect(f.recorder.writtenIDs == ["bare"])
    }

    @Test func sameValueIsAVerifiedNoOpWithoutAWrite() {
        let f = fixture(start: 50)
        guard case let .verified(_, observed, _, wrote) = write(f, 50) else {
            Issue.record("expected a verified no-op"); return
        }
        #expect(observed == 50)
        #expect(!wrote)
        #expect(f.recorder.writtenIDs.isEmpty)
    }

    @Test(arguments: [-1.0, 101.0, 30.5, Double.nan, Double.infinity])
    func outOfRangeOrNonIntegerValuesAreRefusedWithoutAnyWrite(value: Double) {
        let f = fixture()
        guard case .invalidRequest = write(f, value) else {
            Issue.record("expected invalidRequest"); return
        }
        #expect(f.recorder.writtenIDs.isEmpty)
    }

    @Test func boundsComeFromTheSliderItself() {
        let f = fixture(start: 8, minimum: 0, maximum: 999, unit: "ms")
        guard case let .verified(_, observed, display, _) = write(f, 500) else {
            Issue.record("expected a verified write"); return
        }
        #expect(observed == 500)
        #expect(display == "500 ms")
    }

    @Test func aReadbackThatDoesNotMatchIsNotVerified() {
        let f = fixture(behaviour: .inert)
        guard case let .mismatch(before, observed, display, agreed, wrote) = write(f, 30) else {
            Issue.record("expected a mismatch"); return
        }
        #expect(before == 100)
        #expect(observed == 100)
        #expect(display == "100 %")
        #expect(agreed)
        #expect(wrote)
        // No guessed inverse: exactly the one write that was requested.
        #expect(f.recorder.writtenIDs == ["bare"])
    }

    @Test func movingOnlyTheDisplaySliderByOneStepIsNotVerified() {
        let f = fixture(behaviour: .oneStepOnly)
        guard case let .mismatch(_, observed, _, _, _) = write(f, 30) else {
            Issue.record("expected a mismatch"); return
        }
        #expect(observed == 99)
    }

    @Test func twoRowsWithTheSameLabelRefuseWithoutAnyWrite() {
        let f = fixture(labels: ["Dry :", "Dry:"])
        guard case let .bindFailed(failure) = write(f, 30) else {
            Issue.record("expected bindFailed"); return
        }
        #expect(failure == .row(.rowLabelAmbiguous))
        #expect(f.recorder.writtenIDs.isEmpty)
    }

    @Test func anUnknownLabelBindsNoRow() {
        let f = fixture(labels: ["Wet :", "Dry :"])
        guard case let .bindFailed(failure) = write(f, label: "Missing:", 30) else {
            Issue.record("expected bindFailed"); return
        }
        #expect(failure == .row(.rowLabelNotFound))
        #expect(f.recorder.writtenIDs.isEmpty)
    }

    @Test func aRowThatIsNotTheMeasuredShapeIsRefusedBeforeWriting() {
        let f = fixture()
        // Strip the display description: the row no longer has a described slider.
        f.builder.removeAttribute(f.builder.element(204), kAXValueDescriptionAttribute as String)
        guard case let .bindFailed(.shape) = write(f, 30) else {
            Issue.record("expected a shape refusal"); return
        }
        #expect(f.recorder.writtenIDs.isEmpty)
    }

    @Test func aGateThatRefusesStopsBeforeTheWrite() {
        let f = fixture()
        guard case let .notAllowed(before) = write(f, 30, gate: { _, beforeWrite in !beforeWrite }) else {
            Issue.record("expected notAllowed"); return
        }
        #expect(before == 100)
        #expect(f.recorder.writtenIDs.isEmpty)
    }

    @Test func aValueThatChangedWhileTheGateRanIsNotOverwritten() {
        let f = fixture()
        let outcome = write(f, 30, gate: { _, beforeWrite in
            if beforeWrite {
                for id in [204, 205] { f.builder.setAttribute(f.builder.element(id), kAXValueAttribute as String, 60.0) }
            }
            return true
        })
        guard case let .beforeChanged(before, _) = outcome else { Issue.record("expected beforeChanged"); return }
        #expect(before == 100)
        #expect(f.recorder.writtenIDs.isEmpty)
    }

    @Test func aValueThatChangesDuringTheLastCheckIsAnUnconfirmedReadback() {
        let f = fixture()
        let outcome = write(f, 30, gate: { _, beforeWrite in
            if !beforeWrite {
                for id in [204, 205] { f.builder.setAttribute(f.builder.element(id), kAXValueAttribute as String, 60.0) }
            }
            return true
        })
        guard case let .readbackLost(_, _, wrote) = outcome else { Issue.record("expected readbackLost"); return }
        #expect(wrote)
        #expect(f.recorder.writtenIDs == ["bare"])
    }

    @Test func aGateThatRefusesAfterTheWriteIsAnUnconfirmedReadback() {
        let f = fixture()
        guard case .readbackLost = write(f, 30, gate: { _, beforeWrite in beforeWrite }) else {
            Issue.record("expected readbackLost"); return
        }
    }

    @Test func chromaVerbAndTapeDelayContinuousRowsDeclareTheSliderWrite() throws {
        let chroma = try #require(StockPluginCatalog.entry(id: "logic.stock.effect.chromaverb"))
        let tape = try #require(StockPluginCatalog.entry(id: "logic.stock.effect.tape_delay"))
        let chromaKeys = ["dry", "wet", "predelay", "decay_time", "size", "density", "distance"]
        let tapeKeys = ["dry", "wet", "feedback", "low_cut", "high_cut", "flutter_rate", "flutter_intensity"]
        for (entry, keys) in [(chroma, chromaKeys), (tape, tapeKeys)] {
            for key in keys {
                let param = try #require(entry.parameters.first { $0.id == key })
                #expect(ControlsViewSliderParameterWriter.isSliderWrite(param))
                #expect(param.unit == "raw_ax_value")
                #expect(param.availabilityState == .inferred)
                #expect(param.provenance.evidence.contains { $0.contains("2026-12-28-controls-view-two-sliders") })
                #expect(!param.provenance.evidence.contains { $0.contains("read-only") })
                #expect(VerifiedPluginCatalog.paramCapability(pluginID: entry.id, paramKey: key) == .writeReadback)
            }
        }
        // The popup and the single-slider time rows stay read-only.
        #expect(chroma.parameters.first { $0.id == "room_type" }?.writeMethod == nil)
        #expect(tape.parameters.first { $0.id == "delay_time" }?.writeMethod == nil)
        #expect(tape.parameters.first { $0.id == "note" }?.writeMethod == nil)
        // Every writable row names its own live measurement.
        for (entry, keys, plugin) in [(chroma, chromaKeys, "chromaverb"), (tape, tapeKeys, "tape_delay")] {
            for key in keys {
                let param = try #require(entry.parameters.first { $0.id == key })
                let measured = try #require(param.provenance.inferenceReason?.contains("measured live 2026-12-28 fr-FR Logic 13.0 7801: \(plugin) \(key)"))
                #expect(measured)
            }
        }
    }
}
