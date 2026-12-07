import CoreGraphics
import Foundation
import Testing
@testable import LogicProMCP

/// A fake TIS: one current source, the layouts it can select, and a log of every read and select.
final class FakeKeyCommandTIS: @unchecked Sendable {
    static let korean = "com.apple.inputmethod.Korean.2SetKorean"
    static let abc = "com.apple.keylayout.ABC"

    private let lock = NSLock()
    private var _current: String?
    private var _log: [String] = []
    var asciiCapable: Set<String> = [abc, "com.apple.keylayout.US"]
    var offeredLayout: String? = abc
    var selectable: Set<String> = [korean, abc]

    init(current: String?) { _current = current }

    var current: String? { lock.withLock { _current } }
    var log: [String] { lock.withLock { _log } }
    var selects: [String] { log.filter { $0.hasPrefix("select:") } }

    func inputSource() -> KeyCommandInputSource {
        KeyCommandInputSource(
            currentInputSource: { [self] in
                lock.withLock {
                    _log.append("read:\(_current ?? "nil")")
                    return _current.map {
                        CGEventChannel.InputSourceReading(id: $0, isASCIICapable: asciiCapable.contains($0))
                    }
                }
            },
            asciiCapableLayoutID: { [self] in offeredLayout },
            selectInputSource: { [self] id in
                lock.withLock {
                    _log.append("select:\(id)")
                    guard selectable.contains(id) else { return false }
                    _current = id
                    return true
                }
            },
            layoutLetter: { id, code in
                id.hasPrefix("com.apple.keylayout.") ? CGEventChannel.Shortcut.usLetters[code] : nil
            },
            layoutIsEnabled: { [self] id in selectable.contains(id) },
            sleepMicros: { _ in }
        )
    }
}

@Suite("Key commands under a non-ASCII input source (KeyCommandInputSource)")
struct KeyCommandInputSourceTests {
    typealias TIS = FakeKeyCommandTIS

    @Test("2-Set Korean: the key is posted under ABC and 2-Set Korean is current again afterwards")
    func switchesForThePostAndRestores() throws {
        let tis = TIS(current: TIS.korean)
        var sourceAtPost: String?
        let outcome = tis.inputSource().withKeyCommandLayout(keyCode: 46, flags: []) {
            sourceAtPost = tis.current
        }
        #expect(sourceAtPost == TIS.abc)
        #expect(tis.current == TIS.korean)
        #expect(tis.selects == ["select:\(TIS.abc)", "select:\(TIS.korean)"])
        guard case let .posted(_, .switched(originalID, layoutID, restore)) = outcome else {
            Issue.record("expected a switched post, got \(outcome)")
            return
        }
        #expect(originalID == TIS.korean)
        #expect(layoutID == TIS.abc)
        #expect(restore.restored)
    }

    @Test("a body that throws still selects the user's source back, then rethrows")
    func restoresOnError() {
        struct PostFailed: Error {}
        let tis = TIS(current: TIS.korean)
        #expect(throws: PostFailed.self) {
            _ = try tis.inputSource().withKeyCommandLayout(keyCode: 1, flags: []) { () throws -> Bool in
                #expect(tis.current == TIS.abc)
                throw PostFailed()
            }
        }
        #expect(tis.current == TIS.korean)
        #expect(tis.selects.last == "select:\(TIS.korean)")
    }

    @Test("a cancelled body still selects the user's source back")
    func restoresOnCancellation() {
        let tis = TIS(current: TIS.korean)
        #expect(throws: CancellationError.self) {
            _ = try tis.inputSource().withKeyCommandLayout(keyCode: 46, flags: []) { () throws -> Bool in
                throw CancellationError()
            }
        }
        #expect(tis.current == TIS.korean)
    }

    @Test("an ASCII-capable source is a no-op: nothing is selected")
    func asciiSourceIsNoOp() {
        let tis = TIS(current: TIS.abc)
        var posts = 0
        let outcome = tis.inputSource().withKeyCommandLayout(keyCode: 46, flags: []) { posts += 1 }
        #expect(posts == 1)
        #expect(tis.selects.isEmpty)
        guard case let .posted(_, .asciiSource(id)) = outcome else {
            Issue.record("expected an unswitched post, got \(outcome)")
            return
        }
        #expect(id == TIS.abc)
    }

    @Test("Control, Command and non-letter keys read and select nothing", arguments: [
        (CGKeyCode(14), CGEventFlags([.maskControl, .maskShift])),
        (CGKeyCode(6), CGEventFlags.maskCommand),
        (CGKeyCode(36), CGEventFlags()),
    ])
    func nonLettersAreUntouched(keyCode: CGKeyCode, flags: CGEventFlags) {
        let tis = TIS(current: TIS.korean)
        var posts = 0
        _ = tis.inputSource().withKeyCommandLayout(keyCode: keyCode, flags: flags) { posts += 1 }
        #expect(posts == 1)
        #expect(tis.log.isEmpty)
    }

    @Test("a Control chord is switched only when the caller includes Control chords")
    func controlChordsOptIn() {
        let tis = TIS(current: TIS.korean)
        var at: String?
        _ = tis.inputSource().withKeyCommandLayout(
            keyCode: 14, flags: [.maskControl, .maskShift], includeControlChords: true) { at = tis.current }
        #expect(at == TIS.abc)
        #expect(tis.current == TIS.korean)
        let cmd = TIS(current: TIS.korean)
        _ = cmd.inputSource().withKeyCommandLayout(
            keyCode: 6, flags: [.maskCommand, .maskControl], includeControlChords: true) {}
        #expect(cmd.log.isEmpty)
    }

    @Test("no layout to select: nothing is posted and the refusal carries the source")
    func refusesWhenNoLayout() {
        let tis = TIS(current: TIS.korean)
        tis.offeredLayout = nil
        var posts = 0
        let outcome = tis.inputSource().withKeyCommandLayout(keyCode: 46, flags: []) { posts += 1 }
        #expect(posts == 0)
        #expect(tis.current == TIS.korean)
        guard case let .refused(refusal) = outcome else {
            Issue.record("expected a refusal, got \(outcome)")
            return
        }
        #expect(refusal.source?.id == TIS.korean)
        #expect(refusal.failure == "no_ascii_capable_layout")
    }

    @Test("the exhausted toggle hint names the active input source and how the key went out")
    func exhaustedHintNamesTheSource() {
        let korean = CGEventChannel.InputSourceReading(id: TIS.korean, isASCIICapable: false)
        let unswitched = AccessibilityChannel.trackToggleFailHint(
            buttonName: "Mute", index: 1, desired: true, keysPosted: 3,
            posting: .asciiSource(id: TIS.korean), source: korean)
        #expect(unswitched.contains("Key command not observed after 3 key post(s); active input source \(TIS.korean)"))

        let restore = KeyCommandInputSource.Restore(after: korean, originalID: TIS.korean)
        let switched = AccessibilityChannel.trackToggleFailHint(
            buttonName: "Solo", index: 1, desired: true, keysPosted: 1,
            posting: .switched(originalID: TIS.korean, layoutID: TIS.abc, restore: restore), source: korean)
        #expect(switched.contains("active input source \(TIS.korean)"))
        #expect(switched.contains("under \(TIS.abc)"))
        #expect(switched.contains("\(TIS.korean) reads as current again"))
        #expect(!switched.contains("composes characters"))
    }
}
