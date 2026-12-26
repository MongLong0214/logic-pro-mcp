import Foundation
import MCP
import Testing
@testable import LogicProMCP

/// Owns one fresh name. Callers cannot pass a removal target or derive one from a child.
struct TestScratch: Sendable {
    let url: URL

    init(_ prefix: String, suffix: String = "") {
        let name = prefix + UUID().uuidString + suffix
        precondition(!name.contains("/"))
        url = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(name)
    }

    static func directory(_ prefix: String, suffix: String = "") throws -> TestScratch {
        let item = TestScratch(prefix, suffix: suffix)
        try FileManager.default.createDirectory(at: item.url, withIntermediateDirectories: false)
        return item
    }

    static func isSafe(_ url: URL) -> Bool {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.resolvingSymlinksInPath().standardizedFileURL.pathComponents
        let target = url.resolvingSymlinksInPath().standardizedFileURL
        return url.isFileURL && target.path != "/"
            && target.path != fm.homeDirectoryForCurrentUser.resolvingSymlinksInPath().standardizedFileURL.path
            && target.pathComponents.count == root.count + 1
            && target.pathComponents.starts(with: root)
            && target.path == url.standardizedFileURL.path
    }

    func remove() {
        guard Self.isSafe(url) else { return }
        try? FileManager.default.removeItem(at: url)
    }
}

/// #1906 phase 3: the offline project editor, against a synthetic record stream laid out as
/// Logic's own saves are (no Logic-authored bytes are redistributed here).
@Suite("Issue1906 offline project editor")
struct Issue1906OfflineEditorTests {
    // MARK: - Synthetic project

    private static func record(_ tag: String, owner: Int = 0, key: Int = 0xFFFF, slot: Int = 0, _ payload: [UInt8]) -> [UInt8] {
        var h = [UInt8](repeating: 0, count: 36)
        h[10] = UInt8(slot & 0xFF); h[11] = UInt8(slot >> 8)
        h.replaceSubrange(0..<4, with: Array(tag.utf8))
        h[14] = UInt8(owner & 0xFF); h[15] = UInt8(owner >> 8)
        h[18] = UInt8(key & 0xFF); h[19] = UInt8(key >> 8)
        LogicProjectData.put32(&h, 28, payload.count)
        return h + payload
    }

    private static func channel(_ label: String, size: Int = 260) -> [UInt8] {
        var p = [UInt8](repeating: 0, count: size)
        p[24] = 1; p[25] = 1
        let l = Array(" \(label)".utf8)
        p.replaceSubrange(60..<(60 + l.count), with: l)
        LogicProjectData.put32(&p, 116, 90 << 24)
        p[85] = 90; p[89] = 64
        return p
    }

    private static func line(_ bytes: [Int: UInt8] = [:], u32: [Int: Int] = [:]) -> [UInt8] {
        var l = [UInt8](repeating: 0, count: 16)
        for (k, v) in bytes { l[k] = v }
        for (k, v) in u32 { LogicProjectData.put32(&l, k, v) }
        return l
    }

    private static let end = line([0: 0xF1], u32: [4: 0x3FFF_FFFF])

    private static func tempoEvents(_ bpms: [Double]) -> [UInt8] {
        bpms.enumerated().flatMap { i, bpm in
            line([0: 0x60], u32: [4: 38400 + 3840 * i]) + line([7: 0x88], u32: [0: Int(bpm * 10_000)])
        } + end
    }

    private static func regionName(_ name: String) -> [UInt8] {
        var p = [UInt8](repeating: 0, count: 16)
        let n = Array(name.utf8)
        p += [UInt8(n.count & 0xFF), UInt8(n.count >> 8)] + n + (n.count % 2 == 1 ? [0] : [])
        return p + [UInt8](repeating: 0, count: 80)
    }

    private static func notes(_ pv: [(Int, Int)]) -> [UInt8] {
        pv.enumerated().flatMap { i, n in
            line([0: 0x90, 11: UInt8(n.1), 12: UInt8(n.0)], u32: [4: 38400 + 960 * i])
                + line([7: 0x89], u32: [12: 480])
        } + end
    }

    static let rtfName = Array("{\\rtf1\\ansi\\ansicpg1252\\cocoartf2822\n\\pard\\f0\\fs24 \\cf0 Chorus}".utf8)
    static let rtfEmpty = Array("{\\rtf1\\ansi\\ansicpg1252\\cocoartf2822\n{\\*\\expandedcolortbl;;}\n}".utf8)

    private static func markerTrack() -> [UInt8] {
        let arrangement = record("qeSM", [UInt8](repeating: 0, count: 64))
            + record("qSvE", line([0: 0x11], u32: [4: 38400]) + end)
        var marks: [UInt8] = []
        for (tick, slot) in [(38400, 20), (76800, 24), (115200, 28), (153600, 32)] {
            let head: [UInt8] = line([0: 0x12], u32: [4: tick])
            let data: [UInt8] = line([7: 0x88], u32: [0: slot])
            let third: [UInt8] = line([7: 0x88])
            marks += head
            marks += data
            marks += third
        }
        marks += end
        let markerSeq = record("qeSM", [UInt8](repeating: 0, count: 64)) + record("qSvE", marks)
        func text(_ slot: Int, _ name: [UInt8]) -> [UInt8] {
            var head = [UInt8](repeating: 0, count: 98)
            let size = 98 + name.count + 1
            LogicProjectData.put32(&head, 0, size)
            LogicProjectData.put32(&head, 20, size)
            head[16] = 98
            return record("qSxT", slot: slot, head + name + [0])
        }
        return arrangement + markerSeq + text(20, Array("Intro".utf8)) + text(24, rtfName) + text(28, Array("Outro".utf8)) + text(32, rtfEmpty)
    }

    static func projectBytes(format: Int = 2514, tempos: [Double] = [96], regions: [String] = ["Beat A", "Beat B"]) -> [UInt8] {
        var song = [UInt8](repeating: 0, count: 220)
        for at in [110, 114, 198] { LogicProjectData.put32(&song, at, Int(tempos[0] * 10_000)) }
        var body = record("gnoS", song)
        body += record("OCuA", owner: 295, channel("Inst 1"))
        body += record("OCuA", owner: 295, channel("Inst 1", size: 210))   // a shorter copy Logic also keeps
        body += record("OCuA", owner: 1, channel("Audio 2"))
        body += record("qeSM", [UInt8](repeating: 0, count: 64)) + record("qSvE", tempoEvents(tempos))
        body += markerTrack()
        for r in regions {
            body += record("qeSM", regionName(r)) + record("qSvE", notes([(48, 67), (50, 51)]))
        }
        var head = [UInt8](repeating: 0, count: 24)
        head.replaceSubrange(0..<4, with: LogicProjectData.signature)
        head[4] = UInt8(format & 0xFF); head[5] = UInt8(format >> 8)
        LogicProjectData.put32(&head, 0x10, body.count)
        return head + body
    }

    static func makeProject(in dir: URL, name: String = "P", bytes: [UInt8] = projectBytes()) throws -> URL {
        let bundle = dir.appendingPathComponent("\(name).logicx")
        let alt = bundle.appendingPathComponent("Alternatives/000")
        try FileManager.default.createDirectory(at: alt, withIntermediateDirectories: true)
        try Data(bytes).write(to: alt.appendingPathComponent("ProjectData"))
        return bundle
    }

    static func tempDir() throws -> (URL, TestScratch) {
        let scratch = try TestScratch.directory("lpm-1906-\(getpid())-")
        return (scratch.url, scratch)
    }

    @Test("Scratch cleanup rejects shared roots and paths outside the temporary directory")
    func cleanupBoundary() throws {
        let fm = FileManager.default
        let (_, scratch) = try Self.tempDir()
        defer { scratch.remove() }
        #expect(TestScratch.isSafe(scratch.url))
        #expect(!TestScratch.isSafe(fm.temporaryDirectory))
        #expect(!TestScratch.isSafe(fm.homeDirectoryForCurrentUser))
        #expect(!TestScratch.isSafe(URL(fileURLWithPath: "/")))
        #expect(!TestScratch.isSafe(URL(fileURLWithPath: "/etc/hosts")))
        let link = scratch.url.appendingPathComponent("outside")
        try fm.createSymbolicLink(at: link, withDestinationURL: fm.homeDirectoryForCurrentUser)
        #expect(!TestScratch.isSafe(link))
    }

    @Test("A failed edit releases its scratch directory and ledger")
    func temporaryFilesAreRemovedOnFailure() throws {
        struct Failure: Error {}
        var paths: [URL] = []
        func edit() throws {
            let (directory, scratch) = try Self.tempDir()
            defer { scratch.remove() }
            let logic = FakeLogic()
            paths = [directory, logic.ledger]
            try withExtendedLifetime(logic) { try Data([1]).write(to: logic.ledger) }
            throw Failure()
        }
        do { try edit() } catch is Failure {}
        #expect(paths.count == 2)
        #expect(paths.allSatisfy { !FileManager.default.fileExists(atPath: $0.path) })
    }

    // MARK: - Reading and editing bytes

    @Test("reads channels, tempo and MIDI notes from the record stream")
    func reads() throws {
        let d = try LogicProjectData(bytes: Self.projectBytes())
        #expect(d.fileFormat == 2514)
        #expect(d.channels().map(\.label) == ["Audio 2", "Inst 1"])
        let inst = try d.channel("Inst 1")
        #expect(inst.faderDB == 0 && inst.pan == 0 && !inst.mute && !inst.solo)
        #expect(d.tempo() == .init(bpm: 96, eventCount: 1))
        let r = try d.region("Beat A")
        #expect(r.notes.map(\.pitch) == [48, 50] && r.notes.map(\.velocity) == [67, 51] && r.notes.map(\.length) == [480, 480])
    }

    @Test("fader, pan, mute and solo land in every record of the channel, same length")
    func channelEdits() throws {
        var d = try LogicProjectData(bytes: Self.projectBytes())
        let size = d.bytes.count
        try d.setFader("Inst 1", decibels: -6.5)
        try d.setPan("Inst 1", -20)
        try d.setMute("Audio 2", true)
        try d.setSolo("Inst 1", true)
        let again = try LogicProjectData(bytes: d.bytes)
        #expect(again.bytes.count == size)
        let inst = try again.channel("Inst 1")
        #expect(abs((inst.faderDB ?? 0) + 6.5) < 0.001 && inst.pan == -20 && inst.solo)
        #expect(try again.channel("Audio 2").mute)
        // The shorter copy carries the same fader word and its integer byte.
        for r in again.records where r.tag == "OCuA" && r.owner == 295 {
            #expect(LogicProjectData.u32(again.bytes, r.payload + 116) == inst.faderWord)
            #expect(Int(again.bytes[r.payload + 85]) == inst.faderWord >> 24)
        }
        try d.setFader("Inst 1", decibels: -.infinity)
        #expect(try d.channel("Inst 1").faderDB == nil)
        #expect(throws: LogicProjectData.Failure.self) { try d.setFader("Inst 1", decibels: 7) }
        #expect(throws: LogicProjectData.Failure.self) { try d.setPan("Inst 1", 64) }
        #expect(throws: LogicProjectData.Failure.unknownChannel("Bus 9")) { try d.setPan("Bus 9", 0) }
    }

    @Test("tempo sets the event and the song words; a map with changes is refused")
    func tempo() throws {
        var d = try LogicProjectData(bytes: Self.projectBytes())
        try d.setTempo(123.5)
        #expect(d.tempo()?.bpm == 123.5)
        let song = try #require(d.records.first { $0.tag == "gnoS" })
        for at in [110, 114, 198] { #expect(LogicProjectData.u32(d.bytes, song.payload + at) == 1_235_000) }
        var changes = try LogicProjectData(bytes: Self.projectBytes(tempos: [96, 140]))
        #expect(throws: LogicProjectData.Failure.self) { try changes.setTempo(100) }
        #expect(throws: LogicProjectData.Failure.self) { try d.setTempo(2) }
    }

    @Test("transpose and velocity rewrite one region's notes; others stay")
    func notes() throws {
        var d = try LogicProjectData(bytes: Self.projectBytes())
        try d.transposeNotes(region: "Beat A", semitones: 2)
        try d.setNoteVelocity(region: "Beat A", velocity: 100)
        #expect(try d.region("Beat A").notes.map(\.pitch) == [50, 52])
        #expect(try d.region("Beat A").notes.map(\.velocity) == [100, 100])
        #expect(try d.region("Beat B").notes.map(\.pitch) == [48, 50])
        #expect(throws: LogicProjectData.Failure.self) { try d.transposeNotes(region: "Beat A", semitones: 100) }
        #expect(throws: LogicProjectData.Failure.self) { try d.setNoteVelocity(region: "Beat A", velocity: 0) }
        var dup = try LogicProjectData(bytes: Self.projectBytes(regions: ["Same", "Same"]))
        #expect(throws: LogicProjectData.Failure.ambiguousRegion("Same", 2)) { try dup.transposeNotes(region: "Same", semitones: 1) }
    }

    @Test("reads markers (plain and Logic's RTF names) and the tempo map")
    func markersAndTempoMap() throws {
        let d = try LogicProjectData(bytes: Self.projectBytes(tempos: [96, 140]))
        #expect(d.markers().map(\.name) == ["Intro", "Chorus", "Outro", ""])
        #expect(d.markers().map(\.tick) == [38400, 76800, 115200, 153600])
        #expect(d.tempoEvents().map(\.bpm) == [96, 140])
    }

    @Test("a marker moves between its neighbours, never past one")
    func markerMove() throws {
        var d = try LogicProjectData(bytes: Self.projectBytes())
        try d.moveMarker("Chorus", toTick: 80640)
        #expect(try d.marker("Chorus").tick == 80640)
        #expect(try d.marker("#3").name == "Outro")
        #expect(throws: LogicProjectData.Failure.self) { try d.marker("#5") }
        #expect(throws: LogicProjectData.Failure.self) { try d.moveMarker("Chorus", toTick: 200000) }
        #expect(throws: LogicProjectData.Failure.self) { try d.moveMarker("Nope", toTick: 40000) }
    }

    @Test("a marker is renamed inside Logic's RTF or plain record, and deleted with its name record")
    func markerRenameDelete() throws {
        var d = try LogicProjectData(bytes: Self.projectBytes())
        let before = d.bytes.count
        try d.renameMarker("Chorus", to: "Hook Two")
        try d.renameMarker("#1", to: "Start")
        #expect(d.markers().map(\.name) == ["Start", "Hook Two", "Outro", ""])
        let rtf = try #require(d.textRecord(slot: 24))
        let text = String(decoding: d.bytes[rtf.payload..<rtf.end], as: UTF8.self)
        #expect(text.contains("\\cf0 Hook Two}"))   // Logic's RTF header kept
        #expect(LogicProjectData.u32(d.bytes, rtf.payload) == rtf.payloadSize)        // size words follow
        #expect(LogicProjectData.u32(d.bytes, rtf.payload + 20) == rtf.payloadSize)
        #expect(d.bytes.count == before + 2)           // "Chorus" -> "Hook Two", "Intro" -> "Start"
        // The unnamed marker takes the paragraph RTF Logic saved for another name record.
        try d.renameMarker("#4", to: "Bridge")
        let named = try #require(d.textRecord(slot: 32))
        #expect(String(decoding: d.bytes[named.payload..<named.end], as: UTF8.self).contains("\\pard\\f0\\fs24 \\cf0 Bridge}"))
        try d.deleteMarker("Outro")
        #expect(d.markers().map(\.name) == ["Start", "Hook Two", "Bridge"])
        #expect(d.textRecord(slot: 28) == nil)
        _ = try LogicProjectData(bytes: d.bytes)       // the stream still walks to its end
        #expect(throws: LogicProjectData.Failure.self) { try d.renameMarker("Start", to: "a\u{7}b") }
    }

    @Test("a damaged stream and another file format are refused")
    func refusals() throws {
        var bytes = Self.projectBytes()
        bytes.removeLast()
        #expect(throws: LogicProjectData.Failure.self) { try LogicProjectData(bytes: bytes) }
        let old = try LogicProjectData(bytes: Self.projectBytes(format: 2512))
        #expect(throws: LogicProjectData.Failure.unsupportedFormat(2512)) { try old.requireSupportedFormat() }
    }

    // MARK: - The round trip

    /// A Logic stand-in: opening makes the path the front document, saving rewrites the file
    /// through `resave`, closing clears it.
    final class FakeLogic: @unchecked Sendable {
        var open: [String] = []
        var front: String?
        var tempo: Double?
        var log: [String] = []
        var resave: ([UInt8]) -> [UInt8] = { $0 }
        var saveFails = false
        var closeFails = false
        /// Logic bounces or has a dialog open: the close is refused with this answer and not sent.
        var busy: String?
        var closedPaths: [String] = []
        var frontNeverArrives = false
        private let ledgerFile = TestScratch("lpm-1906-ledger-", suffix: ".txt")
        var ledger: URL { ledgerFile.url }
        deinit { ledgerFile.remove() }

        func session() -> OfflineProjectEditor.Session {
            .init(
                openDocuments: { self.open + (self.front.map { [$0] } ?? []) },
                open: { p in self.log.append("open"); self.front = p; return true },
                frontDocument: { self.frontNeverArrives ? nil : self.front },
                save: { path in
                    guard self.front == path else { return false }
                    self.log.append("save")
                    if self.saveFails { return false }
                    guard let f = self.front, let url = try? OfflineProjectEditor.projectDataURL(URL(fileURLWithPath: f)),
                          let b = try? Data(contentsOf: url) else { return false }
                    return (try? Data(self.resave([UInt8](b))).write(to: url)) != nil
                },
                close: { path in
                    if let busy = self.busy { return busy }
                    self.log.append("close")
                    self.closedPaths.append(path)
                    if self.closeFails { return "Close was sent once, but the project was not read as closed." }
                    if self.front == path { self.front = nil } else { self.open.removeAll { $0 == path } }
                    return nil
                },
                liveTempo: { self.tempo },
                sleep: { _ in }, openTimeout: 2, ownershipLedger: self.ledger)
        }
    }

    private func request(_ src: URL, _ dst: URL?, _ ops: [OfflineProjectEditor.Operation]) -> OfflineProjectEditor.Request {
        .init(source: src.path, destination: dst?.path, owned: dst == nil, operations: ops)
    }

    @Test("an edit goes to a new copy and is reported only after two Logic round trips")
    func copyRoundTrip() async throws {
        let (dir, scratch) = try Self.tempDir()
        defer { scratch.remove() }
        let src = try Self.makeProject(in: dir)
        let dst = dir.appendingPathComponent("Edited.logicx")
        let logic = FakeLogic()
        logic.tempo = 123.5
        let out = await OfflineProjectEditor.run(request(src, dst, [
            .fader(channel: "Inst 1", decibels: -6.5), .pan(channel: "Inst 1", value: -20), .tempo(bpm: 123.5),
            .transpose(region: "Beat A", semitones: 2),
        ]), session: logic.session())
        #expect(out.success, "\(out.json)")
        #expect(out.json["state"] as? String == "A")
        #expect((out.json["rounds"] as? [[String: Any]])?.count == 2)
        #expect(logic.log == ["open", "save", "close", "open", "save", "close"])
        // The source is untouched; the copy holds the edit.
        #expect(try OfflineProjectEditor.load(src).bytes == Self.projectBytes())
        let edited = try OfflineProjectEditor.load(dst)
        let pan = try edited.channel("Inst 1").pan
        #expect(edited.tempo()?.bpm == 123.5 && pan == -20)
    }

    @Test("a value Logic's save changes fails verification")
    func resaveMismatch() async throws {
        let (dir, scratch) = try Self.tempDir()
        defer { scratch.remove() }
        let src = try Self.makeProject(in: dir)
        let logic = FakeLogic()
        logic.resave = { bytes in   // Logic springs the pan back to centre
            var d = try! LogicProjectData(bytes: bytes)
            try! d.setPan("Inst 1", 0)
            return d.bytes
        }
        let out = await OfflineProjectEditor.run(request(src, dir.appendingPathComponent("E.logicx"),
                                                         [.pan(channel: "Inst 1", value: -20)]), session: logic.session())
        #expect(!out.success)
        #expect(out.json["error"] as? String == "readback_mismatch")
        let hint = try #require(out.json["hint"] as? String)
        #expect(hint.contains("pan:Inst 1"))
    }

    @Test("a live tempo that does not match fails before Logic saves")
    func liveTempoMismatch() async throws {
        let (dir, scratch) = try Self.tempDir()
        defer { scratch.remove() }
        let src = try Self.makeProject(in: dir)
        let logic = FakeLogic()
        logic.tempo = 96
        let out = await OfflineProjectEditor.run(request(src, dir.appendingPathComponent("E.logicx"), [.tempo(bpm: 140)]),
                                                 session: logic.session())
        #expect(!out.success)
        #expect(logic.log == ["open", "close"])
    }

    @Test("an owned project that fails verification is restored from its backup")
    func ownedRestore() async throws {
        let (dir, scratch) = try Self.tempDir()
        defer { scratch.remove() }
        let src = try Self.makeProject(in: dir)
        let logic = FakeLogic()
        OfflineProjectEditor.recordOwned(src, ledger: logic.ledger)
        logic.resave = { bytes in var d = try! LogicProjectData(bytes: bytes); try! d.setMute("Audio 2", false); return d.bytes }
        let out = await OfflineProjectEditor.run(request(src, nil, [.mute(channel: "Audio 2", on: true)]), session: logic.session())
        #expect(!out.success)
        #expect(try #require(out.json["restored_from_backup"] as? Bool))
        #expect(try OfflineProjectEditor.load(src).bytes == Self.projectBytes())
        let backup = try #require(out.json["backup"] as? String)
        #expect(FileManager.default.fileExists(atPath: backup))
    }

    @Test("nothing is written while Logic has a document open, onto an existing path, or for another format")
    func writeRefusals() async throws {
        let (dir, scratch) = try Self.tempDir()
        defer { scratch.remove() }
        let src = try Self.makeProject(in: dir)
        let logic = FakeLogic()
        logic.open = ["/Users/someone/Song.logicx"]
        let dst = dir.appendingPathComponent("E.logicx")
        var out = await OfflineProjectEditor.run(request(src, dst, [.pan(channel: "Inst 1", value: 1)]), session: logic.session())
        #expect(!out.success)
        #expect(!(try #require(out.json["write_attempted"] as? Bool)))
        #expect(!FileManager.default.fileExists(atPath: dst.path) && logic.log.isEmpty)

        logic.open = []
        out = await OfflineProjectEditor.run(request(src, src, [.pan(channel: "Inst 1", value: 1)]), session: logic.session())
        #expect(!out.success && logic.log.isEmpty)

        let old = try Self.makeProject(in: dir, name: "Old", bytes: Self.projectBytes(format: 2512))
        out = await OfflineProjectEditor.run(request(old, dst, [.pan(channel: "Inst 1", value: 1)]), session: logic.session())
        #expect(!out.success && !FileManager.default.fileExists(atPath: dst.path) && logic.log.isEmpty)
    }

    private func ownedProject(in dir: URL) throws -> (URL, FakeLogic) {
        let src = try Self.makeProject(in: dir)
        let logic = FakeLogic()
        OfflineProjectEditor.recordOwned(src, ledger: logic.ledger)
        return (src, logic)
    }

    @Test("save fails and the document cannot be closed: nothing is restored under an open document")
    func noRestoreUnderOpenDocument() async throws {
        let (dir, scratch) = try Self.tempDir()
        defer { scratch.remove() }
        let (src, logic) = try ownedProject(in: dir)
        logic.saveFails = true
        logic.closeFails = true
        let out = await OfflineProjectEditor.run(request(src, nil, [.pan(channel: "Inst 1", value: 5)]), session: logic.session())
        #expect(!out.success)
        #expect(out.json["error"] as? String == "document_left_open")
        #expect(!(try #require(out.json["restored_from_backup"] as? Bool)))
        // The edited bytes are still there: the bundle was not swapped under Logic.
        #expect(try OfflineProjectEditor.load(src).channel("Inst 1").pan == 5)
    }

    @Test("save fails, the document closes unsaved and is proven closed, then the backup is restored")
    func saveFailureClosesThenRestores() async throws {
        let (dir, scratch) = try Self.tempDir()
        defer { scratch.remove() }
        let (src, logic) = try ownedProject(in: dir)
        logic.saveFails = true
        let out = await OfflineProjectEditor.run(request(src, nil, [.pan(channel: "Inst 1", value: 5)]), session: logic.session())
        #expect(!out.success)
        #expect(logic.log == ["open", "save", "close"])
        #expect(try #require(out.json["restored_from_backup"] as? Bool))
        #expect(try OfflineProjectEditor.load(src).bytes == Self.projectBytes())
        // state_after reports the restored project, not the edit.
        let after = try #require(out.json["state_after"] as? [String: Any])
        let channels = try #require(after["channels"] as? [[String: Any]])
        #expect(channels.first { $0["channel"] as? String == "Inst 1" }?["pan"] as? Int == 0)
    }

    @Test("close fails after a good save: reported as left open, no restore")
    func closeFailure() async throws {
        let (dir, scratch) = try Self.tempDir()
        defer { scratch.remove() }
        let (src, logic) = try ownedProject(in: dir)
        logic.closeFails = true
        let out = await OfflineProjectEditor.run(request(src, nil, [.pan(channel: "Inst 1", value: 5)]), session: logic.session())
        #expect(out.json["error"] as? String == "document_left_open")
        #expect(!(try #require(out.json["restored_from_backup"] as? Bool)))
    }

    @Test("the front document never arrives: the open document is closed before restoring")
    func frontTimeout() async throws {
        let (dir, scratch) = try Self.tempDir()
        defer { scratch.remove() }
        let (src, logic) = try ownedProject(in: dir)
        logic.frontNeverArrives = true
        let out = await OfflineProjectEditor.run(request(src, nil, [.pan(channel: "Inst 1", value: 5)]), session: logic.session())
        // It is closed by its own path, whatever is in front, and then restored.
        #expect(logic.log == ["open", "close"])
        #expect(try #require(out.json["restored_from_backup"] as? Bool))
        #expect(try OfflineProjectEditor.load(src).bytes == Self.projectBytes())
    }

    @Test("Logic bounces or has a dialog open: the document stays open, nothing is restored, and the answer says why",
          arguments: [false, true])
    func busyLogicKeepsTheDocumentOpen(saveFails: Bool) async throws {
        let (dir, scratch) = try Self.tempDir()
        defer { scratch.remove() }
        let (src, logic) = try ownedProject(in: dir)
        logic.saveFails = saveFails
        logic.busy = "Logic is working (\"Bouncing\"). Wait until it has finished, or cancel it in Logic."
        let out = await OfflineProjectEditor.run(request(src, nil, [.pan(channel: "Inst 1", value: 5)]), session: logic.session())
        #expect(out.json["error"] as? String == "document_left_open")
        #expect(logic.log == ["open", "save"] && logic.closedPaths.isEmpty)
        #expect(!(try #require(out.json["restored_from_backup"] as? Bool)))
        #expect(try #require(out.json["hint"] as? String).contains("cancel it in Logic"))
    }

    @Test("only the edited document is closed, although another one comes to the front")
    func closesOnlyItsOwnDocument() async throws {
        let (dir, scratch) = try Self.tempDir()
        defer { scratch.remove() }
        let (src, logic) = try ownedProject(in: dir)
        logic.resave = { bytes in   // someone opens another project while ours is being saved
            logic.open = [src.path]
            logic.front = "/Users/someone/Song.logicx"
            return bytes
        }
        let out = await OfflineProjectEditor.run(request(src, nil, [.pan(channel: "Inst 1", value: 5)]), session: logic.session())
        #expect(logic.closedPaths.first.map { OfflineProjectEditor.canonical(URL(fileURLWithPath: $0)) } == OfflineProjectEditor.canonical(src))
        #expect(!logic.closedPaths.contains("/Users/someone/Song.logicx"))
        #expect(logic.front == "/Users/someone/Song.logicx")
        #expect(out.json["error"] as? String != "document_left_open")
    }

    @Test("a failed restore is reported as not restored")
    func restoreFailureReported() throws {
        let (dir, scratch) = try Self.tempDir()
        defer { scratch.remove() }
        let target = try Self.makeProject(in: dir)
        let missingBackup = dir.appendingPathComponent("gone.logicx")
        #expect(OfflineProjectEditor.restore(target, from: missingBackup) != nil)
        #expect(FileManager.default.fileExists(atPath: target.path))
    }

    @Test("Logic re-saving in another file format fails verification")
    func resavedFormatChecked() async throws {
        let (dir, scratch) = try Self.tempDir()
        defer { scratch.remove() }
        let src = try Self.makeProject(in: dir)
        let logic = FakeLogic()
        logic.resave = { var b = $0; b[4] = 0xD0; b[5] = 0x09; return b }   // 2512
        let out = await OfflineProjectEditor.run(request(src, dir.appendingPathComponent("E.logicx"),
                                                         [.pan(channel: "Inst 1", value: 3)]), session: logic.session())
        #expect(!out.success)
        #expect(try #require(out.json["hint"] as? String).contains("file format"))
    }

    @Test("owned: true needs a project this editor created; its own copy qualifies")
    func ownedNeedsProof() async throws {
        let (dir, scratch) = try Self.tempDir()
        defer { scratch.remove() }
        let src = try Self.makeProject(in: dir)
        let logic = FakeLogic()
        var out = await OfflineProjectEditor.run(request(src, nil, [.pan(channel: "Inst 1", value: 3)]), session: logic.session())
        #expect(!out.success && logic.log.isEmpty)
        let copy = dir.appendingPathComponent("Mine.logicx")
        out = await OfflineProjectEditor.run(request(src, copy, [.pan(channel: "Inst 1", value: 3)]), session: logic.session())
        #expect(out.success)
        out = await OfflineProjectEditor.run(request(copy, nil, [.pan(channel: "Inst 1", value: 4)]), session: logic.session())
        #expect(out.success, "\(out.json)")
    }

    @Test("the ownership ledger keeps one valid entry per path and rejects a new project at an old path")
    func ownershipLedger() throws {
        let (dir, scratch) = try Self.tempDir()
        defer { scratch.remove() }
        let ledger = dir.appendingPathComponent("ledger.txt")
        let p = try Self.makeProject(in: dir, name: "Owned")
        #expect(OfflineProjectEditor.recordOwned(p, ledger: ledger))
        #expect(OfflineProjectEditor.recordOwned(p, ledger: ledger))
        #expect(OfflineProjectEditor.ownedEntries(ledger).count == 1)
        #expect(OfflineProjectEditor.isOwned(p, ledger: ledger))
        // A different project made later at the same path has no matching token.
        try FileManager.default.removeItem(at: p)
        _ = try Self.makeProject(in: dir, name: "Owned")
        #expect(!OfflineProjectEditor.isOwned(p, ledger: ledger))
        // An entry whose bundle is gone no longer counts.
        let other = try Self.makeProject(in: dir, name: "Other")
        #expect(OfflineProjectEditor.recordOwned(other, ledger: ledger))
        try FileManager.default.removeItem(at: other)
        #expect(!OfflineProjectEditor.isOwned(other, ledger: ledger))
        // Writing prunes every entry whose bundle is gone or no longer matches.
        let third = try Self.makeProject(in: dir, name: "Third")
        #expect(OfflineProjectEditor.recordOwned(third, ledger: ledger))
        let text = try String(contentsOf: ledger, encoding: .utf8)
        #expect(text.split(separator: "\n").count == 1)
    }

    @Test("paths are compared after resolving symlinks")
    func symlinkedPaths() async throws {
        let (dir, scratch) = try Self.tempDir()
        defer { scratch.remove() }
        let src = try Self.makeProject(in: dir)
        let link = dir.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: dir)
        let logic = FakeLogic()
        // The same project through a symlinked folder is refused as its own destination.
        let out = await OfflineProjectEditor.run(request(src, link.appendingPathComponent("P.logicx"),
                                                         [.pan(channel: "Inst 1", value: 3)]), session: logic.session())
        #expect(!out.success && logic.log.isEmpty)
        // An owned project recorded under its real path is found through the link.
        OfflineProjectEditor.recordOwned(src, ledger: logic.ledger)
        let viaLink = await OfflineProjectEditor.run(
            .init(source: link.appendingPathComponent("P.logicx").path, destination: nil, owned: true,
                  operations: [.pan(channel: "Inst 1", value: 3)]), session: logic.session())
        #expect(viaLink.success, "\(viaLink.json)")
    }

    @Test("parameters: destination or owned, and every edit's field is checked")
    func parse() throws {
        let edits: [[String: Any]] = [["field": "fader_db", "channel": "Inst 1", "value": -3],
                                      ["field": "fader_db", "channel": "Inst 2", "value": "-inf"],
                                      ["field": "mute", "channel": "Inst 1", "value": true],
                                      ["field": "transpose", "region": "Beat A", "value": -12]]
        let r = try OfflineProjectEditor.parse(["source": "/a.logicx", "destination": "/b.logicx", "edits": edits])
        #expect(r.operations == [.fader(channel: "Inst 1", decibels: -3), .fader(channel: "Inst 2", decibels: -.infinity),
                                 .mute(channel: "Inst 1", on: true), .transpose(region: "Beat A", semitones: -12)])
        #expect(throws: (any Error).self) { try OfflineProjectEditor.parse(["source": "/a.logicx", "edits": edits]) }
        #expect(throws: (any Error).self) {
            try OfflineProjectEditor.parse(["source": "/a.logicx", "destination": "/b.logicx", "owned": true, "edits": edits])
        }
        #expect(throws: (any Error).self) {
            try OfflineProjectEditor.parse(["source": "/a.logicx", "destination": "/b.logicx",
                                            "edits": [["field": "plugin_param", "value": 1]]])
        }
        #expect(throws: (any Error).self) {
            try OfflineProjectEditor.parse(["source": "/a.logicx", "destination": "/b.logicx",
                                            "edits": [["field": "pan", "channel": "Inst 1", "value": 1.5]]])
        }
    }

    @Test("the dispatcher refuses an unconfirmed edit and reads a file without Logic")
    func dispatcher() async throws {
        let (dir, scratch) = try Self.tempDir()
        defer { scratch.remove() }
        let src = try Self.makeProject(in: dir)
        let router = ChannelRouter()
        let cache = StateCache()
        let refused = await ProjectDispatcher.handle(
            command: "offline_edit",
            params: ["source": .string(src.path), "destination": .string(dir.appendingPathComponent("E.logicx").path),
                     "edits": .array([.object(["field": .string("pan"), "channel": .string("Inst 1"), "value": .int(3)])])],
            router: router, cache: cache, offlineSession: FakeLogic().session())
        #expect(try #require(refused.isError as Bool?))
        let read = await ProjectDispatcher.handle(command: "offline_read", params: ["path": .string(src.path)],
                                                  router: router, cache: cache)
        #expect(!(try #require(read.isError as Bool?)))
        let ok = await ProjectDispatcher.handle(
            command: "offline_edit",
            params: ["source": .string(src.path), "destination": .string(dir.appendingPathComponent("E.logicx").path),
                     "confirmed": .bool(true),
                     "edits": .array([.object(["field": .string("pan"), "channel": .string("Inst 1"), "value": .int(3)])])],
            router: router, cache: cache, offlineSession: FakeLogic().session())
        #expect(!(try #require(ok.isError as Bool?)))
    }

    // MARK: - Region placements and MIDI export

    /// A region sequence at slot 40 and a container sequence placing it with an 80-byte 0x20 entry.
    static func placedRegionBytes(notes pv: [(Int, Int)] = [(48, 67), (50, 51)], length: Int = 15360) -> [UInt8] {
        var body = record("qeSM", slot: 40, regionName("Beat A")) + record("qSvE", notes(pv))
        let entry = line([0: 0x20], u32: [4: 364_800]) + line([7: 0x89], u32: [0: 656, 12: length])
            + line([7: 0x89], u32: [0: 40]) + line([7: 0x89]) + line([7: 0x89])
        body += record("qeSM", slot: 44, regionName("Song")) + record("qSvE", entry + end)
        var head = [UInt8](repeating: 0, count: 24)
        head.replaceSubrange(0..<4, with: LogicProjectData.signature)
        head[4] = 0xD2; head[5] = 0x09
        LogicProjectData.put32(&head, 0x10, body.count)
        return head + body
    }

    @Test("a region lists its slot and where a container places it")
    func placements() throws {
        let d = try LogicProjectData(bytes: Self.placedRegionBytes())
        let r = try d.region("Beat A")
        #expect(r.slot == 40)
        #expect(d.placements(ofSlot: 40) == [.init(container: "Song", entryTick: 364_800, length: 15360, trackObject: 656)])
        let open = try LogicProjectData(bytes: Self.placedRegionBytes(length: 0x3FFF_FFFF))
        #expect(open.placements(ofSlot: 40).first?.length == nil)
        #expect(d.placements(ofSlot: 44).isEmpty)
    }

    @Test("MIDI export writes the region's notes from its start and reads them back")
    func midiExport() throws {
        let (dir, scratch) = try Self.tempDir()
        defer { scratch.remove() }
        let src = try Self.makeProject(in: dir, bytes: Self.placedRegionBytes())
        let mid = dir.appendingPathComponent("A.mid")
        let ok = OfflineProjectEditor.exportMIDI(source: src.path, region: "Beat A", destination: mid.path)
        #expect(ok.success)
        let notes = try SMFReader.parseDocument(Data(contentsOf: mid)).notes
        #expect(notes.map(\.startTick) == [0, 960])
        #expect(notes.map(\.pitch) == [48, 50])
        #expect(notes.map(\.velocity) == [67, 51])
        #expect(notes.map(\.durationTicks) == [480, 480])
        // An existing file is never overwritten; an unknown region writes nothing.
        #expect(!OfflineProjectEditor.exportMIDI(source: src.path, region: "Beat A", destination: mid.path).success)
        let none = dir.appendingPathComponent("N.mid")
        #expect(!OfflineProjectEditor.exportMIDI(source: src.path, region: "Nope", destination: none.path).success)
        #expect(!FileManager.default.fileExists(atPath: none.path))
    }

    @Test("MIDI export refuses ambiguous region names")
    func midiExportAmbiguous() throws {
        let (dir, scratch) = try Self.tempDir()
        defer { scratch.remove() }
        let src = try Self.makeProject(in: dir, bytes: Self.projectBytes(regions: ["Same", "Same"]))
        let out = OfflineProjectEditor.exportMIDI(source: src.path, region: "Same", destination: dir.appendingPathComponent("S.mid").path)
        #expect(!out.success)
        let hint = try #require(out.json["hint"] as? String)
        #expect(hint.contains("2 MIDI regions"))
    }

    @Test("a VLQ encodes like the SMF spec examples")
    func vlq() {
        #expect(OfflineProjectEditor.vlq(0) == [0x00])
        #expect(OfflineProjectEditor.vlq(0x7F) == [0x7F])
        #expect(OfflineProjectEditor.vlq(0x80) == [0x81, 0x00])
        #expect(OfflineProjectEditor.vlq(0x0FFF_FFFF) == [0xFF, 0xFF, 0xFF, 0x7F])
    }

    @Test("a marker Logic's Create Marker named in a Korean UI reads and renames as one name")
    func koreanDefaultMarkerName() throws {
        // The tail Logic 13 wrote (measured): \uc0 then one \uN per UTF-16 unit, then " ##".
        let raw = Array("{\\rtf1\\ansi\\ansicpg949\\cocoartf2868\n\\pard\\pardirnatural\\partightenfactor0\n\n\\f0\\fs24 \\cf2 \\uc0\\u47560 \\u52964  ##}".utf8)
        #expect(LogicProjectData.rtfPlainText(raw) == "\u{B9C8}\u{CEE4} ##")
        #expect(LogicProjectData.hasParagraph(raw))
        let range = try #require(LogicProjectData.rtfText(raw)?.range)
        #expect(String(decoding: raw[..<range.lowerBound], as: UTF8.self).hasSuffix("\\cf2 \\uc0"))
    }

    // MARK: - Blind review findings (each test failed before its fix)

    @Test("an integer too large for the file is refused, never trapped")
    func hugeIntegersRefused() {
        for (field, extra) in [("pan", ["channel": "Inst 1"]), ("transpose", ["region": "Beat A"]),
                               ("velocity", ["region": "Beat A"]), ("marker_tick", ["marker": "#1"])] {
            var e: [String: Any] = ["field": field, "value": 1e20]
            for (k, v) in extra { e[k] = v }
            #expect(throws: (any Error).self) {
                try OfflineProjectEditor.parse(["source": "/a.logicx", "destination": "/b.logicx", "edits": [e]])
            }
        }
    }

    @Test("a marker tick past 32 bits is refused, and expectations hold the requested value")
    func markerTickBounds() throws {
        var d = try LogicProjectData(bytes: Self.projectBytes())
        // 2^32 + 80640 would wrap to 80640, between Chorus's neighbours.
        #expect(throws: LogicProjectData.Failure.self) { try d.moveMarker("Chorus", toTick: (1 << 32) + 80640) }
        let original = try LogicProjectData(bytes: Self.projectBytes())
        let want = try OfflineProjectEditor.requested([.markerMove(marker: "Chorus", tick: 80640)], from: original)
        #expect(want.values == ["marker_tick:#2": "80640"])
        #expect(want.touched == ["markers"])
    }

    /// A paragraph RTF as Logic writes it, with `text` as its visible text.
    static func rtf(_ text: String, codePage: Int = 1252) -> [UInt8] {
        Array("{\\rtf1\\ansi\\ansicpg\(codePage)\\cocoartf2822\n{\\fonttbl\\f0\\fswiss\\fcharset0 Helvetica;}\n{\\colortbl;\\red255\\green255\\blue255;}\n\\pard\\pardirnatural\\partightenfactor0\n\n\\f0\\fs24 \\cf0 \(text)}".utf8)
    }

    @Test("RTF names decode cp1252 bytes and escapes; formatting inside a name is refused")
    func rtfEscapes() throws {
        #expect(LogicProjectData.rtfPlainText(Self.rtf("Caf\\'e9 Intro")) == "Café Intro")
        #expect(LogicProjectData.rtfPlainText(Self.rtf("a\\{b\\}c\\\\d")) == "a{b}c\\d")
        #expect(LogicProjectData.rtfPlainText(Self.rtf("\\uc0\\u8211 x")) == "\u{2013}x")
        #expect(LogicProjectData.rtfPlainText(Self.rtf("\\u8211 ?x")) == "\u{2013}x")       // \uc1 default: one fallback char
        #expect(LogicProjectData.rtfText(Self.rtf("Caf \\b Intro")) == nil)                 // bold mid-name
        #expect(LogicProjectData.rtfText(Self.rtf("Caf\\'e9", codePage: 949)) == nil)       // code page not decoded
        let range = try #require(LogicProjectData.rtfText(Self.rtf("Caf\\'e9 Intro"))?.range)
        #expect(String(decoding: Self.rtf("Caf\\'e9 Intro")[..<range.lowerBound], as: UTF8.self).hasSuffix("\\cf0 "))
    }

    @Test("a non-ASCII rename reads back whole, and a formatted name is refused")
    func rtfRenameNonASCII() throws {
        var d = try LogicProjectData(bytes: Self.projectBytes())
        try d.renameMarker("Chorus", to: "Café – Intro {1}")
        #expect(try d.marker("#2").name == "Café – Intro {1}")
        let rec = try #require(d.textRecord(slot: 24))
        #expect(String(decoding: d.bytes[rec.payload..<rec.end], as: UTF8.self).contains("\\cf0 \\uc0 Caf\\u233 "))
        #expect(LogicProjectData.rtfEncode("a\u{1}") == nil)
    }

    @Test("Logic changing a field the edit did not touch fails verification")
    func collateralChangeFails() async throws {
        let (dir, scratch) = try Self.tempDir()
        defer { scratch.remove() }
        let src = try Self.makeProject(in: dir)
        let logic = FakeLogic()
        logic.resave = { bytes in   // the edited pan holds, but Logic mutes another channel
            var d = try! LogicProjectData(bytes: bytes)
            try! d.setMute("Audio 2", true)
            return d.bytes
        }
        let out = await OfflineProjectEditor.run(request(src, dir.appendingPathComponent("E.logicx"),
                                                         [.pan(channel: "Inst 1", value: -20)]), session: logic.session())
        #expect(!out.success)
        let hint = try #require(out.json["hint"] as? String)
        #expect(hint.contains("ch:Audio 2#0"))
    }

    @Test("a marker whose name record is not its alone is neither renamed nor deleted")
    func sharedNameRecordRefused() throws {
        var bytes = Self.projectBytes()
        var d = try LogicProjectData(bytes: bytes)
        // Point marker #3 (Outro, slot 28) at Chorus's slot 24.
        let outro = try d.marker("#3")
        let seq = try #require(d.sequences().first { s in d.events(of: s.events).contains { $0.head == outro.head } })
        let track = d.events(of: seq.events)
        let line = try #require(track.first { $0.head == outro.head }?.lines.first)
        LogicProjectData.put32(&bytes, line, 24)
        d = try LogicProjectData(bytes: bytes)
        #expect(throws: LogicProjectData.Failure.self) { try d.deleteMarker("#2") }
        #expect(throws: LogicProjectData.Failure.self) { try d.renameMarker("#3", to: "X") }
    }

    @Test("a zero-length note exports with its off after its on")
    func zeroLengthNoteExport() throws {
        let (dir, scratch) = try Self.tempDir()
        defer { scratch.remove() }
        var bytes = Self.placedRegionBytes()
        let d = try LogicProjectData(bytes: bytes)
        let first = try #require(d.region("Beat A").notes.first)
        let seq = try #require(d.sequences().first)
        let off = try #require(d.events(of: seq.events).first { $0.head == first.at }?.lines.first)
        LogicProjectData.put32(&bytes, off + 12, 0)
        let src = try Self.makeProject(in: dir, bytes: bytes)
        let mid = dir.appendingPathComponent("Z.mid")
        let out = OfflineProjectEditor.exportMIDI(source: src.path, region: "Beat A", destination: mid.path)
        #expect(out.success)
        #expect(try SMFReader.parseDocument(Data(contentsOf: mid)).notes.map(\.durationTicks) == [0, 480])
    }

    @Test("a failed write after the destination copy reports write_attempted")
    func writeAttemptedAfterCopy() async throws {
        let (dir, scratch) = try Self.tempDir()
        defer { scratch.remove() }
        let src = try Self.makeProject(in: dir)
        let alt = src.appendingPathComponent("Alternatives/000")
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: alt.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: alt.path) }
        let dst = dir.appendingPathComponent("E.logicx")
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dst.appendingPathComponent("Alternatives/000").path) }
        let out = await OfflineProjectEditor.run(request(src, dst, [.pan(channel: "Inst 1", value: 3)]), session: FakeLogic().session())
        #expect(!out.success)
        #expect(out.json["error"] as? String == "ax_write_failed")
        #expect(try #require(out.json["write_attempted"] as? Bool))
    }

    @Test("an owned project restored from its backup stays the editor's own")
    func restoreKeepsOwnership() async throws {
        let (dir, scratch) = try Self.tempDir()
        defer { scratch.remove() }
        let src = try Self.makeProject(in: dir)
        let logic = FakeLogic()
        OfflineProjectEditor.recordOwned(src, ledger: logic.ledger)
        logic.resave = { bytes in var d = try! LogicProjectData(bytes: bytes); try! d.setMute("Audio 2", false); return d.bytes }
        // Creation times are whole seconds: make sure the restored bundle gets a different one.
        try await Task.sleep(nanoseconds: 1_100_000_000)
        let out = await OfflineProjectEditor.run(request(src, nil, [.mute(channel: "Audio 2", on: true)]), session: logic.session())
        #expect(try #require(out.json["restored_from_backup"] as? Bool))
        #expect(try #require(out.json["ownership_kept"] as? Bool))
        #expect(OfflineProjectEditor.isOwned(src, ledger: logic.ledger))
        // A second owned edit of the restored project is accepted and verified.
        logic.resave = { $0 }
        let again = await OfflineProjectEditor.run(request(src, nil, [.mute(channel: "Audio 2", on: true)]), session: logic.session())
        #expect(again.success, "\(again.json["hint"] ?? "")")
    }

    @Test("markers are tracked by record across a request: move then delete an earlier one, rename then delete")
    func markerIdentityAcrossOps() async throws {
        let (dir, scratch) = try Self.tempDir()
        defer { scratch.remove() }
        let src = try Self.makeProject(in: dir)
        // Move Outro (#3), then delete Intro (#1): Outro becomes #2.
        let a = await OfflineProjectEditor.run(request(src, dir.appendingPathComponent("A.logicx"), [
            .markerMove(marker: "Outro", tick: 120000), .markerDelete(marker: "Intro"),
        ]), session: FakeLogic().session())
        #expect(a.success, "\(a.json["hint"] ?? "")")
        // Rename Chorus, then delete Intro: the renamed marker is read at its new place.
        let b = await OfflineProjectEditor.run(request(src, dir.appendingPathComponent("B.logicx"), [
            .markerRename(marker: "Chorus", name: "Hook"), .markerDelete(marker: "Intro"),
        ]), session: FakeLogic().session())
        #expect(b.success, "\(b.json["hint"] ?? "")")
        let want = try OfflineProjectEditor.requested([.markerMove(marker: "Outro", tick: 120000), .markerDelete(marker: "Intro")],
                                                      from: try LogicProjectData(bytes: Self.projectBytes()))
        #expect(want.values == ["marker_tick:#2": "120000", "marker_count": "3"])
    }

    @Test("an ASCII name starting with a digit after Logic's \\uc0 gets a delimiter")
    func digitAfterUC0() throws {
        let raw = Array("{\\rtf1\\ansi\\ansicpg949\\cocoartf2868\n\\pard\\pardirnatural\\partightenfactor0\n\n\\f0\\fs24 \\cf2 \\uc0\\u47560 \\u52964  ##}".utf8)
        var head = [UInt8](repeating: 0, count: 98)
        LogicProjectData.put32(&head, 0, 98 + raw.count + 1)
        LogicProjectData.put32(&head, 20, 98 + raw.count + 1)
        var d = try LogicProjectData(bytes: Self.projectBytes())
        let r = try #require(d.textRecord(slot: 24))
        d = try d.replacingPayload(of: r, with: head + raw + [0])
        try d.renameMarker("#2", to: "2nd")
        #expect(try d.marker("#2").name == "2nd")
        let rec = try #require(d.textRecord(slot: 24))
        #expect(String(decoding: d.bytes[rec.payload..<rec.end], as: UTF8.self).contains("\\uc0 2nd}"))
    }
}

extension Issue1906OfflineEditorTests {
    @Test func linkedAlternativeCannotRedirectCopy() async throws {
        let (dir, scratch) = try Self.tempDir()
        defer { scratch.remove() }
        let source = try Self.makeProject(in: dir)
        let alt = source.appendingPathComponent("Alternatives/000")
        let original = dir.appendingPathComponent("Original")
        try FileManager.default.moveItem(at: alt, to: original)
        try FileManager.default.createSymbolicLink(at: alt, withDestinationURL: original)
        let target = dir.appendingPathComponent("Copy.logicx")
        let logic = FakeLogic()
        let result = await OfflineProjectEditor.run(request(source, target, [.tempo(bpm: 135)]), session: logic.session())
        #expect(!result.success)
        #expect(logic.log.isEmpty)
        #expect(try Data(contentsOf: original.appendingPathComponent("ProjectData")) == Data(Self.projectBytes()))
        #expect(!FileManager.default.fileExists(atPath: target.path))
    }

    @Test func ownedReplacementDuringInventoryIsNeverEdited() async throws {
        let (dir, scratch) = try Self.tempDir()
        defer { scratch.remove() }
        let source = try Self.makeProject(in: dir)
        let logic = FakeLogic()
        #expect(OfflineProjectEditor.recordOwned(source, ledger: logic.ledger))
        var session = logic.session()
        session.openDocuments = {
            do {
                try FileManager.default.moveItem(at: source, to: dir.appendingPathComponent("Prior.logicx"))
                _ = try Self.makeProject(in: dir)
                return []
            } catch { return nil }
        }
        let result = await OfflineProjectEditor.run(request(source, nil, [.tempo(bpm: 135)]), session: session)
        #expect(!result.success)
        #expect(logic.log.isEmpty)
        #expect(try OfflineProjectEditor.load(source).bytes == Self.projectBytes())
        #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path).count == 2)
    }

    @Test func conflictingSecondImportLeavesOwnedMediaAlone() async throws {
        typealias Audio = Issue1906OfflineRegionsTests
        let (dir, scratch) = try Self.tempDir()
        defer { scratch.remove() }
        let source = try Self.makeProject(in: dir, bytes: Audio.audioProjectBytes())
        let media = source.appendingPathComponent("Media/Audio Files")
        try FileManager.default.createDirectory(at: media, withIntermediateDirectories: true)
        try Data([42]).write(to: media.appendingPathComponent("Two.wav"))
        let logic = FakeLogic()
        #expect(OfflineProjectEditor.recordOwned(source, ledger: logic.ledger))
        let edits = try ["One.wav", "Two.wav"].enumerated().map { i, name -> [String: Any] in
            let wav = dir.appendingPathComponent(name)
            try Data(Audio.wav()).write(to: wav)
            return ["field":"import_wav", "region":"#1", "tick":80000 + i * 4000, "value":wav.path]
        }
        let req = try OfflineProjectEditor.parse(["source":source.path, "owned":true, "edits":edits])
        let result = await OfflineProjectEditor.run(req, session: logic.session())
        #expect(!result.success)
        #expect(try FileManager.default.contentsOfDirectory(atPath: media.path) == ["Two.wav"])
        #expect(try Data(contentsOf: media.appendingPathComponent("Two.wav")) == Data([42]))
        let attempted = try #require(result.json["write_attempted"] as? Bool)
        #expect(!attempted)
        #expect(result.json["backup"] == nil)
        #expect(logic.log.isEmpty)
    }

    @Test func minimumSignedIntegerIsRefused() {
        #expect(throws: LogicProjectData.Failure.self) {
            _ = try OfflineProjectEditor.parse(["source":"/tmp/A.logicx", "owned":true,
                "edits":[["field":"track_color", "channel":"Audio 1", "value":Int.min]]])
        }
        #expect(throws: LogicProjectData.Failure.self) {
            _ = try TimelineEdit.parse(field: "flex_move", ["region":"#1", "note":1, "by_ticks":Int.min])
        }
    }
}

extension Issue1906OfflineEditorTests {
    @Test func failedOwnedCommitRemovesNewWAVAndReportsBackup() async throws {
        typealias Audio = Issue1906OfflineRegionsTests
        let (dir, scratch) = try Self.tempDir()
        defer { scratch.remove() }
        let source = try Self.makeProject(in: dir, bytes: Audio.audioProjectBytes())
        let logic = FakeLogic()
        #expect(OfflineProjectEditor.recordOwned(source, ledger: logic.ledger))
        let wav = dir.appendingPathComponent("New.wav")
        try Data(Audio.wav()).write(to: wav)
        let req = try OfflineProjectEditor.parse(["source":source.path, "owned":true, "edits":[
            ["field":"import_wav", "region":"#1", "tick":80000, "value":wav.path] as [String: Any]]])
        let alt = source.appendingPathComponent("Alternatives/000")
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: alt.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: alt.path) }
        let result = await OfflineProjectEditor.run(req, session: logic.session())
        #expect(!result.success)
        let attempted = try #require(result.json["write_attempted"] as? Bool)
        #expect(attempted)
        let backup = try #require(result.json["backup"] as? String)
        #expect(FileManager.default.fileExists(atPath: backup))
        #expect(!FileManager.default.fileExists(atPath: source.appendingPathComponent("Media").path))
        #expect(result.json["media_residuals"] == nil)
        #expect(logic.log.isEmpty)
    }
}

extension Issue1906OfflineEditorTests {
    @Test(arguments: [false, true])
    func ownedRecoveryPreservesInterveningWork(media: Bool) async throws {
        let (dir, scratch) = try Self.tempDir()
        defer { scratch.remove() }
        let (src, logic) = try ownedProject(in: dir)
        let file = try (media ? src.appendingPathComponent("Media/Take.wav") : OfflineProjectEditor.projectDataURL(src))
        if media {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data([1, 2]).write(to: file)
        }
        let changed = media ? Data([3, 4]) : Data(Self.projectBytes(tempos: [130]))
        // Force a verification failure in our save, then change the package after it.
        logic.resave = { _ in Self.projectBytes() }
        var session = logic.session()
        let close = session.close
        session.close = { path in
            let result = await close(path)
            try? changed.write(to: file)
            return result
        }
        let result = await OfflineProjectEditor.run(request(src, nil, [.pan(channel: "Inst 1", value: 5)]), session: session)
        #expect(!result.success)
        let restored = try #require(result.json["restored_from_backup"] as? Bool)
        #expect(!restored)
        #expect(try Data(contentsOf: file) == changed)
        let backup = try #require(result.json["backup"] as? String)
        #expect(FileManager.default.fileExists(atPath: backup))
    }

    @Test func ownedProjectChangedBeforeSaveIsPreserved() async throws {
        let (dir, scratch) = try Self.tempDir()
        defer { scratch.remove() }
        let (src, logic) = try ownedProject(in: dir)
        let file = try OfflineProjectEditor.projectDataURL(src)
        let changed = Data(Self.projectBytes(tempos: [130]))
        var session = logic.session()
        let open = session.open
        session.open = { path in
            guard await open(path) else { return false }
            try? changed.write(to: file)
            return true
        }
        let result = await OfflineProjectEditor.run(request(src, nil, [.pan(channel: "Inst 1", value: 5)]), session: session)
        #expect(!result.success)
        #expect(logic.log == ["open", "close"])
        #expect(try Data(contentsOf: file) == changed)
        let restored = try #require(result.json["restored_from_backup"] as? Bool)
        #expect(!restored)
    }

    @Test func replacementBetweenRoundsIsNeverOpened() async throws {
        let (dir, scratch) = try Self.tempDir()
        defer { scratch.remove() }
        let src = try Self.makeProject(in: dir)
        let dst = dir.appendingPathComponent("Copy.logicx")
        let logic = FakeLogic()
        var session = logic.session()
        let close = session.close
        session.close = { path in
            let result = await close(path)
            if logic.closedPaths.count == 1 {
                let prior = dir.appendingPathComponent("Prior.logicx")
                try? FileManager.default.moveItem(at: dst, to: prior)
                try? FileManager.default.copyItem(at: prior, to: dst)
            }
            return result
        }
        let result = await OfflineProjectEditor.run(request(src, dst, [.pan(channel: "Inst 1", value: 5)]), session: session)
        #expect(!result.success)
        #expect(logic.log == ["open", "save", "close"])
    }

    @Test func ownedProjectReopenedBeforeCommit() async throws {
        let (dir, scratch) = try Self.tempDir()
        defer { scratch.remove() }
        let (src, logic) = try ownedProject(in: dir)
        var session = logic.session()
        session.openDocuments = {
            if logic.open.isEmpty { logic.open = [src.path]; return [] }
            return logic.open
        }
        let result = await OfflineProjectEditor.run(request(src, nil, [.pan(channel: "Inst 1", value: 5)]), session: session)
        #expect(!result.success)
        #expect(logic.log.isEmpty)
        #expect(try OfflineProjectEditor.load(src).bytes == Self.projectBytes())
    }

    @Test func wavImportUsesPlannedRecording() async throws {
        typealias Audio = Issue1906OfflineRegionsTests
        let (dir, scratch) = try Self.tempDir()
        defer { scratch.remove() }
        let src = try Self.makeProject(in: dir, bytes: Audio.audioProjectBytes())
        let dst = dir.appendingPathComponent("Copy.logicx")
        let wav = dir.appendingPathComponent("Take.wav")
        let planned = Data(Audio.wav(frames: 100))
        try planned.write(to: wav)
        let req = try OfflineProjectEditor.parse(["source":src.path, "destination":dst.path, "edits":[
            ["field":"import_wav", "region":"#1", "tick":80000, "value":wav.path] as [String: Any]]])
        try Data(Audio.wav(frames: 200)).write(to: wav)
        let result = await OfflineProjectEditor.run(req, session: FakeLogic().session())
        #expect(result.success)
        #expect(try Data(contentsOf: dst.appendingPathComponent("Media/Audio Files/Take.wav")) == planned)
    }
}
