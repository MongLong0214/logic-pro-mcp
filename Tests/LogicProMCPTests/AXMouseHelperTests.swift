import CoreGraphics
import Foundation
import Testing
@testable import LogicProMCP

private final class AXMouseHelperRecorder: @unchecked Sendable {
    var mouseEvents: [(type: CGEventType, point: CGPoint, clickCount: Int64)] = []
    var keyEvents: [CGKeyCode] = []
    var unicodeEvents: [UniChar] = []
    var sleeps: [useconds_t] = []

    func runtime() -> AXMouseHelper.Runtime {
        AXMouseHelper.Runtime(
            postMouseEvent: { type, point, clickCount in
                self.mouseEvents.append((type, point, clickCount))
                return true
            },
            postKeyEvent: { keyCode in
                self.keyEvents.append(keyCode)
                return true
            },
            postUnicodeScalar: { scalar in
                self.unicodeEvents.append(scalar)
                return true
            },
            sleepMicros: { micros in
                self.sleeps.append(micros)
            }
        )
    }
}

@Test func axMouseHelperDoubleClickUsesTwoClickCountsWithoutPostingRealEvents() {
    let recorder = AXMouseHelperRecorder()
    let point = CGPoint(x: 12, y: 34)

    AXMouseHelper.doubleClick(at: point, runtime: recorder.runtime())

    #expect(recorder.mouseEvents.count == 4)
    #expect(recorder.mouseEvents.map(\.type) == [
        .leftMouseDown, .leftMouseUp, .leftMouseDown, .leftMouseUp,
    ])
    #expect(recorder.mouseEvents.map(\.clickCount) == [1, 1, 2, 2])
    #expect(recorder.mouseEvents.allSatisfy { $0.point == point })
    #expect(recorder.sleeps == [40_000])
}

@Test func axMouseHelperClickUsesSingleDownUpPairWithoutPostingRealEvents() {
    let recorder = AXMouseHelperRecorder()
    let point = CGPoint(x: 56, y: 78)

    let posted = AXMouseHelper.click(at: point, runtime: recorder.runtime())

    #expect(posted)
    #expect(recorder.mouseEvents.count == 2)
    #expect(recorder.mouseEvents.map(\.type) == [.leftMouseDown, .leftMouseUp])
    #expect(recorder.mouseEvents.map(\.clickCount) == [1, 1])
    #expect(recorder.mouseEvents.allSatisfy { $0.point == point })
    #expect(recorder.sleeps == [20_000])
}

@Test func axMouseHelperPreparedClickDoesNotPostDuringPreparationOrSleepBetweenHalves() throws {
    let recorder = AXMouseHelperRecorder()
    let point = CGPoint(x: 56, y: 78)
    let prepared = try #require(recorder.runtime().prepareMouseClick(point, 1))
    #expect(recorder.mouseEvents.isEmpty)
    #expect(prepared.postDown())
    #expect(prepared.postUp())
    #expect(recorder.mouseEvents.map(\.type) == [.leftMouseDown, .leftMouseUp])
    #expect(recorder.mouseEvents.allSatisfy { $0.point == point && $0.clickCount == 1 })
    #expect(recorder.sleeps.isEmpty)
}

@Test func axMouseHelperPreparedClickRetainsSeparateDownAndUpFailures() throws {
    let recorder = AXMouseHelperRecorder()
    let runtime = AXMouseHelper.Runtime(postMouseEvent: { type, point, clicks in
        recorder.mouseEvents.append((type, point, clicks))
        return type == .leftMouseDown
    }, postKeyEvent: { _ in false }, postUnicodeScalar: { _ in false }, sleepMicros: { _ in })
    let prepared = try #require(runtime.prepareMouseClick(CGPoint(x: 3, y: 4), 1))
    #expect(prepared.postDown())
    #expect(!prepared.postUp())
    #expect(recorder.mouseEvents.map(\.type) == [.leftMouseDown, .leftMouseUp])
}

@Test func axMouseHelperNumericTypingSkipsUnsupportedCharactersAndPostsReturnEscape() {
    let recorder = AXMouseHelperRecorder()
    let runtime = recorder.runtime()

    AXMouseHelper.typeNumericString("12x.,-", runtime: runtime)
    AXMouseHelper.pressReturn(runtime: runtime)
    AXMouseHelper.pressEscape(runtime: runtime)

    // Digits and separators go out as Unicode scalars, never as layout-dependent key codes.
    #expect(recorder.unicodeEvents == Array("12.,-".utf16))
    #expect(recorder.keyEvents == [0x24, 0x35])
    #expect(recorder.sleeps == [15_000, 15_000, 15_000, 15_000, 15_000])
}

@Test func axMouseHelperTextTypingInjectsUnicodeScalars() {
    let recorder = AXMouseHelperRecorder()

    AXMouseHelper.typeText("A한", runtime: recorder.runtime())

    #expect(recorder.unicodeEvents == [65, 54620])
    #expect(recorder.sleeps == [12_000, 12_000])
}

@Test func axMouseHelperTextTypingPreservesSupplementaryUnicodeScalars() {
    let recorder = AXMouseHelperRecorder()

    AXMouseHelper.typeText("🎹", runtime: recorder.runtime())

    #expect(recorder.unicodeEvents == [0xD83C, 0xDFB9])
    #expect(recorder.sleeps == [12_000, 12_000])
}

/// #413 no-late-key-post: typeText checks cancellation before EACH code unit, so a
/// deadline firing mid-string stops posting further units and reports incomplete.
@Test func axMouseHelperTypeTextStopsPostingOnMidStringCancellation() {
    let recorder = AXMouseHelperRecorder()
    // isCancelled flips true once two units have been posted, so the third is never
    // posted.
    let completed = AXMouseHelper.typeText(
        "ABCD", runtime: recorder.runtime(),
        isCancelled: { recorder.unicodeEvents.count >= 2 }
    )

    #expect(!completed)
    #expect(recorder.unicodeEvents == [65, 66])
}

@Test func axMouseHelperKeyboardEventsCarryExplicitFlagsAndClearChordState() throws {
    let source = try #require(CGEventSource(stateID: .combinedSessionState))
    let chordFlags: CGEventFlags = [.maskControl, .maskShift]
    let chord = try #require(AXMouseHelper.Runtime.keyboardEvents(
        source: source,
        keyCode: 0x0E,
        flags: chordFlags,
        clearModifiersAfter: true
    ))
    let bare = try #require(AXMouseHelper.Runtime.keyboardEvents(
        source: source,
        keyCode: 0x2E,
        flags: CGEventFlags(rawValue: 0)
    ))

    #expect(chord.down.flags == chordFlags)
    #expect(chord.up.flags == chordFlags)
    #expect(chord.modifierClear?.flags == CGEventFlags(rawValue: 0))
    #expect(bare.down.flags == CGEventFlags(rawValue: 0))
    #expect(bare.up.flags == CGEventFlags(rawValue: 0))
    #expect(bare.modifierClear == nil)
}

@Test func axMouseHelperPostChordKeepsMarkerArmedAcrossEveryPost() throws {
    let source = try #require(CGEventSource(stateID: .combinedSessionState))
    let events = try #require(AXMouseHelper.Runtime.keyboardEvents(
        source: source,
        keyCode: 0x0E,
        flags: [.maskControl, .maskShift],
        clearModifiersAfter: true
    ))
    var order: [String] = []

    let posted = AXMouseHelper.Runtime.postChord(
        keyCode: 0x0E,
        flags: [.maskControl, .maskShift],
        arm: { _, _ in order.append("arm") },
        disarm: { order.append("disarm") },
        post: { _ in order.append("post") },
        makeEvents: { _, _ in events }
    )

    #expect(posted)
    #expect(order == ["arm", "post", "post", "post", "disarm"])
}

@Test func axMouseHelperPostChordDoesNotArmWhenItCannotBuildEvents() {
    var armCount = 0
    var disarmCount = 0
    var postCount = 0

    let posted = AXMouseHelper.Runtime.postChord(
        keyCode: 0x0E,
        flags: .maskControl,
        arm: { _, _ in armCount += 1 },
        disarm: { disarmCount += 1 },
        post: { _ in postCount += 1 },
        makeEvents: { _, _ in nil }
    )

    #expect(!posted)
    #expect(armCount == 0)
    #expect(disarmCount == 0)
    #expect(postCount == 0)
}

@Test func axMouseHelperUnmatchedMarkerEndLeavesTheMarkerAlone() {
    let markerNesting = AXMouseHelper.ChordMarkerNesting()
    var disarmCount = 0

    markerNesting.end { disarmCount += 1 }

    #expect(disarmCount == 0)
}

@Test func axMouseHelperMarkerCallbacksDoNotReenterTheChordPath() throws {
    // `arm` and `disarm` run under a non-recursive NSLock, so calling postChord from either would
    // hang the test. Exercise the production-safe shape instead: `arm` returns before a post
    // callback re-enters the chord path, and `disarm` does not re-enter it.
    let source = try #require(CGEventSource(stateID: .combinedSessionState))
    let events = try #require(AXMouseHelper.Runtime.keyboardEvents(
        source: source,
        keyCode: 0x0E,
        flags: .maskControl,
        clearModifiersAfter: true
    ))
    let markerNesting = AXMouseHelper.ChordMarkerNesting()
    var activeMarkerCallback: String?
    var reentryWasOutsideMarkerCallback = false
    var nested = false
    var nestedChordPosted = false

    let posted = AXMouseHelper.Runtime.postChord(
        keyCode: 0x0E,
        flags: .maskControl,
        arm: { _, _ in
            activeMarkerCallback = "arm"
            defer { activeMarkerCallback = nil }
        },
        disarm: {
            activeMarkerCallback = "disarm"
            defer { activeMarkerCallback = nil }
        },
        post: { _ in
            guard !nested else { return }
            nested = true
            reentryWasOutsideMarkerCallback = activeMarkerCallback == nil
            nestedChordPosted = AXMouseHelper.Runtime.postChord(
                keyCode: 0x0F,
                flags: .maskShift,
                arm: { _, _ in },
                disarm: {},
                post: { _ in },
                makeEvents: { _, _ in events },
                markerNesting: markerNesting
            )
        },
        makeEvents: { _, _ in events },
        markerNesting: markerNesting
    )

    #expect(posted)
    #expect(nestedChordPosted)
    #expect(reentryWasOutsideMarkerCallback)
    #expect(activeMarkerCallback == nil)
}

@Test func axMouseHelperOverlappingChordsArmOnceAndDisarmAfterTheLastFinishes() throws {
    let source = try #require(CGEventSource(stateID: .combinedSessionState))
    let events = try #require(AXMouseHelper.Runtime.keyboardEvents(
        source: source,
        keyCode: 0x0E,
        flags: .maskControl,
        clearModifiersAfter: true
    ))
    let markerNesting = AXMouseHelper.ChordMarkerNesting()
    var armCount = 0
    var disarmCount = 0
    var markerExists = false
    var markerSurvivedInnerChord = false
    var nested = false
    var nestedChordPosted = false

    let posted = AXMouseHelper.Runtime.postChord(
        keyCode: 0x0E,
        flags: .maskControl,
        arm: { _, _ in
            armCount += 1
            markerExists = true
        },
        disarm: {
            disarmCount += 1
            markerExists = false
        },
        post: { _ in
            guard !nested else { return }
            nested = true
            nestedChordPosted = AXMouseHelper.Runtime.postChord(
                keyCode: 0x0F,
                flags: .maskShift,
                arm: { _, _ in
                    armCount += 1
                    markerExists = true
                },
                disarm: {
                    disarmCount += 1
                    markerExists = false
                },
                post: { _ in },
                makeEvents: { _, _ in events },
                markerNesting: markerNesting
            )
            markerSurvivedInnerChord = markerExists
        },
        makeEvents: { _, _ in events },
        markerNesting: markerNesting
    )

    #expect(posted)
    #expect(nestedChordPosted)
    #expect(armCount == 1)
    #expect(disarmCount == 1)
    #expect(markerSurvivedInnerChord)
    #expect(!markerExists)
}

@Test func axMouseHelperNestedChordKeepsTheOuterMarkerKeyCode() throws {
    let source = try #require(CGEventSource(stateID: .combinedSessionState))
    let events = try #require(AXMouseHelper.Runtime.keyboardEvents(
        source: source,
        keyCode: 0x0E,
        flags: .maskControl,
        clearModifiersAfter: true
    ))
    let outerKeyCode: CGKeyCode = 0x0E
    let markerNesting = AXMouseHelper.ChordMarkerNesting()
    var recordedKeyCode: CGKeyCode?
    var keyCodeAfterNestedChord: CGKeyCode?
    var nested = false
    var nestedChordPosted = false

    _ = AXMouseHelper.Runtime.postChord(
        keyCode: outerKeyCode,
        flags: .maskControl,
        arm: { keyCode, _ in recordedKeyCode = keyCode },
        disarm: { recordedKeyCode = nil },
        post: { _ in
            guard !nested else { return }
            nested = true
            nestedChordPosted = AXMouseHelper.Runtime.postChord(
                keyCode: 0x0F,
                flags: .maskShift,
                arm: { keyCode, _ in recordedKeyCode = keyCode },
                disarm: { recordedKeyCode = nil },
                post: { _ in },
                makeEvents: { _, _ in events },
                markerNesting: markerNesting
            )
            keyCodeAfterNestedChord = recordedKeyCode
        },
        makeEvents: { _, _ in events },
        markerNesting: markerNesting
    )

    #expect(nestedChordPosted)
    let retainedKeyCode = try #require(keyCodeAfterNestedChord)
    #expect(retainedKeyCode == outerKeyCode)
}
