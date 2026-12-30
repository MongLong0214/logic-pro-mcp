@preconcurrency import ApplicationServices
import Foundation
import MCP
import Testing
@testable import LogicProMCP

/// A fader, pan or send knob as Logic 13.0 moves it: AXIncrement and AXDecrement are ten steps, an
/// AXValue write is one step toward the value written, and Logic writes the value beside the control.
/// Every move is answered with an error, as some of Logic's are; only the reading counts.
final class SliderModel: @unchecked Sendable {
    let b: FakeAXRuntimeBuilder
    let element: AXUIElement
    let texts: [String]
    let lowest: Int
    private(set) var moves = 0
    private(set) var index: Int
    /// Moves after which the control no longer follows.
    var stuckAfter = Int.max
    var offsetSend = false
    var offsetOnDescent = false
    var retainOffsetAtBottom = false
    /// 13.0.1 (#2046): the write that reaches -∞ leaves the knob one step above the bottom; `settle` is what Logic does a moment later.
    var stopsAboveBottom = false
    func settle() { if stopsAboveBottom, index == 1 { index = 0; show() } }
    private(set) var bottomVisits = 0
    private(set) var highestIndex = 0

    init(_ texts: [String], lowest: Int = 0, at index: Int, in b: FakeAXRuntimeBuilder = .init(), element: AXUIElement? = nil) {
        self.b = b; self.element = element ?? b.element(91_000)
        self.texts = texts; self.lowest = lowest; self.index = index
        b.setRole(self.element, kAXSliderRole as String)
        b.setAttribute(self.element, kAXMinValueAttribute as String, lowest)
        b.setAttribute(self.element, kAXMaxValueAttribute as String, lowest + texts.count - 1)
        show()
    }
    private func show() {
        b.setAttribute(element, kAXValueAttribute as String, lowest + index)
        highestIndex = max(highestIndex, index)
        var shown = texts[index]
        if offsetSend, let db = Double(shown), db <= -6 {
            shown = AccessibilityChannel.levelText(db - 0.1)
        }
        b.setAttribute(element, kAXValueDescriptionAttribute as String, shown)
    }
    private func move(_ steps: Int) {
        moves += 1
        guard moves <= stuckAfter, !(stopsAboveBottom && steps < 0 && index == 1) else { return }
        // Upward the first step leads from the bottom straight to the lowest level; the place above it is only passed on the way down.
        let start = stopsAboveBottom && steps > 0 ? max(index, 1) : index
        index = min(max(start + steps, 0), texts.count - 1)
        if offsetOnDescent && steps < 0 { offsetSend = true }
        if index == 0 || (stopsAboveBottom && index == 1) {
            bottomVisits += 1
            if !retainOffsetAtBottom { offsetSend = false }
        }
        show()
    }
    func act(_ action: String) { move(action == kAXIncrementAction as String ? 10 : -10) }
    func write(_ value: Any) {
        let wanted = ((value as? NSNumber)?.intValue ?? lowest + index) - lowest
        if wanted != index { move(wanted > index ? 1 : -1) }
    }
    var runtime: AXHelpers.Runtime {
        b.makeAXRuntime(
            setAttributeHandler: { [self] target, _, value in if CFEqual(target, element) { write(value) }; return false },
            performActionHandler: { [self] target, action in if CFEqual(target, element) { act(action) }; return false })
    }
    var text: String { texts[index] }

    /// Read off Logic 13.0 step by step on 2026-12-23 (LB-107), without `dB`.
    static let fader = """
        -∞ -95.0 -90.0 -85.0 -80.0 -75.0 -70.0 -65.0 -60.0 -58.0 -56.0 -54.0 -52.0 -50.0 -48.0 -46.0
        -44.0 -42.0 -41.0 -40.0 -39.0 -38.0 -37.0 -36.0 -35.0 -34.0 -33.0 -32.0 -31.0 -30.0 -29.5 -29.0
        -28.5 -28.0 -27.5 -27.0 -26.5 -26.0 -25.5 -25.0 -24.5 -24.0 -23.5 -23.0 -22.5 -22.0 -21.5 -21.0
        -20.5 -20.0 -19.5 -19.0 -18.5 -18.0 -17.8 -17.6 -17.4 -17.2 -17.0 -16.8 -16.6 -16.4 -16.2 -16.0
        -15.8 -15.6 -15.4 -15.2 -15.0 -14.8 -14.6 -14.4 -14.2 -14.0 -13.8 -13.6 -13.4 -13.2 -13.0 -12.8
        -12.6 -12.4 -12.2 -12.0 -11.8 -11.6 -11.4 -11.2 -11.0 -10.8 -10.6 -10.4 -10.2 -10.0 -9.8 -9.6
        -9.4 -9.2 -9.0 -8.8 -8.6 -8.4 -8.2 -8.0 -7.8 -7.6 -7.4 -7.2 -7.0 -6.8 -6.6 -6.4 -6.2 -6.0 -5.9
        -5.8 -5.7 -5.6 -5.5 -5.4 -5.3 -5.2 -5.1 -5.0 -4.9 -4.8 -4.7 -4.6 -4.5 -4.4 -4.3 -4.2 -4.1 -4.0
        -3.9 -3.8 -3.7 -3.6 -3.5 -3.4 -3.3 -3.2 -3.1 -3.0 -2.9 -2.8 -2.7 -2.6 -2.5 -2.4 -2.3 -2.2 -2.1
        -2.0 -1.9 -1.8 -1.7 -1.6 -1.5 -1.4 -1.3 -1.2 -1.1 -1.0 -0.9 -0.8 -0.7 -0.6 -0.5 -0.4 -0.3 -0.2
        -0.1 0.0 0.1 0.2 0.3 0.4 0.5 0.6 0.7 0.8 0.9 1.0 1.1 1.2 1.3 1.4 1.5 1.6 1.7 1.8 1.9 2.0 2.1 2.2
        2.3 2.4 2.5 2.6 2.7 2.8 2.9 3.0 3.1 3.2 3.3 3.4 3.5 3.6 3.7 3.8 3.9 4.0 4.1 4.2 4.3 4.4 4.5 4.6
        4.7 4.8 4.9 5.0 5.1 5.2 5.3 5.4 5.5 5.6 5.7 5.8 5.9 6.0
        """.split(whereSeparator: \.isWhitespace).map(String.init)
    static let send = """
        -∞ -95.0 -93.0 -91.0 -89.0 -87.0 -85.0 -83.0 -81.0 -79.0 -77.0 -75.0 -73.0 -71.0 -69.0 -67.0
        -65.0 -63.0 -61.0 -59.0 -57.0 -55.0 -53.0 -51.0 -49.0 -48.0 -47.0 -46.0 -45.0 -44.0 -43.0 -42.0
        -41.0 -40.0 -39.0 -38.0 -37.0 -36.0 -35.0 -34.0 -33.0 -32.0 -31.0 -30.0 -29.0 -28.0 -27.0 -26.0
        -25.0 -24.0 -23.0 -22.0 -21.0 -20.0 -19.0 -18.0 -17.0 -16.0 -15.0 -14.0 -13.0 -12.0 -11.0 -10.0
        -9.0 -8.0 -7.0 -6.0 -5.9 -5.8 -5.7 -5.6 -5.5 -5.4 -5.3 -5.2 -5.1 -5.0 -4.9 -4.8 -4.7 -4.6 -4.5
        -4.4 -4.3 -4.2 -4.1 -4.0 -3.9 -3.8 -3.7 -3.6 -3.5 -3.4 -3.3 -3.2 -3.1 -3.0 -2.9 -2.8 -2.7 -2.6
        -2.5 -2.4 -2.3 -2.2 -2.1 -2.0 -1.9 -1.8 -1.7 -1.6 -1.5 -1.4 -1.3 -1.2 -1.1 -1.0 -0.9 -0.8 -0.7
        -0.6 -0.5 -0.4 -0.3 -0.2 -0.1 0.0 0.1 0.2 0.3 0.4 0.5 0.6 0.7 0.8 0.9 1.0 1.1 1.2 1.3 1.4 1.5
        1.6 1.7 1.8 1.9 2.0 2.1 2.2 2.3 2.4 2.5 2.6 2.7 2.8 2.9 3.0 3.1 3.2 3.3 3.4 3.5 3.6 3.7 3.8 3.9
        4.0 4.1 4.2 4.3 4.4 4.5 4.6 4.7 4.8 4.9 5.0 5.1 5.2 5.3 5.4 5.5 5.6 5.7 5.8 5.9 6.0
        """.split(whereSeparator: \.isWhitespace).map(String.init)
    static let pan = (-64...63).map(String.init)
}

@Suite("A fader, pan or send knob is moved on its own element")
struct SliderStepTests {
    static let sendLevels = SliderModel.send

    enum Control: String, CaseIterable, Sendable {
        case fader, send
        var levels: [String] { self == .fader ? SliderModel.fader : SliderModel.send }
        var scale: AccessibilityChannel.LevelScale { self == .fader ? .fader : .send }
    }

    private func go(_ knob: SliderModel, to target: String, isCurrent: () -> Bool = { true }) -> AccessibilityChannel.SliderStepResult {
        AccessibilityChannel.stepSlider(knob.element, runtime: knob.runtime, isCurrent: isCurrent,
            distance: { AccessibilityChannel.levelDistance(from: $0.text, to: AccessibilityChannel.level(target)!) },
            wait: {}, polls: 1, sampleDelay: {})
    }

    /// Every step from both ends and the middle, and both ends and 0.0 dB from every step.
    @Test(arguments: Control.allCases)
    func everyStepIsReachedInBothDirections(_ control: Control) {
        let levels = control.levels, last = levels.count - 1
        var pairs: [(Int, String)] = []
        for target in levels { pairs += [0, last / 2, last].map { ($0, target) } }
        for start in levels.indices { pairs += [levels[0], "0.0", levels[last]].map { (start, $0) } }
        var missed: [String] = [], most = 0
        for (start, target) in pairs {
            let knob = SliderModel(levels, at: start)
            if case .reached = go(knob, to: target), knob.text == target { most = max(most, knob.moves) } else { missed.append("\(levels[start]) to \(target)") }
        }
        #expect(missed.isEmpty, "\(missed.prefix(5))")
        #expect(most <= levels.count / 10 + 11, "\(most) moves")
    }

    @Test("a Send counted up again waits until the knob rests at the bottom (#2046)")
    func sendRealignsFromJustAboveTheBottom() {
        let levels = ["-∞"] + SliderModel.send
        for start in ["-35.0", "-75.0", "-95.0"] {
            let knob = SliderModel(levels, at: levels.firstIndex(of: start)!)
            knob.offsetSend = true
            knob.stopsAboveBottom = true
            var reason: String?
            let result = AccessibilityChannel.stepSlider(knob.element, runtime: knob.runtime, isCurrent: { knob.settle(); return true },
                sendTarget: -12, onStop: { reason = $0 }, distance: { AccessibilityChannel.levelDistance(from: $0.text, to: -12) },
                wait: {}, polls: 1, sampleDelay: { knob.settle() })
            guard case .reached = result else { Issue.record("\(start): \(result), \(reason ?? "")"); continue }
            #expect(knob.text == "-12.0")
            #expect(knob.bottomVisits > 0)
        }
    }

    /// The rule that refuses a level in advance and the steps Logic showed are the same steps.
    @Test(arguments: Control.allCases)
    func theRuleNamesExactlyLogicsSteps(_ control: Control) {
        let scale = control.scale, levels = control.levels
        for text in levels { #expect(scale.neighbours(of: AccessibilityChannel.level(text)!) == [], "\(text)") }
        for (lower, upper) in zip(levels, levels.dropFirst()) {
            let above = AccessibilityChannel.level(upper)!
            let between = lower == "-∞" ? above - 1 : (AccessibilityChannel.level(lower)! + above) / 2
            #expect(scale.neighbours(of: between) == [lower, upper])
        }
        #expect(scale.neighbours(of: 6.1) == ["6.0"])
    }

    /// The fader's text in the census of each language, `volume fader level, 0.0 dB` in English.
    @Test(arguments: ["en-US", "ko-KR", "ja-JP", "de-DE", "es-ES", "fr-FR", "it-IT", "pt-BR", "zh-CN", "zh-TW"])
    func aLevelIsReadInEveryLanguage(_ locale: String) throws {
        let census = try scriptContents("docs/observations/2026-12-12-\(locale)-mixer-channel_strips-census.json")
        let written = try #require(census.firstMatch(of: /, (0\.0 [^"]+)"/)?.1)
        let unit = String(written.dropFirst(4))
        #expect(AccessibilityChannel.level(String(written)) == 0)
        #expect(AccessibilityChannel.level("-6.0\u{A0}\(unit)") == -6)
        #expect(AccessibilityChannel.level("+0.7\(unit)") == 0.7)
        #expect(AccessibilityChannel.level("-∞\(unit)") == -.infinity)
        let fader = SliderModel(SliderModel.fader.map { $0 == "-∞" ? $0 : "\($0) \(unit)" }, at: 173)
        #expect(AXValueExtractors.levelDB(of: fader.element, runtime: fader.runtime) == "0.0")
        guard case .reached = go(fader, to: "-6.0") else { Issue.record("not reached"); return }
        #expect(fader.text == "-6.0 \(unit)")
    }

    @Test func aLevelIsReadWithTheRegionsDecimalMarkAndMinusSign() {
        #expect(AccessibilityChannel.level("-6,0") == -6)
        #expect(AccessibilityChannel.level("+0,7dB") == 0.7)
        #expect(AccessibilityChannel.level("\u{2212}6,0 dB") == -6)
        for text in ["", "dB", "-6,0,0", "-6.0 Hz", "dB 6", "left"] { #expect(AccessibilityChannel.level(text) == nil, "\(text)") }
        let knob = SliderModel(SliderModel.send.map { $0.replacingOccurrences(of: ".", with: ",") }, at: 40)
        guard case .reached = go(knob, to: "-6.0") else { Issue.record("not reached"); return }
        #expect(knob.text == "-6,0")
    }

    @Test func theExamplesOfTheRequest() {
        #expect(AccessibilityChannel.LevelScale.send.neighbours(of: -6.05) == ["-7.0", "-6.0"])
        #expect(AccessibilityChannel.LevelScale.send.neighbours(of: -50) == ["-51.0", "-49.0"])
        #expect(AccessibilityChannel.LevelScale.fader.neighbours(of: -6.05) == ["-6.2", "-6.0"])
    }

    /// Should Logic space its steps differently one day, the control still ends on one of the two steps.
    @Test(arguments: [0, 187])
    func aLevelBetweenTwoStepsStopsAtTheNearerOne(_ start: Int) {
        let knob = SliderModel(SliderModel.send, at: start)
        guard case .nearest(let reading, _) = go(knob, to: "-6.2") else { Issue.record("not nearest"); return }
        #expect(reading.text == "-6.0")
    }

    @Test(arguments: [true, false])
    func transientTargetRequiresOneFineCorrection(_ exact: Bool) {
        let knob = SliderModel(["-13.0", "-12.1", "-12.0"], at: 0)
        var slipped = false
        let result = AccessibilityChannel.stepSlider(knob.element, runtime: knob.runtime, isCurrent: { true },
            distance: { AccessibilityChannel.levelDistance(from: $0.text, to: -12) },
            wait: {}, polls: 1, sampleDelay: {
                if !slipped && knob.index == 2 {
                    slipped = true
                    knob.write(0)
                } else if !exact && slipped && knob.index == 2 {
                    // The adjacent step may itself skip the requested display.
                    knob.b.setAttribute(knob.element, kAXValueDescriptionAttribute as String, "-11.1")
                }
            })
        #expect(slipped)
        #expect(knob.moves == 3)
        if exact {
            guard case .reached(let reading) = result else { Issue.record("correction failed"); return }
            #expect(reading.text == "-12.0")
        } else {
            #expect(result.neighbours == ["-12.1", "-11.1"])
        }
    }

    @Test(arguments: [true, false], [true, false])
    func anOffsetSendReturnsToSilenceOnlyOnce(_ resets: Bool, afterLanding: Bool) throws {
        let levels = SliderModel.send
        let target = try #require(levels.firstIndex(of: "-12.0"))
        let zero = try #require(levels.firstIndex(of: "0.0"))
        let knob = SliderModel(levels, at: afterLanding ? target - 10 : target + 3)
        knob.offsetOnDescent = true
        knob.retainOffsetAtBottom = !resets
        var slipped = false
        let result = AccessibilityChannel.stepSlider(knob.element, runtime: knob.runtime,
            isCurrent: { true }, sendTarget: -12,
            distance: { AccessibilityChannel.levelDistance(from: $0.text, to: -12) },
            wait: {}, polls: 1, sampleDelay: {
                // The first -12.0 settles at -12.1. Every subsequent 1 dB
                // step keeps that offset until the knob reaches silence.
                if afterLanding && !slipped && knob.index == target {
                    slipped = true
                    knob.offsetSend = true
                    knob.b.setAttribute(knob.element, kAXValueDescriptionAttribute as String, "-12.1")
                }
            })
        if afterLanding { #expect(slipped) } else { #expect(!slipped) }
        #expect(knob.bottomVisits == 1)
        #expect(knob.highestIndex <= zero)
        #expect(knob.moves <= 188)
        if resets {
            guard case .reached(let reading) = result else { Issue.record("send did not realign"); return }
            #expect(reading.text == "-12.0")
        } else {
            #expect(result.neighbours == ["-12.1", "-11.1"])
        }
    }

    @Test(arguments: [-55.0, -20.0, -12.0])
    func descendingSendUsesTheGridMeasuredFromSilence(_ target: Double) throws {
        let levels = SliderModel.send
        let zero = try #require(levels.firstIndex(of: "0.0"))
        let knob = SliderModel(levels, at: zero)
        knob.offsetOnDescent = true
        let result = AccessibilityChannel.stepSlider(knob.element, runtime: knob.runtime,
            isCurrent: { true }, sendTarget: target,
            distance: { AccessibilityChannel.levelDistance(from: $0.text, to: target) },
            wait: {}, polls: 1, sampleDelay: {})
        guard case .reached(let reading) = result else { Issue.record("send did not realign"); return }
        #expect(reading.text == AccessibilityChannel.levelText(target))
        #expect(knob.bottomVisits == 1)
        #expect(knob.highestIndex == zero)
    }

    @Test func aStuckSendAtSilenceReportsTheFailedDirection() {
        let knob = SliderModel(SliderModel.send, at: 0)
        knob.stuckAfter = 0
        var reason: String?
        let result = AccessibilityChannel.stepSlider(knob.element, runtime: knob.runtime,
            isCurrent: { true }, sendTarget: -12, onStop: { reason = $0 },
            distance: { AccessibilityChannel.levelDistance(from: $0.text, to: -12) },
            wait: {}, polls: 2)
        guard case .stopped = result else { Issue.record("stuck send accepted"); return }
        #expect(reason == "ascending_movement_timeout")
        #expect(knob.moves == 1)
    }

    @Test func aDriftingInitialMatchNeverAuthorizesAMove() {
        let knob = SliderModel(["-12.1", "-12.0"], at: 1)
        let result = AccessibilityChannel.stepSlider(knob.element, runtime: knob.runtime, isCurrent: { true },
            distance: { AccessibilityChannel.levelDistance(from: $0.text, to: -12) },
            sampleDelay: { knob.b.setAttribute(knob.element, kAXValueDescriptionAttribute as String, "-12.1") })
        guard case .stopped = result else { Issue.record("transient match accepted"); return }
        #expect(knob.moves == 0)
    }

    @Test func aSliderThatIsNoLongerTheCallersIsNotMoved() {
        let knob = SliderModel(SliderModel.send, at: 40)
        guard case .stopped = go(knob, to: "-6", isCurrent: { false }) else { Issue.record("moved on"); return }
        #expect(knob.moves == 0)
    }

    @Test(arguments: [("-6.0 dB", -6.0), ("+0.7dB", 0.7), ("-95.0", -95), ("0", 0)] as [(String, Double)])
    func logicsLevelTextsAreRead(_ text: String, _ value: Double) {
        #expect(AccessibilityChannel.level(text) == value)
    }

    @Test func anythingElseIsNotALevel() {
        #expect(AccessibilityChannel.level("-∞ dB") == -.infinity)
        for text in ["", "dB", "loud", "nan", "inf"] { #expect(AccessibilityChannel.level(text) == nil) }
    }
}

/// `set_volume`, `set_pan` and `set_master_volume` on a project of two tracks with its Mixer.
@Suite("Volume and pan are moved on the channel's own element")
struct MixerLevelWriteTests {
    private final class Project: @unchecked Sendable {
        let b = FakeAXRuntimeBuilder()
        let app: AXUIElement, window: AXUIElement, mixer: AXUIElement
        var sliders: [String: SliderModel] = [:]
        private var id = 93_000
        private(set) var strips: [AXUIElement] = [], names: [AXUIElement] = []

        init(masters: Int = 1) {
            app = b.element(92_000); window = b.element(92_001); mixer = b.element(92_002)
            let rail = make(kAXGroupRole as String, "트랙 헤더")
            b.setChildren(rail, ["Audio 1", "Master"].enumerated().map { index, name in
                let header = make(kAXLayoutItemRole as String, "1개의 ‘\(name)’ 트랙")
                let field = make(kAXTextFieldRole as String, name)
                names.append(field)
                b.setChildren(header, [field, slider("header fader \(index)", "volume", SliderModel.fader, at: 173),
                                       slider("header pan \(index)", "pan", SliderModel.pan, at: 64)])
                return header
            })
            b.setRole(mixer, kAXLayoutAreaRole as String); b.setAttribute(mixer, kAXDescriptionAttribute as String, "Mixer")
            strips = [strip("Audio 1", pan: true), strip("Master", pan: true)] + (0..<masters).map { _ in strip("Master", pan: false) }
            b.setChildren(mixer, strips)
            b.setRole(window, kAXWindowRole as String)
            b.setAttribute(window, kAXDocumentAttribute as String, "file:///tmp/Levels.logicx")
            b.setChildren(window, [rail, mixer])
            b.setAttribute(app, kAXMainWindowAttribute as String, window); b.setAttribute(app, kAXWindowsAttribute as String, [window])
        }
        private func make(_ role: String, _ description: String) -> AXUIElement {
            id += 1; let e = b.element(id); b.setRole(e, role); b.setAttribute(e, kAXDescriptionAttribute as String, description); return e
        }
        private func slider(_ key: String, _ description: String, _ texts: [String], at index: Int, lowest: Int = 0) -> AXUIElement {
            let e = make(kAXSliderRole as String, description)
            sliders[key] = SliderModel(texts, lowest: lowest, at: index, in: b, element: e); return e
        }
        private func strip(_ name: String, pan: Bool) -> AXUIElement {
            let n = strips.count + sliders.keys.filter { $0.hasPrefix("fader") }.count, strip = make(kAXLayoutItemRole as String, name)
            let field = make(kAXTextFieldRole as String, "이름"); b.setAttribute(field, kAXValueAttribute as String, name)
            b.setChildren(strip, [field, slider("fader \(n)", "volume fader", SliderModel.fader, at: 173)]
                + (pan ? [slider("pan \(n)", "pan", SliderModel.pan, at: 64, lowest: -64)] : [make(kAXButtonRole as String, "dim")]))
            return strip
        }
        var runtime: AXLogicProElements.Runtime {
            b.makeLogicRuntime(appElement: app, setAttributeHandler: { [self] e, _, value in
                sliders.values.first { CFEqual($0.element, e) }?.write(value); return false
            }, performActionHandler: { [self] e, action in
                sliders.values.first { CFEqual($0.element, e) }?.act(action); return false
            })
        }
        /// The sliders that were moved.
        var moved: [String] { sliders.filter { $0.value.moves > 0 }.keys.sorted() }
        func send(_ operation: String, _ params: [String: String], strip: Int? = nil) throws -> [String: Any] {
            let held = strip.map { AXMixerStripBinding.Binding(window: window, mixer: mixer, strip: strips[$0], document: "file:///tmp/Levels.logicx") }
            let result = AXMixerStripBinding.$current.withValue(held) {
                switch operation {
                case "master": AccessibilityChannel.defaultSetMasterLevel(params: params, runtime: runtime)
                default: AccessibilityChannel.defaultSetMixerValue(params: params, target: operation == "pan" ? .pan : .volume, runtime: runtime)
                }
            }
            return try #require(sharedJSONObject(result.message))
        }
    }

    @Test(arguments: ["-6.0", "-6", "-∞", "6.0", "-41.0", "0.7"])
    func volumeStandsOnTheLevelLogicShows(_ level: String) throws {
        let p = Project(), r = try p.send("volume", ["index": "0", "level_db": level])
        let shown = AccessibilityChannel.levelText(try #require(AccessibilityChannel.level(level)))
        #expect(r["state"] as? String == "A")
        #expect(r["level_db"] as? String == shown)
        #expect(r["level_db_before"] as? String == "0.0")
        #expect(p.sliders["header fader 0"]?.text == shown)
        #expect(p.moved == ["header fader 0"])
    }

    @Test func aStripReferenceMovesThatStripsFader() throws {
        let p = Project(), r = try p.send("volume", ["index": "1", "level_db": "-6.0"], strip: 1)
        #expect(r["state"] as? String == "A")
        #expect(r["mixer_strip_index"] as? Int == 1)
        #expect(p.moved == ["fader 1"])
    }

    @Test(arguments: [("volume", nil), ("volume", 0), ("master", nil)] as [(String, Int?)])
    func aLevelBetweenTwoStepsIsRefusedWithBothAndNothingMoved(_ operation: String, _ strip: Int?) throws {
        let p = Project(), r = try p.send(operation, ["index": "0", "level_db": "-6.05"], strip: strip)
        #expect(r["state"] as? String == "C")
        #expect(r["neighbouring_levels"] as? [String] == ["-6.2", "-6.0"])
        let attempted = try #require(r["write_attempted"] as? Bool)
        #expect(!attempted)
        #expect(p.moved == [])
    }

    @Test(arguments: ["volume", "master"])
    func aFaderThatAlreadyStandsThereIsStateAWithoutAMove(_ operation: String) throws {
        let p = Project(), r = try p.send(operation, ["index": "0", "level_db": "0.0"])
        #expect(r["state"] as? String == "A")
        let attempted = try #require(r["write_attempted"] as? Bool)
        #expect(!attempted)
        #expect(p.moved == [])
    }

    /// 0.0 dB asked and -0.1 dB left is no success.
    @Test func aFaderThatStopsShortIsNotStateA() throws {
        let p = Project(), fader = try #require(p.sliders["header fader 0"])
        _ = try p.send("volume", ["index": "0", "level_db": "-∞"])
        // Nineteen moves up from the bottom: seventeen of ten steps, two of one, and it stands on -0.1 dB.
        fader.stuckAfter = fader.moves + 19
        let r = try p.send("volume", ["index": "0", "level_db": "0.0"])
        #expect(r["state"] as? String == "B")
        #expect(r["level_db"] as? String == fader.text)
        #expect(fader.text != "0.0")
    }

    /// The header element is a row: when another track shows up in it, the next move is not made.
    @Test func aRowThatShowsAnotherTrackIsNotMovedOn() throws {
        let p = Project(), fader = try #require(p.sliders["header fader 0"])
        let once = p.b.makeLogicRuntime(appElement: p.app, setAttributeHandler: nil, performActionHandler: { e, action in
            fader.act(action); p.b.setAttribute(p.names[0], kAXDescriptionAttribute as String, "Moved here"); return true
        })
        let r = try #require(sharedJSONObject(AccessibilityChannel.defaultSetMixerValue(
            params: ["index": "0", "level_db": "-20.0"], target: .volume, runtime: once).message))
        #expect(r["state"] as? String == "B")
        #expect(r["level_db"] is NSNull)
        #expect(fader.moves == 1)
    }

    @Test(arguments: [(-1.0, "-64"), (1.0, "63"), (0.0, "0"), (0.5, "32"), (-0.5, "-32"), (0.3, "19")], [nil, 0] as [Int?])
    func panStandsOnLogicsNearestStep(_ request: (Double, String), _ strip: Int?) throws {
        let p = Project(), r = try p.send("pan", ["index": "0", "pan": "\(request.0)"], strip: strip)
        let key = strip == nil ? "header pan 0" : "pan 0"
        #expect(r["state"] as? String == "A")
        #expect(p.sliders[key]?.text == request.1)
        let observed = try #require(r["observed"] as? Double)
        #expect(abs(observed - request.0) <= 0.008)
        #expect(p.moved == (request.1 == "0" ? [] : [key]))
    }

    /// A track named Master stands beside the real one.
    @Test func theMasterStripsOwnFaderIsMoved() throws {
        let p = Project(), r = try p.send("master", ["level_db": "-6.0"])
        #expect(r["state"] as? String == "A")
        #expect(r["strip"] as? String == "Master")
        #expect(r["level_db"] as? String == "-6.0")
        #expect(p.moved == ["fader 2"])
    }

    @Test(arguments: [0, 2])
    func anUnsettledMasterIsRefusedWithNothingMoved(_ masters: Int) throws {
        let p = Project(masters: masters), r = try p.send("master", ["level_db": "-6.0"])
        #expect(r["state"] as? String == "C")
        let hint = try #require(r["hint"] as? String)
        #expect(hint.contains("Master/VCA filter"))
        #expect(p.moved == [])
    }

    /// The 0 to 1 scale is refused before a channel is asked, with the new form.
    @Test(arguments: ["set_volume", "set_master_volume", "set_send_level_verified", "ensure_aux_bus_verified"], ["value", "volume"])
    func theOldScaleIsRefused(_ command: String, _ key: String) async throws {
        let router = ChannelRouter(), channel = MockChannel(id: .accessibility)
        await router.register(channel)
        var params: [String: Value] = [key: .double(0.6), "level_db": .string("-6.0")]
        if command == "set_volume" || command == "ensure_aux_bus_verified" { params["track"] = .int(0) }
        if command == "set_send_level_verified" {
            params["target_ref"] = .string("mix_test")
            params["ordinal"] = .int(0)
            params["expected_current"] = .string("-∞")
        }
        for request in [params, params.filter { $0.key != "level_db" }] {
            #expect(LogicProServer.strictParamValidationResult(tool: "logic_mixer", command: command, params: request) == nil)
            let result = await MixerDispatcher.handle(command: command, params: request, router: router, cache: StateCache(), verifiedGate: VerifiedOpGate())
            let body = try #require(sharedJSONObject(sharedToolText(result)))
            #expect(body["state"] as? String == "C")
            let writeAttempted = try #require(body["write_attempted"] as? Bool)
            #expect(!writeAttempted)
            let hint = try #require(body["hint"] as? String)
            #expect(hint.contains("\"level_db\":\"-6.0\""))
            if command == "set_send_level_verified" {
                #expect(hint.contains("target_ref") && hint.contains("ordinal") && hint.contains("expected_current"))
            }
        }
        #expect(await channel.executedOps.isEmpty)
    }

    @Test func oldSendLevelPointsToTheVerifiedCommand() async throws {
        for command in ["set_send", "set_send_level_verified", "ensure_aux_bus_verified"] {
            let params: [String: Value] = ["level": .double(0.33)]
            #expect(LogicProServer.strictParamValidationResult(tool: "logic_mixer", command: command, params: params) == nil)
            let result = await MixerDispatcher.handle(command: command, params: params, router: ChannelRouter(),
                                                       cache: StateCache(), verifiedGate: VerifiedOpGate())
            let body = try #require(sharedJSONObject(sharedToolText(result)))
            let hint = try #require(body["hint"] as? String)
            #expect(body["state"] as? String == "C")
            #expect(hint.contains("\"level_db\":\"-6.0\""))
            if command == "set_send" {
                #expect(body["error"] as? String == "command_not_exposed")
                #expect(hint.contains("set_send_level_verified"))
            }
        }
    }

    @Test(arguments: [(.string("-6.0"), "-6.0"), (.int(-6), "-6.0"), (.double(-6.2), "-6.2"), (.string("-∞"), "-∞"), (.string("-6 dB"), "-6.0")] as [(Value, String)])
    func aLevelIsTakenAsLogicWritesItOrAsANumber(_ value: Value, _ level: String) async throws {
        let router = ChannelRouter(), channel = MockChannel(id: .accessibility)
        await router.register(channel)
        _ = await MixerDispatcher.handle(command: "set_master_volume", params: ["level_db": value], router: router, cache: StateCache(), verifiedGate: VerifiedOpGate())
        let sent = try #require(await channel.executedOps.first?.1["level_db"])
        #expect(AccessibilityChannel.level(sent) == AccessibilityChannel.level(level))
    }
}
