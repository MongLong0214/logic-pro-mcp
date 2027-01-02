import Foundation
import Testing
@testable import LogicProMCP

struct SavedTrackRailTests {
    @Test func nestedAndSummingVisibility() {
        typealias Row = SavedTrackRail.Row
        let folder = Row(name: "Folder", isStackHeader: true, collapsed: false)
        let sum = Row(name: "Sum", isStackHeader: true, collapsed: false, depth: 1)
        let child = Row(name: "Voice", depth: 2), end = Row(name: "End")
        let saved = [folder, sum, child, end]
        var folded = folder, inner = sum
        folded.collapsed = true
        inner.collapsed = true
        #expect(SavedTrackRail.visibleRows(saved: saved, live: saved) == [0, 1, 2, 3])
        #expect(SavedTrackRail.visibleRows(saved: saved, live: [folded, end]) == [0, 3])
        #expect(SavedTrackRail.visibleRows(saved: saved, live: [folder, inner, end]) == [0, 1, 3])
        #expect(SavedTrackRail.visibleRows(saved: saved, live: [folder, sum, end]) == nil)
        #expect(SavedTrackRail.visibleRows(saved: saved, live: [folded, Row(name: "Other")]) == nil)
        #expect(SavedTrackRail.visibleRows(saved: saved, live: [folded]) == nil)
        #expect(SavedTrackRail.visibleRows(saved: Array(saved.dropLast()), live: [folded]) == [0])
    }

    private static func project(names: [String]) -> Data {
        typealias Edit = Issue1906OfflineTracksEditTests
        typealias Create = Issue1906OfflineTrackCreateTests
        var bytes = Array(Edit.projectBytes().prefix(24))
        let ids = Array(1...names.count) + [551]
        for (index, id) in ids.enumerated() {
            let name = id == 551 ? "Output" : names[index]
            let label = id == 551 ? "Output 1-2" : "Audio \(id)"
            bytes += Edit.record("OCuA", owner: id, ver: 7, Edit.channel(label, own: id))
            bytes += Edit.record("ivnE", ver: 12, Edit.object(name, id: id, colour: 16, bound: id))
        }
        for run in [ids, ids + [552]] {
            bytes += Edit.record("karT", ver: 1, [])
            for (key, id) in run.enumerated() {
                bytes += Edit.record("karT", key: key, ver: 1, Create.row(object: id, depth: 0, type: 7, uuid: key + 1))
            }
        }
        let size = bytes.count - 24
        LogicProjectData.put32(&bytes, 0x10, size)
        return Data(bytes)
    }

    static func writeBundle(at bundle: URL, names: [String] = ["Track 1", "Track 2"]) throws {
        let directory = bundle.appendingPathComponent("Alternatives/000")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try project(names: names).write(to: directory.appendingPathComponent("ProjectData"))
        try PropertyListSerialization.data(fromPropertyList: ["NumberOfTracks": names.count], format: .binary, options: 0)
            .write(to: directory.appendingPathComponent("MetaData.plist"))
    }

    @Test func auditDoesNotCountEightFeedbackSlotsAsTracks() async {
        let cache = StateCache()
        await cache.updateTrack(at: 7) { $0.isMuted = true }
        await cache.selectOnly(trackAt: 2)
        let cold = await ProjectSessionAudit.buildAudit(cache: cache, fileReader: .unavailable)
        #expect(cold.evidence.tracks.total == 0)
        #expect(cold.evidence.tracks.selectedIndices.isEmpty)
        #expect(cold.project.trackCount == nil)
        await cache.updateTracks([TrackState(id: 0, name: "Bass", type: .audio)])
        await cache.updateTrack(at: 7) { $0.isMuted = true }
        let warm = await ProjectSessionAudit.buildAudit(cache: cache, fileReader: .unavailable)
        #expect(warm.evidence.tracks.total == 1)
        #expect(warm.evidence.tracks.mutedIndices.isEmpty)
    }

    @Test func savedOrderNeedsOneFlatRunAndAnOutputTerminator() throws {
        var data = try LogicProjectData(bytes: Issue1906OfflineTrackCreateTests.projectBytes())
        let run = try data.arrangeRun()
        #expect(SavedTrackRail.names(in: data) == nil)
        for i in run {
            data.bytes[data.records[i].payload + LogicProjectData.Rows.depthAt] = 0
        }
        // Remove the grouping flag as well as the nesting.
        let folder = try #require(data.trackObjects().first { $0.objectID == 52 })
        data.bytes[folder.record.payload + LogicProjectData.Rows.objectKindAt] = 9
        #expect(SavedTrackRail.names(in: data) == ["Audio 1", "Drums", "Inst 1", "Audio 2"])
        let last = try #require(run.last)
        let offset = data.records[last].payload + LogicProjectData.Rows.objectAt
        LogicProjectData.put32(&data.bytes, offset, 40)
        #expect(SavedTrackRail.names(in: data) == nil)
    }

    @Test func cleanOrderedAgreementOnly() {
        let saved = ["오디오 1", "Studio Grand"]
        #expect(SavedTrackRail.agrees(saved, live: saved, edited: false))
        #expect(!SavedTrackRail.agrees(saved, live: saved, edited: true))
        #expect(!SavedTrackRail.agrees(saved, live: saved, edited: nil))
        #expect(!SavedTrackRail.agrees(saved, live: Array(saved.reversed()), edited: false))
        #expect(!SavedTrackRail.agrees(saved, live: ["오디오 1"], edited: false))
        #expect(!SavedTrackRail.agrees(["é"], live: ["e\u{301}"], edited: false))
        let repeated = (0..<100).map { "Track \($0 % 7)" }
        #expect(SavedTrackRail.agrees(repeated, live: repeated, edited: false))
        #expect(!SavedTrackRail.agrees(repeated, live: Array(repeated.dropLast()), edited: false))
        #expect(!SavedTrackRail.agrees(["A", "A", "B"], live: ["A", "B", "A"], edited: false))
    }
}
