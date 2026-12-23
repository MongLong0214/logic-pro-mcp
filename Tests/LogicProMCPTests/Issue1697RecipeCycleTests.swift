import Foundation
import Testing
@testable import LogicProMCP

/// The gate's runner of a recipe row, driven against a server double with four tracks and one region on the last.
/// The duties the older history cycle had are the runner's now: act on the region's own track, never lose a slow or
/// lost reply, undo what it prepared, and credit nothing when what came back is not what was there.
@Suite("#1697 the gate runs a recipe row", .serialized)
struct Issue1697RecipeCycleTests {
    /// Every call the double got is one line of `calls`; `fault` names what goes wrong.
    private static let server = #"""
    #!/usr/bin/python3
    import json, os, sys, time
    here = os.path.dirname(os.path.abspath(__file__))
    fault = open(here + "/fault").read().strip()
    tracks, region = ["A", "B", "C", "D"], dict(name="Take", trackIndex=3, startBar=1, endBar=2, rawHelp="1 to 2")
    regions, past, future, seen = [dict(region)], [], [], []
    trace = "lpmcp_00000000-0000-0000-0000-00000000000%d"
    def text(value, bad=False):
        return {"content": [{"type": "text", "text": value if isinstance(value, str) else json.dumps(value)}], **({"isError": True} if bad else {})}
    health = {"logic_pro_running": True, "logic_pro_version": "13.0", "logic_pro_bundle_id": "com.apple.logic10", "logic_pro_variant": "desktop",
              "logic_pro_ui_locale": "en-US", "process_metadata_resolved": True, "logic_pro_variants": [
                  {"variant": "desktop", "bundle_id": "com.apple.logic10", "installed": True, "running": True},
                  {"variant": "creator_studio", "bundle_id": "com.apple.mobilelogic", "installed": False, "running": False}]}
    done = {"state": "A", "success": True, "verified": True, "write_attempted": True}
    refused = {"state": "C", "error": "invalid_params", "write_attempted": False}
    def tool(command, params):
        global regions
        if "__adr001b_no_write_probe" in params: return text(refused, True)
        if command == "health": return text(health)
        if command == "saga_execute": return text(refused, True)
        if command == "rename": return text(refused, True)
        if command == "list_recent_traces":
            seen.append(1)
            return text({"traces": [{"trace_id": trace % n, "operation_id": "system.saga_execute", "phase_count": 3, "readback_state": "C"} for n in range(min(len(seen), 2), 0, -1)]})
        if command == "get_trace":
            return text({"trace_id": params["trace_id"], "operation_id": "system.saga_execute", "events": [{"phase": p} for p in ("request.received", "verification.completed", "result.emitted")]})
        if command == "get_regions": return text({"regions": regions, "complete": True})
        if command == "refresh_cache": return text("State refresh completed via AX fallback poller.")
        with open(here + "/calls", "a") as log: log.write(command + " " + json.dumps(params) + "\n")
        if command == "delete":
            past.append(regions); future.clear(); regions = []
            if fault == "slow_preparation": time.sleep(1.5)
            if fault == "lost_preparation_reply": return text({"state": "C", "error": "operation_timeout", "success": False, "write_attempted": True}, True)
        elif command == "undo":
            if past: future.append(regions); regions = past.pop()
            if regions and fault == "other_track_after_restore" and len([c for c in open(here + "/calls") if c.startswith("undo")]) > 1:
                regions = [dict(region, trackIndex=0)]
        elif command == "redo":
            if fault != "redo_does_nothing": past.append(regions); regions = future.pop()
        return text(done)
    for line in sys.stdin:
        request = json.loads(line)
        if "id" not in request: continue
        method, params = request["method"], request.get("params", {})
        if method == "initialize": result = {"protocolVersion": "2025-11-25", "serverInfo": {"name": "double", "version": "1"}}
        elif method == "resources/read":
            uri = params["uri"]
            body = {"schema_version": 1, "generated_at": "1970-01-01T00:00:00Z", "operation_count": 0, "operations": []} if uri.endswith("operations") else {
                "source": "ax_live", "cache_age_sec": 0, "readable": True, "data": [{"id": i, "name": n, "track_ref": "trk_" + n, "isSelected": i == 0} for i, n in enumerate(tracks)]}
            result = {"contents": [{"uri": uri, "text": json.dumps(body)}]}
        else: result = tool(params["arguments"]["command"], params["arguments"].get("params", {}))
        print(json.dumps({"jsonrpc": "2.0", "id": request["id"], "result": result}), flush=True)
    """#

    private struct Outcome {
        let result: QualificationOperationResult
        let calls: [String]
        let regionSelections: [String]
    }

    private final class Selections: @unchecked Sendable {
        private let lock = NSLock()
        private var kept: [String] = []
        func add(_ which: String) { lock.withLock { kept.append(which) } }
        var all: [String] { lock.withLock { kept } }
    }

    private func drive(_ operation: OperationID, fault: String = "none", requestTimeout: TimeInterval = 3) throws -> Outcome {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("lpm-recipe-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let server = folder.appendingPathComponent("server.py")
        try Data(Self.server.utf8).write(to: server)
        try Data(fault.utf8).write(to: folder.appendingPathComponent("fault"))
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: server.path)
        let spec = try #require(OperationRegistry.specs.first { $0.id == operation }), selections = Selections()
        let drive = try QualificationTransport(
            uiObserver: unchangedUIForTests, regionSelector: { selections.add($0); return nil },
            handshakeTimeout: 20, requestTimeout: requestTimeout, shutdownGrace: 5, cleanupSleep: { _ in }, uiSettleSleep: { _ in }
        ).drive(.init(executableURL: server, environment: [:], expectedOperationCount: 0, operations: [spec]))
        let calls = (try? String(contentsOf: folder.appendingPathComponent("calls"), encoding: .utf8)) ?? ""
        return Outcome(result: try #require(drive.operationResults[operation.rawValue]),
                       calls: calls.split(separator: "\n").map(String.init), regionSelections: selections.all)
    }

    @Test("redo is credited when the region went, came back by undo and is the same again; the region's own track is the one selected")
    func redo() throws {
        let outcome = try drive(.editRedo)
        #expect(outcome.result.status == .passed, "\(outcome.result.mutationRestoreRefusal ?? "")")
        let record = try #require(outcome.result.mutationRestore)
        #expect(record.verifiedCycleShape)
        #expect(outcome.calls.map { $0.split(separator: " ")[0] } == ["select", "delete", "undo", "redo", "undo"])
        #expect(outcome.calls.first == #"select {"index": 3}"#, "the track of the region, not the selected row 0")
        #expect(outcome.regionSelections == ["first"])
    }

    @Test("a preparing call has its own operation's time, not the short general one")
    func slowPreparation() throws {
        #expect(try drive(.editRedo, fault: "slow_preparation", requestTimeout: 1).result.status == .passed)
    }

    @Test("a preparation whose reply was lost is undone, and nothing is credited")
    func lostReply() throws {
        let outcome = try drive(.editRedo, fault: "lost_preparation_reply")
        #expect(outcome.result.mutationRestore == nil && outcome.result.status == .notQualified)
        #expect(outcome.calls.map { $0.split(separator: " ")[0] } == ["select", "delete", "undo"])
    }

    @Test("a region that comes back on another track is not the same one: no credit, and the cause is named")
    func otherTrack() throws {
        let outcome = try drive(.editRedo, fault: "other_track_after_restore")
        #expect(outcome.result.mutationRestore == nil && outcome.result.status == .notQualified)
        let refusal = try #require(outcome.result.mutationRestoreRefusal)
        #expect(refusal.contains("restore_readback"), "\(refusal)")
    }

    @Test("a redo that changed nothing is not credited")
    func nothingHappened() throws {
        let outcome = try drive(.editRedo, fault: "redo_does_nothing")
        #expect(outcome.result.mutationRestore == nil)
        let refusal = try #require(outcome.result.mutationRestoreRefusal)
        #expect(refusal.contains("did not move as expected"), "\(refusal)")
    }

    /// Undo's own row takes nothing back, so the gate leaves it to the script that runs it on the same binary.
    @Test("undo is the script's row, not the gate's")
    func undoIsTheScripts() {
        #expect(QualificationRecipes.gateRow(for: .editUndo) == nil && QualificationRecipes.provedByRunner(.editUndo))
        #expect(QualificationRecipes.gateRow(for: .editRedo) != nil)
    }
}
