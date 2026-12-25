@preconcurrency import ApplicationServices
import Foundation
import Testing
@testable import LogicProMCP

/// Fake window list and keyboard owner. `coverAfter` puts a permission question in front once that
/// many events have gone out; every event that goes out is recorded.
private final class FakeScreen: @unchecked Sendable {
    static let logic: pid_t = 100
    static let other: pid_t = 200

    private let lock = NSLock()
    private var log: [String] = []
    private var covered: Bool
    private let coverAfter: Int?
    let point = CGPoint(x: 50, y: 50)

    init(covered: Bool = false, coverAfter: Int? = nil) {
        self.covered = covered
        self.coverAfter = coverAfter
    }

    var events: [String] { lock.withLock { log } }
    func cover() { lock.withLock { covered = true } }

    private func went(_ event: String) -> Bool {
        lock.withLock {
            log.append(event)
            if log.count == coverAfter { covered = true }
            return true
        }
    }

    static func window(_ pid: pid_t, layer: Int = 0, alpha: Double = 1, x: Double = 0) -> [String: Any] {
        [kCGWindowOwnerPID as String: NSNumber(value: pid), kCGWindowLayer as String: NSNumber(value: layer),
         kCGWindowAlpha as String: NSNumber(value: alpha), kCGWindowOwnerName as String: "App\(pid)",
         kCGWindowBounds as String: ["X": x, "Y": 0.0, "Width": 100.0, "Height": 100.0]]
    }

    var asking: InputGuard {
        InputGuard(
            pointRefusal: { [self] point in
                let question = lock.withLock { covered } ? [Self.window(Self.other, layer: 8)] : []
                return InputGuard.pointRefusal(
                    at: point, windows: question + [Self.window(Self.logic)], logicPID: Self.logic, ownPID: 1)
            },
            keyRefusal: { [self] in lock.withLock { covered } ? "a question is open" : nil })
    }

    var mouse: AXMouseHelper.Runtime {
        AXMouseHelper.Runtime(
            postMouseEvent: { [self] type, _, count in
                went(type == .leftMouseDown ? "down\(count)" : type == .leftMouseUp ? "up\(count)" : "move")
            },
            postKeyEvent: { [self] in went("key\($0)") },
            postUnicodeScalar: { [self] in went(String(UnicodeScalar($0)!)) },
            sleepMicros: { _ in },
            postFlaggedKeyEvent: { [self] key, _ in went("chord\(key)") }
        ).guarded(by: asking)
    }
}

@Suite("Clicks and keys go to Logic only")
struct InputGuardTests {
    private static let at = CGPoint(x: 50, y: 50)
    private func refusal(_ windows: [[String: Any]]?) -> String? {
        InputGuard.pointRefusal(at: Self.at, windows: windows, logicPID: FakeScreen.logic, ownPID: 1)
    }

    // MARK: - What is on top

    @Test func theTopmostWindowAtThePointDecides() throws {
        let logic = FakeScreen.window(FakeScreen.logic)
        #expect(refusal([logic]) == nil)
        #expect(refusal([FakeScreen.window(FakeScreen.logic, layer: 101), logic]) == nil, "Logic's own popover")
        #expect(refusal([FakeScreen.window(FakeScreen.other, x: 500), logic]) == nil, "beside the point")
        #expect(refusal([FakeScreen.window(FakeScreen.other, alpha: 0), logic]) == nil, "fully transparent")
        #expect(refusal([FakeScreen.window(1), logic]) == nil, "our own window")
        #expect(refusal([FakeScreen.window(5, layer: Int(CGWindowLevelForKey(.cursorWindow))), logic]) == nil, "the pointer")
        for layer in [0, 3, 8, 25] {
            let cause = try #require(refusal([FakeScreen.window(FakeScreen.other, layer: layer), logic]))
            #expect(cause.contains("App200"))
        }
    }

    /// Notification Center's window covers the screen while a small banner shows.
    @Test func onlyTheBannerItselfOfANotificationIsInTheWay() {
        let center = pid_t(300), logic = FakeScreen.window(FakeScreen.logic)
        func refusal(_ windows: [[String: Any]], receiver: pid_t?) -> String? {
            InputGuard.pointRefusal(at: Self.at, windows: windows, logicPID: FakeScreen.logic, ownPID: 1,
                                    isNotificationCenter: { $0 == center }, receiver: { _ in receiver })
        }
        let cover = FakeScreen.window(center, layer: 21)
        #expect(refusal([cover, logic], receiver: FakeScreen.logic) == nil)
        #expect(refusal([cover, logic], receiver: center) != nil, "on the banner")
        #expect(refusal([cover, logic], receiver: nil) != nil, "not read")
        #expect(refusal([cover, FakeScreen.window(FakeScreen.other), logic], receiver: FakeScreen.logic) != nil, "another app below")
        #expect(refusal([FakeScreen.window(FakeScreen.other, layer: 8), logic], receiver: FakeScreen.logic) != nil, "any other owner")
    }

    @Test func whatDoesNotReadIsARefusal() {
        #expect(refusal(nil) != nil)
        #expect(refusal([]) != nil)
        #expect(refusal([[:], FakeScreen.window(FakeScreen.logic)]) != nil)
        #expect(InputGuard.pointRefusal(
            at: Self.at, windows: [FakeScreen.window(FakeScreen.logic)], logicPID: nil, ownPID: 1) != nil)
    }

    @Test func aKeyNeedsBothReadingsToNameLogic() {
        func seen(_ windows: [[String: Any]], focus: pid_t?) -> String? {
            InputGuard.keyRefusal(ProcessUtils.keyboardOwnershipObservation(
                windows: windows, focusedApplicationPID: focus,
                bundleIDForPID: { $0 == FakeScreen.logic ? "com.apple.logic10" : "com.apple.UserNotificationCenter" }))
        }
        let logic = FakeScreen.window(FakeScreen.logic)
        #expect(seen([logic], focus: FakeScreen.logic) == nil)
        #expect(seen([logic], focus: nil) != nil, "unread")
        #expect(seen([logic], focus: FakeScreen.other) != nil)
        #expect(seen([FakeScreen.window(FakeScreen.other, layer: 8), logic], focus: FakeScreen.logic) != nil)
    }

    // MARK: - Nothing goes out

    @Test func nothingIsSentWhileCovered() {
        let screen = FakeScreen(covered: true)
        let mouse = screen.mouse
        let clicked = AXMouseHelper.click(at: screen.point, runtime: mouse)
        let doubled = AXMouseHelper.doubleClick(at: screen.point, runtime: mouse)
        let typed = AXMouseHelper.typeText("ab", runtime: mouse)
        let numbered = AXMouseHelper.typeText("12", runtime: mouse)
        let chord = mouse.postFlaggedKeyEvent(40, .maskAlternate)
        let moved = mouse.postMouseEvent(.mouseMoved, screen.point, 0)
        let loneUp = mouse.postMouseEvent(.leftMouseUp, screen.point, 1)
        #expect([clicked, doubled, typed, numbered, chord, moved, loneUp].allSatisfy { !$0 })
        AXMouseHelper.pressEscape(runtime: mouse)
        #expect(screen.events.isEmpty)
    }

    /// The question opens after the n-th event. Only the release of a button that is down follows.
    @Test(arguments: [
        (1, ["move"]),
        (2, ["move", "down1", "up1"]),
        (3, ["move", "down1", "up1"]),
        (4, ["move", "down1", "up1", "down2", "up2"]),
        (5, ["move", "down1", "up1", "down2", "up2"]),
        (6, ["move", "down1", "up1", "down2", "up2", "1"]),
        (7, ["move", "down1", "up1", "down2", "up2", "1", "2"]),
        (99, ["move", "down1", "up1", "down2", "up2", "1", "2", "key53"]),
    ] as [(Int, [String])])
    func aQuestionInTheMiddleEndsTheInput(after count: Int, sent: [String]) {
        let screen = FakeScreen(coverAfter: count)
        let mouse = screen.mouse
        let log = InputCutOff()
        InputCutOff.$current.withValue(log) {
            _ = mouse.postMouseEvent(.mouseMoved, screen.point, 0)
            AXMouseHelper.doubleClick(at: screen.point, runtime: mouse)
            _ = AXMouseHelper.typeText("12", runtime: mouse)
            AXMouseHelper.pressEscape(runtime: mouse)
        }
        #expect(screen.events == sent)
        if count == 99 { #expect(log.seen.cause == nil) } else { #expect(log.seen.cause != nil) }
    }

    @Test func aPreparedClickReleasesOnlyWhatItPressed() throws {
        let covered = FakeScreen(covered: true)
        let refused = try #require(covered.mouse.prepareMouseClick(covered.point, 1))
        let down = refused.postDown(), up = refused.postUp()
        #expect(!down)
        #expect(!up)
        #expect(covered.events.isEmpty)

        let screen = FakeScreen(coverAfter: 1)
        let click = try #require(screen.mouse.prepareMouseClick(screen.point, 1))
        let pressed = click.postDown(), released = click.postUp()
        #expect(pressed)
        #expect(released)
        #expect(screen.events == ["down1", "up1"])
    }

    /// The question closes again before Return: half an input must not be committed.
    @Test func anInputThatWasCutOffIsNotCompletedLater() {
        let log = InputCutOff()
        InputCutOff.$current.withValue(log) {
            let refused = InputCutOff.admits("covered")
            let later = InputCutOff.admits(nil)
            #expect(!refused)
            #expect(!later, "also when nothing had gone out before")
        }
        #expect(log.seen == .init(sent: 0, cause: "covered"))
    }

    @Test func workOnAnotherQueueStillBelongsToTheCall() async {
        let log = InputCutOff()
        await InputCutOff.$current.withValue(log) {
            _ = await BlockingWork.run { InputCutOff.sent(true) }
            let work = InputCutOff.carried { InputCutOff.admits("covered") }
            _ = await Task.detached { work() }.value
            let next = InputCutOff.admits(nil)
            #expect(!next)
        }
        #expect(log.seen == .init(sent: 1, cause: "covered"))
    }

    // MARK: - The answer

    private func body(_ text: String, _ seen: InputCutOff.State) throws -> (json: [String: Any], isError: Bool) {
        let answer = try #require(InputCutOff.answer(text, for: seen))
        return (try #require(sharedJSONObject(answer.text)), answer.isError)
    }

    @Test func theAnswerSaysWhatWentOut() throws {
        #expect(InputCutOff.answer("{}", for: .init()) == nil)
        let claimed = HonestContract.encodeStateB(reason: .readbackUnavailable, extras: ["sent": true])
        let nothing = try body(claimed, .init(sent: 0, cause: "covered"))
        #expect(nothing.json["state"] as? String == "C")
        let hint = try #require(nothing.json["hint"] as? String)
        #expect(hint.contains("covered"))
        #expect(nothing.isError)

        let failed = HonestContract.encodeStateC(error: .axWriteFailed, hint: "typing stopped")
        let some = try body(failed, .init(sent: 3, cause: "covered"))
        #expect(some.json["state"] as? String == "B")
        #expect(some.json["input_events_sent"] as? Int == 3)
        #expect(some.json["stopped_with"] as? String == "ax_write_failed")
        let retry = try #require(some.json["safe_to_retry"] as? Bool)
        #expect(!retry)
        #expect(some.isError)

        let prose = try body("done", .init(sent: 0, cause: "covered"))
        #expect(prose.json["state"] as? String == "C")
        let read = try body(HonestContract.encodeStateA(), .init(sent: 2, cause: "covered"))
        #expect(read.json["state"] as? String == "A")
        #expect(!read.isError)
    }

    // MARK: - Library rows

    private func rowRun(hit: Int, system: Int, covered: Bool = false, coverAtMove: Bool = false) -> (events: [String], moved: Bool, clicked: Bool) {
        let b = FakeAXRuntimeBuilder()
        let app = b.element(1), row = b.element(2)
        nonisolated(unsafe) let desktop = AXUIElementCreateSystemWide()
        let elements = [2: row, 3: b.element(3)]
        nonisolated(unsafe) let hits = (app: elements[hit], system: elements[system])
        let ax = b.makeAXRuntime(
            appElement: app, setAttributeHandler: nil, performActionHandler: nil,
            elementAtPosition: { root, _ in .success(CFEqual(root, desktop) ? hits.system : hits.app) })
        let logic = AXLogicProElements.Runtime(
            logicProPID: { 4242 }, ax: ax, executeAppleScript: { _ in .error("unused") })
        let screen = FakeScreen(covered: covered)
        var moved = false
        let clicked = LibraryAccessor.postOnRow(
            row, at: screen.point, logic: logic, mouse: screen.raw, asking: screen.asking, activate: {},
            movePointer: { _ in moved = true; if coverAtMove { screen.cover() } },
            post: { AXMouseHelper.doubleClick(at: screen.point, runtime: $0) })
        return (screen.events, moved, clicked)
    }

    @Test func aLibraryRowIsClickedOnlyWhenItLiesAtThePoint() {
        let good = rowRun(hit: 2, system: 2)
        #expect(good.events == ["down1", "up1", "down2", "up2"])
        #expect(good.clicked)
        for bad in [rowRun(hit: 3, system: 2), rowRun(hit: 2, system: 3), rowRun(hit: 9, system: 2),
                    rowRun(hit: 2, system: 9), rowRun(hit: 2, system: 2, covered: true)] {
            #expect(bad.events.isEmpty)
            #expect(!bad.moved)
            #expect(!bad.clicked)
        }
        let late = rowRun(hit: 2, system: 2, coverAtMove: true)
        #expect(late.moved)
        #expect(late.events.isEmpty)
        #expect(!late.clicked)
    }

    // MARK: - Keys inside scripts

    /// Runs a script with the check before each key. The probe reports a question once `keys` keys
    /// went out, and a key line writes to the log instead of typing: no app is asked, no key is sent.
    private func keysTyped(by source: String, questionAfter keys: Int) throws -> (typed: [String], wentOn: Bool, cut: (sent: Int, cause: String)?) {
        let guarded = ScriptedKeys.guarding(source, probe: "if my lpmKeysSent is \(keys) then set my lpmInputCut to \"a question\"")
        let harmless = guarded
            .replacingOccurrences(of: #"(?m)^(\s*)key code (\d+).*$"#, with: "$1log \"KEY $2\"", options: .regularExpression)
            .replacingOccurrences(of: #"(?m)^(\s*)keystroke return.*$"#, with: "$1log \"KEY return\"", options: .regularExpression)
            .replacingOccurrences(of: #"(?m)^(\s*)keystroke "([^"]*)".*$"#, with: "$1log \"KEY $2\"", options: .regularExpression)
        try #require(!harmless.contains("System Events"))
        let process = Process(), pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        process.arguments = ["-e", harmless]
        process.standardError = pipe
        process.standardOutput = FileHandle.nullDevice
        try process.run()
        let text = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        let typed = text.split(whereSeparator: \.isNewline).compactMap { line in
            line.hasPrefix("KEY ") ? String(line.dropFirst(4)) : nil
        }
        return (typed, text.contains("PRESSED"), ScriptedKeys.cutOff(in: text))
    }

    /// Each error is caught, as in the import script. After a refusal the script is over: no later key,
    /// and no later press on a button either.
    @Test(arguments: [0, 1, 2, 3])
    func aQuestionBetweenTwoScriptedKeysEndsTheTyping(after keys: Int) throws {
        let source = """
        try
            keystroke "/"
        end try
        try
            keystroke return
        on error
            key code 53
        end try
        key code 53   -- Escape
        log "PRESSED"
        """
        let run = try keysTyped(by: source, questionAfter: keys)
        if keys == 3 { #expect(run.wentOn) } else { #expect(!run.wentOn) }
        #expect(run.typed == Array(["/", "return", "53"].prefix(keys)))
        if keys == 3 { #expect(run.cut == nil) } else {
            let cut = try #require(run.cut)
            #expect(cut.sent == keys)
            #expect(cut.cause == "a question")
        }
    }

    private final class Scripts: @unchecked Sendable {
        private let lock = NSLock()
        private var all: [String] = []
        func add(_ script: String) { lock.withLock { all.append(script) } }
        var last: String? { lock.withLock { all.last } }
    }

    @Test func everyKeyOfTheRealScriptsIsAskedFor() async throws {
        let scripts = Scripts()
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("lpm-guard-\(UUID().uuidString).mid")
        try Data("MThd".utf8).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        _ = await AccessibilityChannel.defaultImportMIDIFile(
            systemEventsAuthorized: { true }, path: file.path,
            runtime: FakeAXRuntimeBuilder().makeLogicRuntime(),
            executeScript: { scripts.add($0); return .error("stopped") }, trackCount: { 0 }, trackNames: { [] })
        let importing = try #require(scripts.last)
        // Import now dismisses its own panel via AX. The five blind Escape
        // sites are gone. Only slash, its retry, and Return should remain.
        #expect(!importing.contains("key code 53"))
        #expect(!importing.contains("first window whose subrole"))
        #expect(importing.contains("PathTextField"))
        #expect(importing.contains("open-panel"))
        #expect(importing.contains("OKButton"))
        let sources: [(String, Int)] = [
            (importing, 3), (PanelKey.confirm.script(to: "Save"), 1), (PanelKey.goToFolder.script(to: "Save"), 1),
            (AccessibilityChannel.gotoPositionViaDialogAppleScript(bar: 5), 5),
            (AccessibilityChannel.cycleRangeLocatorScript(startPos: "1.1.1.1", endPos: "2.1.1.1"), 4),
        ]
        for (source, count) in sources {
            let lines = ScriptedKeys.guarding(source).split(whereSeparator: \.isNewline)
                .map { $0.trimmingCharacters(in: .whitespaces) }
            let keys = lines.indices.filter { ScriptedKeys.holdsKeys(lines[$0]) }
            #expect(keys.count == count)
            #expect(keys.allSatisfy { lines[$0 - 1] == "my lpmBeforeKey()" })
            #expect(ScriptedKeys.uncheckedKey(in: source) == nil)
        }
        #expect(ScriptedKeys.guarding("return 1 -- keystroke") == "return 1 -- keystroke")
        #expect(ScriptedKeys.guarding("tell theProcess to key code 53").contains("my lpmBeforeKey()\ntell theProcess to key code 53"))
    }

    /// Every key in a script of this package, also in the script functions no test can call.
    @Test func noSourceFileHoldsAKeyThePatternMisses() throws {
        let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Sources/LogicProMCP")
        let files = try #require(FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil))
        var keys = 0
        for case let file as URL in files where file.pathExtension == "swift" && file.lastPathComponent != "InputGuard.swift" {
            var inScript = false
            for line in try String(contentsOf: file, encoding: .utf8).components(separatedBy: "\n") {
                if line.components(separatedBy: "\"\"\"").count % 2 == 0 { inScript.toggle(); continue }
                guard inScript else { continue }
                if ScriptedKeys.holdsKeys(line) { keys += 1 }
                #expect(ScriptedKeys.uncheckedKey(in: line) == nil, "\(file.lastPathComponent): \(line)")
            }
        }
        #expect(keys > 10)
    }

    @Test func aScriptThatTypesStartsOnlyWhenLogicHasTheKeyboard() throws {
        let screen = FakeScreen(covered: true)
        let refused = ScriptedKeys.refusalBeforeStart("key code 53", guarded: screen.asking, activate: { true }, sleepMicros: { _ in })
        #expect(refused == "a question is open")
        let free = ScriptedKeys.refusalBeforeStart("key code 53", guarded: FakeScreen().asking, activate: { false }, sleepMicros: { _ in })
        #expect(free == nil)
        let call = InputCutOff()
        let later = InputCutOff.$current.withValue(call) {
            _ = InputCutOff.admits("a click was refused")
            return ScriptedKeys.refusalBeforeStart(
                "key code 53", guarded: FakeScreen().asking, activate: { true }, sleepMicros: { _ in })
        }
        #expect(later == "a click was refused", "a script counts as input of the same call")
        let hidden = try #require(ScriptedKeys.refusalBeforeStart(
            "if ready then key code 53", guarded: FakeScreen().asking, activate: { true }, sleepMicros: { _ in }))
        #expect(hidden.contains("key code 53"))
    }
}

private extension FakeScreen {
    /// The same recorder without the check, as `postOnRow` gets it.
    var raw: AXMouseHelper.Runtime {
        AXMouseHelper.Runtime(
            postMouseEvent: { [self] type, _, count in record(type == .leftMouseDown ? "down\(count)" : "up\(count)") },
            postKeyEvent: { _ in false }, postUnicodeScalar: { _ in false }, sleepMicros: { _ in })
    }
    func record(_ event: String) -> Bool { went(event) }
}
