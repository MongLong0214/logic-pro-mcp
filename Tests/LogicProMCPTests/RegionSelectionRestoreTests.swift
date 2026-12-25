import Foundation
import Testing
@testable import LogicProMCP

// `nav.create_marker` puts back the Arrange region selection Logic's Create Marker clears. These
// drive the decision with a model Arrange area whose AXSelected write TOGGLES, as Logic's does.

private final class ModelArrange {
    var regions: [(id: String, info: RegionInfo, selected: Bool)]
    var scopeComplete = true
    var readable = true
    /// When false a write is accepted and changes nothing, as an ignored AX write does.
    var writesTakeEffect = true
    var writes: [String] = []

    init(_ regions: [(String, RegionInfo, Bool)]) {
        self.regions = regions.map { (id: $0.0, info: $0.1, selected: $0.2) }
    }

    func read() -> AccessibilityChannel.RegionSelectionReading<String>? {
        guard readable else { return nil }
        return .init(
            scopeComplete: scopeComplete,
            regions: regions.map { (item: $0.id, info: $0.info, selected: $0.selected) })
    }

    func select(_ id: String) -> Bool {
        writes.append(id)
        if writesTakeEffect, let index = regions.firstIndex(where: { $0.id == id }) {
            regions[index].selected.toggle()
        }
        return true
    }

    func setAll(selected: Bool) {
        for index in regions.indices { regions[index].selected = selected }
    }
}

private func region(_ name: String, track: Int = 2, start: Int = 1, end: Int = 2) -> RegionInfo {
    RegionInfo(name: name, trackIndex: track, startBar: start, endBar: end, kind: "midi", rawHelp: nil)
}

private func restore(
    _ arrange: ModelArrange,
    before: AccessibilityChannel.RegionSelectionReading<String>?,
    afterPress: () -> Void
) -> AccessibilityChannel.RegionSelectionRestoreOutcome {
    afterPress()
    return AccessibilityChannel.restoreRegionSelection(
        before: before, read: arrange.read, select: arrange.select, settle: {})
}

@Test func regionSelectionClearedByTheCreateIsWrittenBackOnce() {
    let arrange = ModelArrange([("a", region("MIDI"), true), ("b", region("Other", track: 3), false)])
    let before = arrange.read()
    let outcome = restore(arrange, before: before) { arrange.setAll(selected: false) }
    #expect(outcome == .restored)
    #expect(arrange.writes == ["a"])
    #expect(arrange.regions.map(\.selected) == [true, false])
}

@Test func anUnchangedSelectionIsNeverWritten() {
    // A write toggles, so writing to a region that is still selected would deselect it.
    let arrange = ModelArrange([("a", region("MIDI"), true)])
    let outcome = restore(arrange, before: arrange.read()) {}
    #expect(outcome == .unchanged)
    #expect(arrange.writes.isEmpty)
    #expect(arrange.regions[0].selected)
}

@Test func anEmptySelectionStaysEmptyWithNoWrite() {
    let arrange = ModelArrange([("a", region("MIDI"), false)])
    let outcome = restore(arrange, before: arrange.read()) {}
    #expect(outcome == .unchanged)
    #expect(arrange.writes.isEmpty)
}

@Test func anUnreadBeforeStateWritesNothing() {
    let arrange = ModelArrange([("a", region("MIDI"), true)])
    let outcome = restore(arrange, before: nil) { arrange.setAll(selected: false) }
    #expect(outcome == .beforeUnread)
    #expect(arrange.writes.isEmpty)
}

@Test func aDifferentSelectionAfterThePressIsNotToggledBack() {
    let arrange = ModelArrange([("a", region("MIDI"), true), ("b", region("Other", track: 3), false)])
    let before = arrange.read()
    let outcome = restore(arrange, before: before) {
        arrange.regions[0].selected = false
        arrange.regions[1].selected = true
    }
    #expect(outcome == .notRestored)
    #expect(arrange.writes.isEmpty)
}

@Test func anAmbiguousIdentityIsRefusedBeforeAnyWrite() {
    // Two regions read identically; which one was selected cannot be told after a redraw.
    let arrange = ModelArrange([("a", region("MIDI"), true), ("a2", region("MIDI"), false)])
    let before = arrange.read()
    let outcome = restore(arrange, before: before) { arrange.setAll(selected: false) }
    #expect(outcome == .notRestored)
    #expect(arrange.writes.isEmpty)
}

@Test func aRegionThatIsGoneIsRefusedBeforeAnyWrite() {
    let arrange = ModelArrange([("a", region("MIDI"), true), ("b", region("Other", track: 3), true)])
    let before = arrange.read()
    let outcome = restore(arrange, before: before) {
        arrange.setAll(selected: false)
        arrange.regions.removeLast()
    }
    #expect(outcome == .notRestored)
    #expect(arrange.writes.isEmpty)
}

@Test func aWriteThatTakesNoEffectIsNotReportedAsRestored() {
    let arrange = ModelArrange([("a", region("MIDI"), true)])
    arrange.writesTakeEffect = false
    let before = arrange.read()
    let outcome = restore(arrange, before: before) { arrange.setAll(selected: false) }
    #expect(outcome == .notRestored)
    #expect(arrange.writes == ["a"])
}

@Test func anUnreadableArrangeAfterThePressIsNotRestored() {
    let arrange = ModelArrange([("a", region("MIDI"), true)])
    let before = arrange.read()
    let outcome = restore(arrange, before: before) {
        arrange.setAll(selected: false)
        arrange.readable = false
    }
    #expect(outcome == .notRestored)
    #expect(arrange.writes.isEmpty)
}

@Test func aPartialScopeIsNamedEvenWhenTheVisibleSelectionReadsBack() {
    let arrange = ModelArrange([("a", region("MIDI"), true)])
    arrange.scopeComplete = false
    let before = arrange.read()
    let outcome = restore(arrange, before: before) { arrange.setAll(selected: false) }
    #expect(outcome == .scopeIncomplete)
    #expect(arrange.writes == ["a"])
    #expect(arrange.regions[0].selected)
}

@Test func everySelectedRegionIsWrittenBack() {
    let arrange = ModelArrange([
        ("a", region("One", track: 0), true),
        ("b", region("Two", track: 1), true),
        ("c", region("Three", track: 2), false),
    ])
    let before = arrange.read()
    let outcome = restore(arrange, before: before) { arrange.setAll(selected: false) }
    #expect(outcome == .restored)
    #expect(Set(arrange.writes) == ["a", "b"])
    #expect(arrange.regions.map(\.selected) == [true, true, false])
}

private func repairLoan(_ model: ModelArrange, change: () -> Void) -> Bool {
    guard let before = model.read() else { return false }
    change()
    return AccessibilityChannel.repairBorrowedRegions(
        before: before, read: model.read, same: { $0 == $1 },
        selected: { id in model.regions.first { $0.id == id }?.selected },
        toggle: { id, _, _ in _ = model.select(id) }, settle: {})
}

@Test func loanRepairsOnlyDifferentBitsAcrossTracks() {
    let model = ModelArrange([("a", region("A"), true), ("b", region("B", track: 3), true),
                              ("c", region("C"), false)])
    let restored = repairLoan(model) {
        model.regions[1].selected = false
        model.regions[2].selected = true
    }
    #expect(restored)
    #expect(model.writes.sorted() == ["b", "c"])
    #expect(model.regions.map(\.selected) == [true, true, false])
}

@Test func loanWithNoSelectedRegionNeedsNoSecondRead() {
    let model = ModelArrange([("a", region("A"), false)])
    let restored = repairLoan(model) { model.readable = false }
    #expect(restored && model.writes.isEmpty)
}

@Test(arguments: ["A, muted", "A, 음소거", "A、ミュート中", "A, stummgeschaltet", "A, silenciado", "A, son désactivé", "A, muta",
                  "A，已静音", "A，已靜音"])
func loanKnowsTheRegionOfATrackThatWasMuted(muted: String) {
    for (before, after) in [("A", muted), (muted, "A")] {
        let model = ModelArrange([("a", region(before), true)])
        let restored = repairLoan(model) { model.regions[0] = (id: "a", info: region(after), selected: false) }
        #expect(restored)
        #expect(model.regions.map(\.selected) == [true])
    }
    #expect(AXLocalePolicy.regionNameWithoutMute(", muted") == ", muted")
}

/// Regions that share a name, or carry Logic's muted words in their own name: the selected one comes back
/// and no other is touched; where two cannot be told apart, nothing is written and the answer is no.
@Test func loanNeverPicksAnotherRegionOfTheSameName() {
    func mute(_ m: ModelArrange) {
        for i in m.regions.indices {
            m.regions[i].info.name += ", muted"
            m.regions[i].selected = false
        }
    }
    // Told apart by their bars.
    for wanted in 0..<3 {
        let m = ModelArrange([("a", region("Same", start: 1, end: 2), wanted == 0), ("b", region("Same", start: 3, end: 4), wanted == 1),
                              ("c", region("Same, muted", start: 5, end: 6), wanted == 2)])
        let restored = repairLoan(m) { mute(m) }
        #expect(restored)
        #expect(m.writes == [["a", "b", "c"][wanted]])
        #expect(m.regions.map(\.selected) == (0..<3).map { $0 == wanted })
    }
    // On top of each other: the name was the only difference, or there was none.
    for (first, second) in [("Same", "Same"), ("Same", "Same, muted")] {
        let m = ModelArrange([("a", region(first), true), ("b", region(second), false)])
        let restored = repairLoan(m) { mute(m) }
        #expect(!restored)
        #expect(m.writes.isEmpty)
    }
}

@Test func loanTakesBackARegionThatTheBorrowedTrackSelected() {
    let model = ModelArrange([("a", region("A"), false), ("b", region("B", track: 3), false)])
    let restored = repairLoan(model) { model.regions[1].selected = true }
    #expect(restored)
    #expect(model.writes == ["b"])
    #expect(model.regions.map(\.selected) == [false, false])
}

@Test(arguments: ["gone", "renamed", "replaced", "unreadable", "incomplete"])
func loanValidatesEveryIdentityBeforeAnyToggle(change: String) {
    let model = ModelArrange([("a", region("A"), true), ("b", region("B", track: 3), true)])
    let restored = repairLoan(model) {
        model.setAll(selected: false)
        switch change {
        case "gone": model.regions.removeLast()
        case "renamed": model.regions[1].info = region("C", track: 3)
        case "replaced": model.regions[1].id = "other"
        case "incomplete": model.scopeComplete = false
        default: model.readable = false
        }
    }
    #expect(!restored && model.writes.isEmpty)
}
