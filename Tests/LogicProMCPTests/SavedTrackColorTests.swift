import CoreGraphics
import Foundation
import Testing
import MCP
@testable import LogicProMCP

struct SavedTrackColorTests {
    // Only this test's sequential calls mutate the disposable document.
    private final class Document: @unchecked Sendable {
        let url: URL
        var dirty = false
        var unreadable = false
        var selected = [0]
        var pending: Int?
        var openingDirties = false
        var replaceOnOpen = false
        var covered = false
        var inert = false
        var peer = false
        var saves = 0
        var selections = 0
        var changeDuringRead = false

        init(_ dir: URL) throws {
            var data = try LogicProjectData(bytes: OfflineOrganizeTests.projectBytes(["Target", "Control"]))
            try data.setTrackColour("Audio 1", 81)
            try data.setTrackColour("Audio 2", 81)
            url = try Issue1906OfflineEditorTests.makeProject(in: dir, bytes: data.bytes)
        }

        var reader: SavedTrackColor.Reader {
            .init(document: { self.unreadable ? nil : (self.url.path, self.dirty) }, names: {
                if self.changeDuringRead { self.dirty = true }
                return [0: "Target", 1: "Control"]
            })
        }

        func write(_ binding: SavedTrackColor.Reading, _ old: Int, _ new: Int) async -> SavedTrackColor.Writer.Outcome {
            let writer = SavedTrackColor.Writer(reader: reader, select: {
                self.selections += 1
                return true
            }, selected: { self.selected }, press: { index, authorize, willClick in
                if self.openingDirties { self.dirty = true }
                if self.replaceOnOpen {
                    let file = try OfflineProjectEditor.projectDataURL(self.url)
                    try Data(contentsOf: file).write(to: file, options: .atomic)
                }
                try authorize()
                if self.covered { throw SavedTrackColor.Failure("swatch_not_owned") }
                willClick()
                self.pending = index
                self.dirty = !self.inert
            }, save: { path in
                guard path == self.url.path, let pending = self.pending else { return false }
                self.saves += 1
                do {
                    let file = try OfflineProjectEditor.projectDataURL(self.url)
                    var data = try LogicProjectData(bytes: Array(Data(contentsOf: file)))
                    try data.setTrackColour("Audio 1", pending)
                    if self.peer { try data.setTrackColour("Audio 2", pending) }
                    try Data(data.bytes).write(to: file)
                    self.dirty = false
                    return true
                } catch { return false }
            })
            return await writer.apply(path: url.path, index: 0, name: "Target", binding: binding, expected: old, color: new)
        }
    }

    @Test func sessionColorFollowsDocument() throws {
        let (dir, scratch) = try Issue1906OfflineEditorTests.tempDir()
        defer { scratch.remove() }
        let doc = try Document(dir)
        let boundary = StateCache.CaptureBoundary(versions: [:], occlusionRevision: 0, hasDocument: true, axOccluded: false)
        let project = ProjectInfo(name: "P", filePath: doc.url.path)
        let tracks = [TrackState(id: 0, name: "Target", type: .audio, isStackHeader: false),
                      TrackState(id: 1, name: "Control", type: .audio, isStackHeader: false)]
        let now = Date()
        let capture = SessionPopulationObservation.Capture(
            before: boundary, after: boundary, projectEpoch: 1, project: project, tracks: tracks,
            tracksFetchedAt: now, channelStrips: [], mixerFetchedAt: .distantPast, fileTrackCount: 2,
            projectFileNotBound: false, requestedProjectMatches: nil, referencesEnabled: false, targetSnapshot: nil,
            issued: nil, projectIssuance: nil, beganAt: now, endedAt: now,
            freshPopulation: .init(project: project, tracks: tracks, strips: nil, fileTrackCount: 2,
                                   beganAt: now, endedAt: now, stable: true))
        func report() -> SessionPopulationObservation.Report {
            SessionPopulationObservation.build(request: .init(domains: [.tracks, .color]),
                                               capture: capture, colorReader: doc.reader)
        }
        let clean = report()
        #expect(clean.tracks.rows.first?.color?.palette_index == 81)
        #expect(clean.color?.coverage == .complete)
        doc.dirty = true
        let dirty = report()
        #expect(dirty.tracks.rows.first?.color?.reason == "modified")
        #expect(dirty.tracks.rows.first?.color?.palette_index == nil)
        #expect(doc.saves == 0)
    }

    @Test func requiresSaveAndConfirmation() async throws {
        for missing in ["save", "confirmed", "color", "expected_before", "target_ref"] {
            var params: [String: Value] = ["save": .bool(true), "confirmed": .bool(true),
                "target_ref": .string("trk_missing"), "color": .int(73), "expected_before": .int(81)]
            params[missing] = nil
            let response = await TrackDispatcher.handle(command: "set_color_verified", params: params,
                                                         router: ChannelRouter(), cache: StateCache())
            let body = try #require(sharedJSONObject(sharedToolText(response)))
            #expect(body["error"] as? String == "invalid_params")
            let verified = try #require(body["verified"] as? Bool)
            #expect(!verified)
        }
    }

    @Test func cleanOnly() throws {
        let (dir, scratch) = try Issue1906OfflineEditorTests.tempDir()
        defer { scratch.remove() }
        let doc = try Document(dir)
        let read = try doc.reader.read(doc.url.path).reading(0)
        #expect(read.source == "saved_project")
        #expect(read.palette_index == 81)
        #expect(read.strip == "Audio 1")
        #expect(throws: SavedTrackColor.Failure.self) { try doc.reader.read(dir.path) }
        doc.unreadable = true
        #expect(throws: SavedTrackColor.Failure.self) { try doc.reader.read(doc.url.path) }
        doc.unreadable = false
        doc.changeDuringRead = true
        #expect(throws: SavedTrackColor.Failure.self) { try doc.reader.read(doc.url.path) }
        #expect(throws: SavedTrackColor.Failure.self) { try doc.reader.read(doc.url.path) }
        #expect(doc.saves == 0)
    }

    @Test func byteIdenticalReplacementDuringRead() throws {
        let (dir, scratch) = try Issue1906OfflineEditorTests.tempDir()
        defer { scratch.remove() }
        let doc = try Document(dir)
        let file = try OfflineProjectEditor.projectDataURL(doc.url)
        let original = try Data(contentsOf: file)
        let reader = SavedTrackColor.Reader(document: doc.reader.document, names: {
            do { try original.write(to: file, options: .atomic) } catch { return nil }
            return [0: "Target", 1: "Control"]
        })
        do {
            _ = try reader.read(doc.url.path)
            Issue.record("accepted a replacement ProjectData")
        } catch let error as SavedTrackColor.Failure {
            #expect(error.description == "project_moved")
        }
    }

    @Test func savedInverseAndRetry() async throws {
        let (dir, scratch) = try Issue1906OfflineEditorTests.tempDir()
        defer { scratch.remove() }
        let doc = try Document(dir)
        let target = try doc.reader.read(doc.url.path).reading(0)
        let written = await doc.write(target, 81, 73)
        #expect(written.verified && doc.saves == 1)
        let retry = await doc.write(target, 81, 73)
        #expect(retry.reason == "expected_before_mismatch" && !retry.attempted)
        let inverse = await doc.write(target, 73, 81)
        #expect(inverse.verified && doc.saves == 2)
        let foreign = await doc.write(target, 81, 75)
        #expect(foreign.verified)
        let refused = await doc.write(target, 73, 81)
        #expect(!refused.attempted && doc.selections == 3 && doc.saves == 3)
    }

    @Test(arguments: [false, true])
    func showColorsRequiresUnchangedCleanDocument(replace: Bool) async throws {
        let (dir, scratch) = try Issue1906OfflineEditorTests.tempDir()
        defer { scratch.remove() }
        let doc = try Document(dir)
        let target = try doc.reader.read(doc.url.path).reading(0)
        doc.openingDirties = !replace
        doc.replaceOnOpen = replace
        let result = await doc.write(target, 81, 73)
        #expect(!result.attempted && doc.saves == 0)
        #expect(result.reason == (replace ? "selection_or_file_changed" : "modified"))
    }

    @Test func coveredSwatchRefusesBeforeClickAndSave() async throws {
        let (dir, scratch) = try Issue1906OfflineEditorTests.tempDir()
        defer { scratch.remove() }
        let doc = try Document(dir)
        let target = try doc.reader.read(doc.url.path).reading(0)
        doc.covered = true
        let result = await doc.write(target, 81, 73)
        #expect(!result.attempted && doc.pending == nil && doc.saves == 0)
        #expect(result.reason == "swatch_not_owned")
    }

    @Test func savedIndicesRotateTheTopPaletteRow() {
        let positions = (1...96).compactMap { SavedTrackColor.palettePosition($0) }
        #expect(positions == Array(24...95) + Array(0...23))
        #expect(SavedTrackColor.palettePosition(48) == 71)
        #expect(SavedTrackColor.palettePosition(49) == 72)
        #expect(SavedTrackColor.palettePosition(81) == 8)
        #expect(SavedTrackColor.palettePosition(9) == 32)
        #expect(SavedTrackColor.palettePosition(0) == nil)
        #expect(SavedTrackColor.palettePosition(97) == nil)
    }

    @Test func refusesOutOfRangeSavedIndicesBeforeResolution() async throws {
        for field in ["color", "expected_before"] {
            for value in [0, 97] {
                var params: [String: Value] = ["save": .bool(true), "confirmed": .bool(true),
                    "target_ref": .string("trk_missing"), "color": .int(73), "expected_before": .int(81)]
                params[field] = .int(value)
                let response = await TrackDispatcher.handle(command: "set_color_verified", params: params,
                    router: ChannelRouter(), cache: StateCache())
                let body = try #require(sharedJSONObject(sharedToolText(response)))
                #expect(body["error"] as? String == "invalid_params")
            }
        }
    }

    @Test func measuredPaletteRequiresTheExactVisibleWindow() throws {
        let screen = CGRect(x: -1440, y: 0, width: 1440, height: 900)
        let frame = CGRect(x: -800, y: 500, width: 733, height: 130)
        let title = AXLocalePolicy.trackColorWindow.canonical
        func point(_ index: Int) -> CGPoint? {
            SavedTrackColor.swatchPoint(index, title: title, frame: frame, displays: [screen])
        }
        #expect(point(0) == CGPoint(x: -742.5, y: 548))
        #expect(point(71) == CGPoint(x: -98.5, y: 588))
        #expect(point(72) == CGPoint(x: -742.5, y: 608))
        #expect(point(95) == CGPoint(x: -98.5, y: 608))
        #expect(point(-1) == nil && point(96) == nil)
        let points = try (0..<96).map { try #require(point($0)) }
        #expect(!points.contains(CGPoint(x: -761, y: 548)))
        #expect(SavedTrackColor.swatchPoint(0, title: "Other", frame: frame, displays: [screen]) == nil)
        for bad in [frame.insetBy(dx: 1, dy: 0), frame.insetBy(dx: 0, dy: 1), frame.offsetBy(dx: 68, dy: 0)] {
            #expect(SavedTrackColor.swatchPoint(0, title: title, frame: bad, displays: [screen]) == nil)
        }
    }

    @Test func paletteIgnoresResetAndAXChildOrder() throws {
        var frames: [CGRect] = []
        for i in (0..<96).reversed() {
            let x: Int = 845 + (i % 24) * 28
            let y: Int = 747 + (i / 24) * 20
            frames.append(CGRect(x: CGFloat(x), y: CGFloat(y), width: 25, height: 16))
        }
        frames.insert(CGRect(x: 817, y: 743, width: 25, height: 24), at: 0)
        let grid = try #require(SavedTrackColor.paletteOrder(frames))
        #expect(grid.count == 96)
        #expect(grid[71] == 25 && grid[72] == 24)
        frames[2] = frames[1]
        #expect(SavedTrackColor.paletteOrder(frames) == nil)
        frames.removeLast()
        #expect(SavedTrackColor.paletteOrder(frames) == nil)
    }

    @Test func unprovenOrCollateral() async throws {
        let (dir, scratch) = try Issue1906OfflineEditorTests.tempDir()
        defer { scratch.remove() }
        let doc = try Document(dir)
        let before = try doc.reader.read(doc.url.path)
        let wrong = await doc.write(before.reading(1), 81, 73)
        #expect(!wrong.attempted && doc.selections == 0)
        doc.selected = [0, 1]
        let multiple = await doc.write(before.reading(0), 81, 73)
        #expect(!multiple.attempted)
        doc.selected = [0]
        doc.inert = true
        let inert = await doc.write(before.reading(0), 81, 73)
        #expect(inert.attempted && !inert.verified && doc.saves == 0)
        doc.inert = false
        doc.peer = true
        let peer = await doc.write(before.reading(0), 81, 73)
        #expect(peer.reason == "saved_inventory_mismatch" && !peer.verified && doc.saves == 1)
    }
}
