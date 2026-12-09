import Testing
@testable import LogicProMCP

/// Post-write modal scan for transport.set_tempo: an incomplete scan is rescanned (bounded),
/// a seen blocker is not.
@Suite("TempoModalRescan")
struct TempoModalRescanTests {
    typealias Obs = AccessibilityChannel.ModalObservation
    static let unreadable = Obs(kind: .none, complete: false, unreadableReason: "ax_windows_read_failed")
    static let clean = Obs(kind: .none, complete: true)

    @Test func incompleteThenCompleteRescanLicensesStateA() {
        var readings = [Self.unreadable, Self.clean]
        var sleeps = 0
        let result = AccessibilityChannel.observeTempoModalAfterWrite(sleep: { _ in sleeps += 1 }) {
            readings.removeFirst()
        }
        #expect(result.refusalLabel == nil)
        #expect(sleeps == 1)
    }

    @Test func everyScanIncompleteStillRefusesAsUnreadable() {
        var calls = 0
        let result = AccessibilityChannel.observeTempoModalAfterWrite(sleep: { _ in }) {
            calls += 1
            return Self.unreadable
        }
        #expect(result.refusalLabel == "unreadable_modal_scan")
        #expect(result.unreadableReason == "ax_windows_read_failed")
        #expect(calls == 4)
    }

    @Test func seenBlockerRefusesWithoutRescan() {
        var calls = 0
        let result = AccessibilityChannel.observeTempoModalAfterWrite(sleep: { _ in }) {
            calls += 1
            return Obs(kind: .informationalAlert, complete: true)
        }
        #expect(result.refusalLabel != nil)
        #expect(result.refusalLabel != "unreadable_modal_scan")
        #expect(calls == 1)
    }
}
