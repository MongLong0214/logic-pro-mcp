@preconcurrency import ApplicationServices
import CoreGraphics
import Foundation
import Testing
import MCP
@testable import LogicProMCP

struct SavedTrackColorTests {
    @Test func mixerReturnDoesNotTurnRefusalIntoSuccess() throws {
        let prior = toolStateCResult(.staleSnapshot, hint: "changed", extras: ["write_attempted": false])
        let result = TrackDispatcher.mixerReturnFailed(prior)
        guard case .text(let raw, _, _) = result.content.first else { Issue.record("Missing refusal"); return }
        let body = try #require(decodedJSONObject(raw))
        #expect(body["state"] as? String == "C")
        #expect(body["mixer_restoration"] as? String == "not_restored")
        let attempted = try #require(body["write_attempted"] as? Bool)
        #expect(!attempted)
    }

    @Test func failedMixerReturnCannotReportVerifiedColor() async throws {
        let result = await ControlSelection.withSelectionLoan(onFailure: TrackDispatcher.mixerReturnFailed) {
            await ControlSelection.selectionLoan?.retain { false }
            return toolTextResult(HonestContract.encodeStateA(extras: ["saved": true, "write_attempted": true]))
        }
        guard case .text(let raw, _, _) = result.content.first else { Issue.record("No receipt"); return }
        let body = try #require(decodedJSONObject(raw))
        #expect(body["state"] as? String == "B")
        let verified = try #require(body["verified"] as? Bool)
        #expect(!verified)
        let success = try #require(body["success"] as? Bool)
        #expect(!success)
        #expect(body["mixer_restoration"] as? String == "not_restored")
    }

    // Only this test's sequential calls mutate the disposable document.
    final class Document: @unchecked Sendable {
        let url: URL
        var dirty = false
        var unreadable = false
        var selected = [0]
        var pending: Int?
        var afterClick: String?
        var openingDirties = false
        var replaceOnOpen = false
        var covered = false
        var inert = false
        var peer = false
        var saves = 0
        var selections = 0
        var changeDuringRead = false
        var regionsSelected = 0
        var regionStays = false

        init(_ dir: URL) throws {
            var data = try LogicProjectData(bytes: OfflineOrganizeTests.projectBytes(["Target", "Control"]))
            try data.setTrackColour("Audio 1", 81)
            try data.setTrackColour("Audio 2", 81)
            url = try Issue1906OfflineEditorTests.makeProject(in: dir, bytes: data.bytes)
        }

        var reader: SavedTrackColor.Reader {
            .init(document: { self.unreadable ? nil : (self.url.path, self.dirty) }, headers: {
                if self.changeDuringRead { self.dirty = true }
                return [.init(name: "Target"), .init(name: "Control")]
            })
        }

        func write(_ binding: SavedTrackColor.Reading, _ old: Int, _ new: Int, digest: String? = nil) async -> SavedTrackColor.Writer.Outcome {
            let writer = SavedTrackColor.Writer(reader: reader, select: { _ in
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
                self.pending = self.regionsSelected > 0 ? nil : index
                self.dirty = !self.inert
                switch self.afterClick {
                case "recolour": self.pending = 75
                case "quit": self.unreadable = true
                case "cancel": withUnsafeCurrentTask { $0?.cancel() }
                default: break
                }
            }, save: { path in
                guard path == self.url.path, let pending = self.pending else { return false }
                self.saves += 1
                if self.afterClick == "save_failure" { return false }
                do {
                    let file = try OfflineProjectEditor.projectDataURL(self.url)
                    var data = try LogicProjectData(bytes: Array(Data(contentsOf: file)))
                    try data.setTrackColour("Audio 1", pending)
                    if self.peer { try data.setTrackColour("Audio 2", pending) }
                    try Data(data.bytes).write(to: file)
                    self.dirty = false
                    return true
                } catch { return false }
            }, clearRegions: {
                if self.regionsSelected == 0 { return false }
                if self.regionStays { return nil }
                self.regionsSelected = 0
                return true
            })
            return await writer.apply(path: url.path, index: 0, name: "Target", binding: binding, expected: old, color: new, expectedDigest: digest)
        }
    }

    /// 13.0.1, 12-29: with a region of another track selected, the palette coloured that region and left the track as it was.
    @Test func aSelectedRegionIsTakenOutOfTheSelectionFirst() async throws {
        let (dir, scratch) = try Issue1906OfflineEditorTests.tempDir()
        defer { scratch.remove() }
        let doc = try Document(dir), binding = try doc.reader.read(doc.url.path).reading(0)
        doc.regionsSelected = 2
        doc.regionStays = true
        let refused = await doc.write(binding, 81, 73)
        #expect(!refused.attempted)
        #expect(refused.reason == "region_selection_not_cleared")
        #expect(doc.saves == 0)
        doc.regionStays = false
        let written = await doc.write(binding, 81, 73)
        #expect(written.verified, "\(written.reason)")
        #expect(written.observed == 73)
        #expect(doc.regionsSelected == 0)
        #expect(doc.selections == 3, "the track is selected again after the regions left the selection")
    }

    @Test func linkedRowsWithDistinctNamesCannotAuthorizeAColorWrite() async throws {
        let (dir, scratch) = try Issue1906OfflineEditorTests.tempDir()
        defer { scratch.remove() }
        let doc = try Document(dir)
        let saved = try doc.reader.read(doc.url.path)
        var rows = saved.rows
        rows[1].uuid = rows[0].uuid
        let linked = SavedTrackColor.Snapshot(data: saved.data, bundleID: saved.bundleID,
            stamp: saved.stamp, sha: saved.sha, rows: rows, visible: saved.visible, rail: saved.rail)
        #expect(saved.reading(0).known)
        #expect(linked.reading(0).reason == "ambiguous_track_object")
        var bytes = saved.data.bytes
        let second = try saved.data.trackObject(forChannel: "Audio 2")
        let end = second.record.end
        let first = try saved.data.trackObject(forChannel: "Audio 1")
        bytes.replaceSubrange((end - 16)..<end, with: first.uuid)
        let file = try OfflineProjectEditor.projectDataURL(doc.url)
        try Data(bytes).write(to: file)
        let actual = try doc.reader.read(doc.url.path)
        #expect(actual.rows.map(\.name) == ["Target", "Control"])
        #expect(actual.rows[0].uuid == actual.rows[1].uuid)
        let refused = await doc.write(saved.reading(0), 81, 73)
        #expect(!refused.attempted)
        #expect(doc.selections == 0)
        #expect(doc.saves == 0)
    }

    @Test func twinsHaveDistinctSavedBindings() throws {
        let (dir, scratch) = try Issue1906OfflineEditorTests.tempDir()
        defer { scratch.remove() }
        let url = try Issue1906OfflineEditorTests.makeProject(in: dir, bytes: OfflineOrganizeTests.projectBytes(["X", "X"]))
        let reader = SavedTrackColor.Reader(document: { (url.path, false) }, headers: { [.init(name: "X"), .init(name: "X")] })
        let rows = try reader.read(url.path)
        #expect(rows.reading(0).known && rows.reading(1).known)
        #expect(rows.reading(0).row_uuid != rows.reading(1).row_uuid)
    }

    @Test func foldedHeaderKeepsFollowingColor() throws {
        let (dir, scratch) = try Issue1906OfflineEditorTests.tempDir()
        defer { scratch.remove() }
        var data = try LogicProjectData(bytes: OfflineOrganizeTests.projectBytes(["A", "B", "C", "D"]))
        try data.createTrackStack(name: "Pair", members: ["Audio 2", "Audio 3"])
        try data.setTrackColour("Audio 4", 45)
        let url = try Issue1906OfflineEditorTests.makeProject(in: dir, bytes: data.bytes)
        let reader = SavedTrackColor.Reader(document: { (url.path, false) }, headers: {
            [.init(name: "A"), .init(name: "Pair", isStackHeader: true, collapsed: true), .init(name: "D")]
        })
        let saved = try reader.read(url.path)
        #expect(saved.visible == [0, 1, 4])
        #expect(saved.reading(2).palette_index == 45)
        #expect(saved.reading(1).known)
        #expect(saved.hidden(saved.savedReading(2)))
        #expect(!saved.hidden(saved.reading(2)))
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
        let reader = SavedTrackColor.Reader(document: doc.reader.document, headers: {
            do { try original.write(to: file, options: .atomic) } catch { return nil }
            return [.init(name: "Target"), .init(name: "Control")]
        })
        do {
            _ = try reader.read(doc.url.path)
            Issue.record("accepted a replacement ProjectData")
        } catch let error as SavedTrackColor.Failure {
            #expect(error.description == "project_moved")
        }
    }

    @Test func changedGenerationRefusesBeforeSelecting() async throws {
        let (dir, scratch) = try Issue1906OfflineEditorTests.tempDir()
        defer { scratch.remove() }
        let doc = try Document(dir)
        let original = try doc.reader.read(doc.url.path)
        let written = await doc.write(original.reading(0), 81, 73, digest: original.sha)
        let digest = try #require(written.digest)
        #expect(digest != original.sha)
        let refused = await doc.write(original.reading(0), 73, 81, digest: original.sha)
        #expect(refused.reason == "project_moved")
        #expect(doc.selections == 1 && doc.saves == 1)
        let restored = await doc.write(original.reading(0), 73, 81, digest: digest)
        #expect(restored.verified)
    }

    @Test func alreadyRightDoesNotSelectOrSave() async throws {
        let (dir, scratch) = try Issue1906OfflineEditorTests.tempDir()
        defer { scratch.remove() }
        let doc = try Document(dir)
        let binding = try doc.reader.read(doc.url.path).reading(0)
        let result = await doc.write(binding, 81, 81)
        #expect(result.verified && !result.attempted && result.observed == 81)
        #expect(doc.selections == 0 && doc.saves == 0)
    }

    @Test(arguments: ["invalid", "missed", "cancel", "same", "two"])
    func batchColor(fault: String) async throws {
        let (dir, scratch) = try Issue1906OfflineEditorTests.tempDir()
        defer { scratch.remove() }
        let doc = try Document(dir)
        let before = try doc.reader.read(doc.url.path)
        let entries = [
            SavedTrackColor.Writer.Entry(index: 0, name: "Target", binding: before.reading(0), expected: 81, color: 11),
            .init(index: 1, name: "Control", binding: before.reading(1), expected: fault == "invalid" ? 75 : 81,
                  color: fault == "same" ? 11 : 45)
        ]
        let result = await Task {
            let writer = SavedTrackColor.Writer(reader: doc.reader, select: { wanted in
                doc.selected = wanted
                doc.selections += 1
                return true
            }, selected: { doc.selected }, press: { color, authorize, click in
                try authorize()
                click()
                doc.pending = color
                doc.dirty = true
                if fault == "cancel" { withUnsafeCurrentTask { $0?.cancel() } }
            }, save: { _ in
                doc.saves += 1
                do {
                    var data = before.data
                    try data.setTrackColour("Audio 1", 11)
                    if fault != "missed" { try data.setTrackColour("Audio 2", doc.pending ?? 0) }
                    try Data(data.bytes).write(to: OfflineProjectEditor.projectDataURL(doc.url))
                    doc.dirty = false
                    return true
                } catch { return false }
            })
            return await writer.apply(path: doc.url.path, entries: entries)
        }.value
        let inverse = TrackDispatcher.colorInverse(refs: ["a", "b"], entries: entries, observations: result.observations)
        switch fault {
        case "invalid":
            #expect(result.invalid == [1] && !result.attempted && doc.selections == 0 && doc.saves == 0)
        case "cancel":
            #expect(inverse == nil)
            #expect(result.attempted && !result.verified && doc.selections == 1 && doc.saves == 0)
        case "missed":
            let undo = try #require(inverse)
            #expect(undo.count == 1)
            #expect(undo.first?["target_ref"] as? String == "a")
            let expected = try #require(undo.first?["expected_before"] as? Int)
            let color = try #require(undo.first?["color"] as? Int)
            doc.selected = [0]
            let restored = await doc.write(entries[0].binding, expected, color)
            #expect(restored.verified)
            #expect(try doc.reader.read(doc.url.path).reading(0).palette_index == 81)
            #expect(result.attempted && !result.verified && result.observations == [0: 11, 1: 81])
        default:
            #expect(result.verified && result.saves == 1 && doc.saves == 1)
            #expect(doc.selections == (fault == "same" ? 1 : 2))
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

    @Test(arguments: ["recolour", "quit", "cancel", "save_failure"])
    func interruptedAfterClick(fault: String) async throws {
        let (dir, scratch) = try Issue1906OfflineEditorTests.tempDir()
        defer { scratch.remove() }
        let doc = try Document(dir)
        let target = try doc.reader.read(doc.url.path).reading(0)
        doc.afterClick = fault
        let outcome = await Task { await doc.write(target, 81, 73) }.value
        #expect(outcome.attempted && !outcome.verified)
        switch fault {
        case "recolour":
            #expect(doc.saves == 1 && outcome.observed == 75)
            #expect(outcome.reason.hasPrefix("saved_inventory_mismatch: "))
            let refused = await doc.write(target, 73, 81)
            #expect(!refused.attempted && doc.saves == 1)
            #expect(try doc.reader.read(doc.url.path).reading(0).palette_index == 75)
        case "save_failure":
            #expect(doc.saves == 1 && doc.dirty && outcome.reason == "save_unconfirmed")
        default:
            #expect(doc.saves == 0 && doc.dirty && outcome.observed == nil)
        }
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

    @Test func colorsMenuRequiresTheLocalizedWindowPathAndSelector() throws {
        let ax = FakeAXRuntimeBuilder()
        let app = ax.element(970_001), bar = ax.element(970_002), window = ax.element(970_003)
        let menu = ax.element(970_004), item = ax.element(970_005), assign = ax.element(970_006)
        ax.setAttribute(app, kAXMenuBarAttribute as String, bar)
        ax.setRole(window, kAXMenuBarItemRole as String)
        ax.setRole(menu, kAXMenuRole as String)
        ax.setChildren(bar, [window])
        ax.setChildren(window, [menu])
        ax.setChildren(menu, [assign, item])
        for leaf in [assign, item] {
            ax.setRole(leaf, kAXMenuItemRole as String)
            ax.setAttribute(leaf, kAXEnabledAttribute as String, true)
            ax.setAttribute(leaf, kAXIdentifierAttribute as String, "globalMenuItemCall:")
        }
        ax.setAttribute(assign, kAXTitleAttribute as String, AXLocalePolicy.assignTrackColor.canonical)
        let runtime = ax.makeLogicRuntime(appElement: app)
        for title in AXLocalePolicy.windowMenuBar.labels {
            ax.setAttribute(window, kAXTitleAttribute as String, title)
            for label in AXLocalePolicy.trackColorWindow.labels {
                ax.setAttribute(item, kAXTitleAttribute as String, label)
                let found = try #require(SavedTrackColor.colorsMenuItem(runtime: runtime))
                #expect(CFEqual(found, item))
            }
        }
        // 13.0.1 has it under View and no longer under Window.
        ax.setAttribute(window, kAXTitleAttribute as String, AXLocalePolicy.viewMenuBar.canonical)
        // macOS names it Show Colors once the View menu was opened (12-29).
        let shown = SavedTrackColor.shownColorsItem.labels
        #expect(shown.contains("색상 보기") && shown.contains("Farben einblenden") && shown.contains("カラーパネルを表示"))
        for label in shown + AXLocalePolicy.colorsWindowMenuItem.labels {
            ax.setAttribute(item, kAXTitleAttribute as String, label)
            let underView = SavedTrackColor.colorsMenuItem(runtime: runtime).map { CFEqual($0, item) } ?? false
            #expect(underView, "\(label)")
        }
        ax.setAttribute(item, kAXEnabledAttribute as String, false)
        #expect(SavedTrackColor.colorsMenuItem(runtime: runtime) == nil)
        ax.setAttribute(item, kAXEnabledAttribute as String, true)
        ax.setAttribute(item, kAXIdentifierAttribute as String, "other:")
        #expect(SavedTrackColor.colorsMenuItem(runtime: runtime) == nil)
    }

    @Test func measuredPaletteRequiresTheExactVisibleWindow() throws {
        let screen = CGRect(x: -1440, y: 0, width: 1440, height: 900)
        let frame = CGRect(x: -800, y: 500, width: 733, height: 130)
        let title = AXLocalePolicy.trackColorWindow.canonical
        func point(_ index: Int) -> CGPoint? {
            SavedTrackColor.swatchPoint(index, title: title, frame: frame, displays: [screen])
        }
        for label in AXLocalePolicy.trackColorWindow.labels {
            #expect(SavedTrackColor.swatchPoint(0, title: label, frame: frame, displays: [screen]) == point(0))
        }
        #expect(point(0) == CGPoint(x: -742.5, y: 548))
        #expect(point(71) == CGPoint(x: -98.5, y: 588))
        #expect(point(72) == CGPoint(x: -742.5, y: 608))
        #expect(point(95) == CGPoint(x: -98.5, y: 608))
        #expect(point(-1) == nil && point(96) == nil)
        let points = try (0..<96).map { try #require(point($0)) }
        #expect(!points.contains(CGPoint(x: -761, y: 548)))
        #expect(SavedTrackColor.swatchPoint(0, title: "Other", frame: frame, displays: [screen]) == nil)
        #expect(SavedTrackColor.swatchPoint(8, title: title, frame: frame.offsetBy(dx: 433.5, dy: 0), displays: [screen]) == nil)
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

    /// #1688, 13.0.1, 2026-12-28: the first save after an offline edit had 0x93 -> 0xd7 at +8 of one header and nothing else.
    @Test func aSequenceNumberOfTheOpenSessionIsNoChange() {
        let header = Data((0..<303).map { UInt8($0 % 251) })
        func changed(_ at: Int) -> Data { var other = header; other[at] ^= 0x44; return other }
        for at in [8, 9] {
            #expect(SavedTrackColor.lastingBytes(ofSequenceHeader: changed(at)) == SavedTrackColor.lastingBytes(ofSequenceHeader: header))
        }
        for at in [0, 7, 12, 16, 302] {
            #expect(SavedTrackColor.lastingBytes(ofSequenceHeader: changed(at)) != SavedTrackColor.lastingBytes(ofSequenceHeader: header))
        }
        #expect(SavedTrackColor.lastingBytes(ofSequenceHeader: header.dropFirst(296)) == header.dropFirst(296))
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
        #expect(peer.reason.hasPrefix("saved_inventory_mismatch: ") && !peer.verified && doc.saves == 1)
    }
}
