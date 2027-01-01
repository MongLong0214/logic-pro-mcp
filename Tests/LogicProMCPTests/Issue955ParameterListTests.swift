import Foundation
import MCP
import Testing
@testable import LogicProMCP

/// Logic's plug-in pages: sixteen parameters a page, the last page clamped, a value never repeated, an empty
/// insert slot that blanks the page, and controls that round to their steps.
private actor PluginPagesSurface: OSCSurfaceLink {
    struct Parameter: Sendable {
        let name: String
        let texts: [String]
        var hiddenInTypes: Set<Int> = []
    }

    let tracks: [String]
    let insert: String
    let parameters: [Parameter]
    private(set) var selected: Int
    private(set) var focused = 0
    private(set) var page = 1
    private(set) var moves: [String] = []
    private var shown = 1
    private var steps: [[Int]]
    private(set) var writes: [String] = []
    private(set) var controls: [Double] = []
    /// Logic answers the next write to this parameter with this step instead.
    private var stuck: [String: Int] = [:]
    /// Written to right after the n-th write, as a user would.
    private var intruder: (after: Int, name: String, step: Int)?
    private var switchProject = false
    func changeProjectOnWrite() { switchProject = true }
    private var movePageOnFocus: Bool?
    func driftAfterSlotRead(movePage: Bool) { movePageOnFocus = movePage }
    private var editAfterWalk = false
    func editBeforeRecovery() { editAfterWalk = true }
    func project() -> String {
        if editAfterWalk && writes.count == 1 && page == 2 {
            editAfterWalk = false
            turn("P7", to: 3)
        }
        if let movePage = movePageOnFocus, moves.last == "/3/page-", page == 1 {
            movePageOnFocus = nil
            if movePage { page = 2; push() } else { turn("P3", to: 8) }
        }
        return switchProject && !writes.isEmpty ? "/tmp/other.logicx" : listProject
    }
    private var waitForStop: OSCChannel?
    func pauseFirstWriteUntilCancelled(_ channel: OSCChannel) { waitForStop = channel }
    private var stopAfterWrite: OSCChannel?
    func cancelAfterWrite(_ channel: OSCChannel) { stopAfterWrite = channel }
    private var echoOnly: String?
    func echoWithoutHolding(_ name: String) { echoOnly = name }
    private var silentAfter: Int?
    private var mute = false
    private var unreadOnSecond: String?
    func dropDisplayOnSecondPage(_ name: String) { unreadOnSecond = name }
    private var dropPage = false
    private var dropReturn = false
    func loseReturnFromBoundary() { dropReturn = true }
    private var ignoredSteps = 0
    private var overlapEdit: Int?
    private var silentEdit = false
    func dropAdvance() { dropPage = true }
    func ignoreNextStep() { ignoredSteps = 1 }
    /// Logic sends the name of an insert slot only when it changes: an empty slot may never have been sent.
    private var reportedSlots = 12
    func reportOnlySlots(_ count: Int) { reportedSlots = count }
    func editOverlap(at index: Int = 5) { overlapEdit = index }
    func editAfterRead() { silentEdit = true }
    func resumeFeedback() { mute = false; muteAt = nil }
    private var muteAt: Int?
    func silenceAfterEcho(_ count: Int) { muteAt = count }
    func stopFeedback() { mute = true }
    /// Logic in front with the plug-in window closed: a write is taken and not answered until an insert press opens it.
    private var windowClosed = false
    private var silenceNextWrite = false
    func withholdNextEcho() { silenceNextWrite = true }
    func closeWindow() { windowClosed = true }
    /// Logic on a new connection: the last step it got for each parameter counts as 0, and the same step again is dropped.
    private var received: [String: Int]?
    private var reportDroppedEdit = false
    func connectNew(reportEdit: Bool = false) { received = [:]; reportDroppedEdit = reportEdit }
    private var lastSent: [String: [OSCArgument]] = [:]
    private var cache: [String: OSCEcho] = [:]
    private var seq: UInt64 = 0
    private var clock = 0

    init(tracks: [String] = ["Bass", "Keys"], selected: Int = 0, insert: String, parameters: [Parameter], steps: [Int]? = nil) {
        self.tracks = tracks
        self.selected = selected
        self.insert = insert
        self.parameters = parameters
        self.steps = Array(repeating: steps ?? parameters.map { $0.texts.count / 2 }, count: tracks.count)
    }

    func headerNames() -> [Int: String] { Dictionary(uniqueKeysWithValues: tracks.enumerated().map { ($0, $1) }) }
    func text(_ name: String, track: Int = 0) -> String? {
        parameters.firstIndex { $0.name == name }.map { parameters[$0].texts[steps[track][$0]] }
    }
    func turn(_ name: String, to step: Int, track: Int = 0) {
        guard let index = parameters.firstIndex(where: { $0.name == name }) else { return }
        steps[track][index] = step
        push()
    }
    func makeStuck(_ name: String, at step: Int?) { stuck[name] = step }
    func intrude(after writes: Int, _ name: String, _ step: Int) { intruder = (writes, name, step) }
    func fallSilent(after writes: Int) { silentAfter = writes }
    func forgetWrites() { writes = []; controls = [] }

    /// Logic cuts a long name in the slot and writes it in full for the focused plug-in.
    private var fullName: String?
    private var otherInserts: [Int: String] = [:]
    private var markedSlot: Int?
    func showFocused(_ name: String, others: [Int: String] = [:], marked: Int? = nil) {
        fullName = name; otherInserts = others; markedSlot = marked
        push()
    }

    private var firstOnPage: Int { max(0, min((page - 1) * 16, parameters.count - 16)) }
    private var pageCount: Int { max(1, (parameters.count + 15) / 16) }
    private func visible(_ index: Int) -> Bool { !parameters[index].hiddenInTypes.contains(steps[selected][0]) }

    private func emit(_ address: String, _ argument: OSCArgument) {
        guard lastSent[address] != [argument] else { return }
        lastSent[address] = [argument]
        seq += 1
        cache[address] = OSCEcho(sequence: seq, arguments: [argument])
    }

    private func push() {
        guard shown == 3 else { return }
        emit("/3/trackname", .string(tracks[selected]))
        emit("/3/track#", .string(String(selected + 1)))
        for slot in 1...reportedSlots { emit("/3/insertname\(slot)", .string(slot == 1 ? insert : otherInserts[slot] ?? "")) }
        emit("/3/pluginname", .string(focused == 0 ? fullName ?? insert + " (s/s)" : ""))
        for slot in 0..<12 { emit("/3/mInsertEdit/\(12 - slot)/1", .float(slot == markedSlot ?? focused ? 1 : 0)) }
        emit("/3/page#", .string(String(page)))
        for slot in 1...16 {
            let index = firstOnPage + slot - 1
            let on = focused == 0 && index < parameters.count && visible(index)
            let last = on ? parameters[index].texts.count - 1 : 1
            emit("/3/par\(slot)", .float(on ? Float(steps[selected][index]) / Float(last) : 0))
            emit("/3/parname\(slot)", .string(on ? parameters[index].name : ""))
            if on && page == 2 && parameters[index].name == unreadOnSecond { continue }
            emit("/3/value\(slot)", .string(on ? parameters[index].texts[steps[selected][index]] : ""))
        }
    }

    func start() async throws {}
    func stop() async {}
    func isConnected() async -> Bool { true }
    func sequence() async -> UInt64 { seq }
    func latest(_ address: String) async -> OSCEcho? { cache[address] }
    func pause(milliseconds: Int) async { clock += milliseconds; await Task.yield() }
    func milliseconds() async -> Int { clock }

    func send(_ address: String, _ arguments: [OSCArgument]) async -> Bool {
        if mute { return true }
        if let silentAfter, writes.count > silentAfter || (writes.count == silentAfter && address.hasPrefix("/3/par")) {
            if writes.count == silentAfter { writes.append("lost") }
            return true
        }
        if address.hasPrefix("/3/par"), let slot = Int(address.dropFirst(6)) {
            let index = firstOnPage + slot - 1
            guard index < parameters.count, focused == 0, visible(index), let value = arguments.first?.number else { return true }
            writes.append(parameters[index].name)
            controls.append(value)
            if let channel = waitForStop {
                waitForStop = nil
                let limit = ContinuousClock.now.advanced(by: .seconds(2))
                while ContinuousClock.now < limit {
                    if await channel.listStopped { break }
                    try? await Task.sleep(for: .milliseconds(1))
                }
            }
            if let channel = stopAfterWrite {
                stopAfterWrite = nil
                await channel.stopList()
            }
            let last = Double(parameters[index].texts.count - 1)
            let previous = steps[selected][index], step = Int((value * last).rounded())
            if let seen = received {
                received?[parameters[index].name] = step
                if seen[parameters[index].name, default: 0] == step {
                    // A user edit may arrive immediately or only on the next page read.
                    if let next = intruder, writes.count == next.after, next.name == parameters[index].name {
                        intruder = nil
                        steps[selected][index] = next.step
                        if reportDroppedEdit { push() }
                    }
                    return true
                }
            }
            steps[selected][index] = stuck.removeValue(forKey: parameters[index].name) ?? step
            if !windowClosed && !silenceNextWrite { push() }
            if muteAt == writes.count { mute = true }
            silenceNextWrite = false
            if echoOnly == parameters[index].name { steps[selected][index] = previous }
            if let next = intruder, writes.count == next.after { intruder = nil; turn(next.name, to: next.step, track: selected) }
            return true
        }
        if ["/3/page-", "/3/page+", "/3/track-", "/3/track+"].contains(address) { moves.append(address) }
        switch address {
        case "/1", "/2", "/3", "/4": shown = Int(address.dropFirst()) ?? shown
        case "/3/track+": selected = min(tracks.count - 1, selected + 1); focused = 0; page = 1
        case "/3/track-": selected = max(0, selected - 1); focused = 0; page = 1
        case "/3/page+":
            if dropPage { return true }
            if ignoredSteps > 0 { ignoredSteps -= 1; return true }
            if let index = overlapEdit { steps[selected][index] = 7; overlapEdit = nil }
            page = min(pageCount, page + 1)
        case "/3/page-":
            if dropReturn && page == pageCount { dropPage = true }
            page = max(1, page - 1)
        default:
            if address.hasPrefix("/3/mInsertEdit/"), let row = Int(address.split(separator: "/")[2]) { focused = 12 - row; windowClosed = false }
        }
        push()
        if silentEdit && page == 2 && focused == 0 { steps[selected][2] = 9; silentEdit = false }
        return true
    }
}

private let listProject = "/tmp/issue955-list.logicx"

private func listChannel(_ fake: PluginPagesSurface) -> OSCChannel {
    OSCChannel(link: fake, host: OSCChannel.Host(
        enabled: { true }, trackNames: { await fake.headerNames() }, boundStrip: { nil },
        frontDocumentPath: { await fake.project() }, enable: {}, pageSettleMs: 5, echoTimeoutMs: 60, quietMs: 10, latencyBoundMs: 20,
        logicInstances: { (1, "13.0") }
    ))
}

private func json(_ rows: [[String: Any]]) -> String {
    String(decoding: (try? JSONSerialization.data(withJSONObject: rows, options: [.sortedKeys])) ?? Data(), as: UTF8.self)
}

private func request(_ plugin: String, track: String = "0", name: String = "Bass", key: String? = nil,
                     changes: [[String: Any]]? = nil, compareTo: [[String: Any]]? = nil) -> [String: String] {
    var params = ["track": track, "insert": "0", "plugin": plugin, "mode": "duplicate_applyback",
                  "project_expected_path": listProject, "expected_track_name": name]
    params["idempotency_key"] = key
    params["changes"] = changes.map(json)
    params["compare_to"] = compareTo.map(json)
    return params
}

private func body(_ result: ChannelResult) -> [String: Any] {
    (try? JSONSerialization.jsonObject(with: Data(result.message.utf8))) as? [String: Any] ?? [:]
}

private func statuses(_ object: [String: Any], _ key: String = "entries") -> [String: String] {
    Dictionary(uniqueKeysWithValues: (object[key] as? [[String: Any]] ?? []).compactMap {
        guard let param = $0["param"] as? String, let status = $0["status"] as? String else { return nil }
        return (param, status)
    })
}

/// A plug-in nobody measured: twenty parameters of eleven steps, on two pages that overlap.
private let unknownPlugin = (1...20).map { PluginPagesSurface.Parameter(name: "P\($0)", texts: (0...10).map { "\($0).0 dB" }) }

@Suite("#955: all parameters of one insert, a confirmed list, and its undo")
struct Issue955ParameterListTests {
    // MARK: Read

    private func largeSurface(_ count: Int) -> PluginPagesSurface {
        let texts = (0...10).map { "\($0).0 dB" }
        return PluginPagesSurface(insert: "Phat FX", parameters: (1...count).map {
            PluginPagesSurface.Parameter(name: "P\($0)", texts: texts)
        })
    }

    @Test("#2066: a clamped fortieth page or an exact multiple of sixteen", arguments: [633, 128, 256])
    func longWalk(_ count: Int) async throws {
        let fake = largeSurface(count)
        let read = body(await listChannel(fake).execute(operation: "plugin.get_parameters_verified", params: request("Phat FX")))
        let rows = try #require(read["parameters"] as? [[String: Any]])
        #expect(rows.compactMap { $0["position"] as? Int } == Array(1...count))
        #expect(read["state"] as? String == "A")
        #expect(read["pages_read"] as? Int == (count + 15) / 16)
        #expect(read["end_proof"] as? String == (count == 633 ? "clamped_overlap" : "silent_forward_confirmed_by_round_trip"))
        #expect(await fake.page == 1)
    }

    @Test("#2066: an unanswered return does not prove the last full page")
    func missingReturn() async throws {
        let fake = largeSurface(128)
        await fake.loseReturnFromBoundary()
        let read = body(await listChannel(fake).execute(operation: "plugin.get_parameters_verified", params: request("Phat FX")))
        #expect(read["state"] as? String == "B")
        #expect(read["pages_read"] as? Int == 8)
        #expect(read["end_proof"] == nil)
        #expect(await fake.page == 1)
    }

    @Test("#2066: keep the prefix and restore page three at either stop", arguments: [false, true])
    func boundedWalk(_ shortDeadline: Bool) async throws {
        let fake = largeSurface((OSCChannel.parameterPageLimit + 1) * 16)
        _ = await fake.send("/3/page+", [])
        _ = await fake.send("/3/page+", [])
        let channel = listChannel(fake)
        let context = OperationTraceContext(deadline: ContinuousClock.now.advanced(by: .seconds(shortDeadline ? 9 : 300)))
        let result = await OperationTraceContext.$current.withValue(context) {
            await channel.execute(operation: "plugin.get_parameters_verified", params: request("Phat FX"))
        }
        let read = body(result)
        #expect(read["state"] as? String == "B")
        let complete = try #require(read["complete"] as? Bool)
        #expect(!complete)
        let pages = try #require(read["pages_read"] as? Int)
        #expect((read["parameters"] as? [[String: Any]])?.count == pages * 16)
        if shortDeadline {
            #expect(pages > 3 && pages < OSCChannel.parameterPageLimit)
            #expect(read["unread_reason"] as? String == "parameter page deadline reached")
            #expect(await fake.milliseconds() < 9000)
        } else {
            #expect(pages == OSCChannel.parameterPageLimit)
            #expect(read["unread_reason"] as? String == "parameter page limit reached")
            #expect(await fake.moves.filter { $0 == "/3/page+" }.count == pages + 1)
        }
        #expect(await fake.page == 3)
    }

    @Test("#2066: apply and undo on page twelve")
    func twelfthPage() async throws {
        let fake = largeSurface(256)
        let channel = listChannel(fake)
        let before = body(await channel.execute(operation: "plugin.get_parameters_verified", params: request("Phat FX")))
        let rows = try #require(before["parameters"] as? [[String: Any]])
        let result = body(await channel.execute(operation: "plugin.apply_parameters_verified",
            params: request("Phat FX", key: "deep", changes: [["param": "P180", "value": 0.7]])))
        #expect(result["state"] as? String == "A")
        #expect(await fake.text("P180") == "7.0 dB")
        let compared = body(await channel.execute(operation: "plugin.get_parameters_verified",
            params: request("Phat FX", compareTo: rows)))
        let comparison = try #require(compared["comparison"] as? [String: Any])
        let changed = try #require(comparison["changed"] as? [[String: Any]])
        #expect(changed.compactMap { $0["position"] as? Int } == [180])
        let inverse = body(await channel.execute(operation: "plugin.undo_parameters_verified",
            params: request("Phat FX", key: "deep")))
        #expect(inverse["state"] as? String == "A")
        #expect(await fake.text("P180") == "5.0 dB")
        #expect(await fake.writes == ["P180", "P180"])
    }

    private func longNamed(_ cut: String, _ full: String, others: [Int: String] = [:], marked: Int? = nil) async -> PluginPagesSurface {
        let fake = PluginPagesSurface(insert: cut, parameters: unknownPlugin)
        await fake.showFocused(full, others: others, marked: marked)
        return fake
    }

    // The names as Logic sent them (S-proof-2066 and S10-doctor-2066b, 1 January 2027).
    @Test("#2066: a name cut in the insert slot is the plug-in Logic names in full",
          arguments: [("Guitar Rig", "Guitar Rig 7 FX"), ("Ozone 12 Eq", "Ozone 12 Equalizer")])
    func longName(_ cut: String, _ full: String) async throws {
        let fake = await longNamed(cut, full + " (m/s)", others: [2: "Channel EQ"])
        let channel = listChannel(fake)
        let read = body(await channel.execute(operation: "plugin.get_parameters_verified", params: request(cut)))
        #expect(read["state"] as? String == "A")
        #expect((read["parameters"] as? [[String: Any]])?.count == 20)
        let identity = try #require(read["target_identity"] as? [String: Any])
        #expect(identity["plugin_id"] as? String == full)
        #expect(identity["plugin_name"] as? String == full)
        let applied = body(await channel.execute(operation: "plugin.apply_parameters_verified",
            params: request(cut, key: "long", changes: [["param": "P18", "value": 0.7]])))
        #expect(applied["state"] as? String == "A")
        #expect(await fake.text("P18") == "7.0 dB")
        let undone = body(await channel.execute(operation: "plugin.undo_parameters_verified", params: request(cut, key: "long")))
        #expect(undone["state"] as? String == "A")
        #expect((undone["target_identity"] as? [String: Any])?["plugin_id"] as? String == full)
        #expect(await fake.text("P18") == "5.0 dB")
    }

    @Test("#2066: a cut name that could stand for another plug-in is refused before anything is written", arguments: [
        ("Guitar Rig", "Guitar Rig 7 FX (m/s)", [2: "Guitar Rig"], nil),       // two inserts with one cut name
        ("Guitar Rig", "Guitar Rig 7 FX (m/s)", [2: "Guitar Rig 6"], nil),     // the cut name begins another insert's
        ("Guitar Rig", "Guitar Rig 7 FX (m/s)", [2: "*Guitar"], nil),          // another insert's begins the full one
        ("Guitar Rig", "Guitar Rig 6 Pro (m/s)", [2: "Channel EQ"], 1),        // the focus is on another insert
        ("Guitar Rig", "Guitar Amp Pro (m/s)", [:], nil),                      // not the same beginning
        ("Ozone 12", "Ozone 12 Equalizer (m/s)", [:], nil),                    // under ten characters
        ("Channel EQ", "Channel EQ Deluxe (m/s)", [:], nil),                   // a name of the built-in list is never a cut one
    ] as [(String, String, [Int: String], Int?)])
    func ambiguousCutName(_ cut: String, _ full: String, _ others: [Int: String], _ marked: Int?) async {
        let fake = await longNamed(cut, full, others: others, marked: marked)
        let result = body(await listChannel(fake).execute(operation: "plugin.apply_parameters_verified",
            params: request(cut, key: "no", changes: [["param": "P18", "value": 0.7]])))
        #expect(result["error"] as? String == "surface_not_applicable")
        #expect(await fake.writes.isEmpty)
    }

    @Test("#2066: the undo of one plug-in does not touch another whose name is cut alike")
    func undoKeepsTheFullName() async {
        let fake = await longNamed("Guitar Rig", "Guitar Rig 7 FX (m/s)")
        let channel = listChannel(fake)
        let applied = body(await channel.execute(operation: "plugin.apply_parameters_verified",
            params: request("Guitar Rig", key: "long", changes: [["param": "P18", "value": 0.7]])))
        #expect(applied["state"] as? String == "A")
        await fake.showFocused("Guitar Rig 6 FX (m/s)")
        let refused = body(await channel.execute(operation: "plugin.undo_parameters_verified", params: request("Guitar Rig", key: "long")))
        #expect(refused["error"] as? String == "stale_target_reference")
        #expect(refused["target_mismatch_fields"] as? [String] == ["plugin"])
        #expect(await fake.writes == ["P18"])
        #expect(await fake.text("P18") == "7.0 dB")
        await fake.showFocused("Guitar Rig 7 FX (m/s)")
        let undone = body(await channel.execute(operation: "plugin.undo_parameters_verified", params: request("Guitar Rig", key: "long")))
        #expect(undone["state"] as? String == "A")
    }

    @Test("An OSC read after re-enable needs fresh feedback even with a complete old cache", arguments: [false, true])
    func readAfterResume(silent: Bool) async throws {
        let fake = PluginPagesSurface(insert: "Phat FX", parameters: unknownPlugin)
        let channel = listChannel(fake)
        try await channel.start()
        #expect((await channel.healthCheck()).available)
        let initial = await channel.execute(operation: "plugin.get_parameters_verified", params: request("Phat FX"))
        #expect(body(initial)["state"] as? String == "A")
        await channel.disable()
        #expect(await channel.setUp() == .enabledPendingFeedback)
        if silent { await fake.stopFeedback() }
        let read = await channel.execute(operation: "plugin.get_parameters_verified", params: request("Phat FX"))
        #expect((body(read)["state"] as? String == "A") == !silent, "\(read.message)")
        let pending = await channel.feedbackPending
        if silent { #expect(pending) } else { #expect(!pending) }
        #expect(await fake.writes.isEmpty)
    }

    @Test("A page is refreshed over an empty slot that Logic never reported")
    func refreshOverAnUnreportedSlot() async throws {
        let fake = PluginPagesSurface(insert: "Phat FX", parameters: unknownPlugin)
        await fake.reportOnlySlots(1)
        let read = body(await listChannel(fake).execute(operation: "plugin.get_parameters_verified", params: request("Phat FX")))
        #expect(read["state"] as? String == "A", "\(read)")
        #expect(await fake.focused == 0)
    }

    /// 13.0.1 ignored one page step while it stayed in front; the page after it was never read.
    @Test("A page step that Logic ignores once is repeated, and every parameter is read")
    func ignoredPageStepIsRepeated() async throws {
        let fake = PluginPagesSurface(insert: "Phat FX", parameters: unknownPlugin)
        let channel = listChannel(fake)
        await fake.ignoreNextStep()
        let read = body(await channel.execute(operation: "plugin.get_parameters_verified", params: request("Phat FX")))
        #expect(read["state"] as? String == "A", "\(read)")
        #expect(await fake.moves.filter { $0 == "/3/page+" }.count >= 2)
    }

    @Test("A complete read does not replay a proved round trip to its original track or page")
    func avoidReplayingNavigation() async throws {
        let fake = PluginPagesSurface(insert: "Phat FX", parameters: unknownPlugin)
        let channel = listChannel(fake)
        _ = await fake.send("/3", [])
        let read = await channel.execute(operation: "plugin.get_parameters_verified", params: request("Phat FX"))
        let readNavigationRestored = try #require(body(read)["navigation_restored"] as? Bool)
        #expect(readNavigationRestored)
        #expect(await fake.selected == 0)
        #expect(await fake.moves.filter({ $0.hasPrefix("/3/track") }).count == 2)

        // Start on page two with fresh track evidence on the first page request.
        let second = PluginPagesSurface(insert: "Phat FX", parameters: unknownPlugin)
        _ = await second.send("/3/page+", [])
        let result = await listChannel(second).execute(operation: "plugin.get_parameters_verified", params: request("Phat FX"))
        let applyNavigationRestored = try #require(body(result)["navigation_restored"] as? Bool)
        #expect(applyNavigationRestored)
        #expect(await second.page == 2)
        #expect(await second.moves == ["/3/page+", "/3/page-", "/3/page+"])
    }

    @Test("every parameter is read once, in Logic's order, and the surface is handed back")
    func readAll() async throws {
        let fake = PluginPagesSurface(insert: "Phat FX", parameters: unknownPlugin)
        let object = body(await listChannel(fake).execute(operation: "plugin.get_parameters_verified", params: request("Phat FX")))
        #expect(object["state"] as? String == "A", "\(object)")
        let rows = try #require(object["parameters"] as? [[String: Any]])
        #expect(rows.compactMap { $0["param"] as? String } == unknownPlugin.map(\.name))
        #expect(rows.compactMap { $0["position"] as? Int } == Array(1...20))
        #expect(rows.allSatisfy { $0["display"] as? String == "5.0 dB" && $0["control"] as? Double == 0.5 })
        let navigationRestored = try #require(object["navigation_restored"] as? Bool)
        #expect(navigationRestored)
        #expect(await fake.writes.isEmpty)
    }

    @Test("a comparison names what changed, what is gone and what is new")
    func compare() async throws {
        let fake = PluginPagesSurface(insert: "Phat FX", parameters: unknownPlugin)
        let channel = listChannel(fake)
        var earlier = try #require(body(await channel.execute(operation: "plugin.get_parameters_verified", params: request("Phat FX")))["parameters"] as? [[String: Any]])
        await fake.turn("P18", to: 9)
        earlier.removeAll { $0["param"] as? String == "P2" }
        earlier.append(["param": "Old", "position": 21, "control": 0.1, "display": "1.0 dB"])
        let object = body(await channel.execute(operation: "plugin.get_parameters_verified", params: request("Phat FX", compareTo: earlier)))
        let comparison = try #require(object["comparison"] as? [String: Any])
        let changed = try #require(comparison["changed"] as? [[String: Any]])
        #expect(changed.count == 1)
        #expect(changed.first?["param"] as? String == "P18")
        #expect(changed.first?["before"] as? String == "5.0 dB")
        #expect(changed.first?["after"] as? String == "9.0 dB")
        #expect(comparison["missing"] as? [String] == ["Old"])
        #expect(comparison["extra"] as? [String] == ["P2"])
        #expect(comparison["same"] as? Int == 18)
        let isEqual = try #require(comparison["equal"] as? Bool)
        #expect(!isEqual)
    }

    // MARK: Apply and undo

    private let two: [[String: Any]] = [["param": "P3", "value": 0.7, "unit": "osc_control"], ["param": "P19", "value": 0.2, "unit": "osc_control"]]

    @Test("a list is written on both pages, proved row by row, and undone to the values before")
    func applyAndUndo() async throws {
        let fake = PluginPagesSurface(insert: "Phat FX", parameters: unknownPlugin)
        let channel = listChannel(fake)
        let object = body(await channel.execute(operation: "plugin.apply_parameters_verified", params: request("Phat FX", key: "a", changes: two)))
        #expect(object["state"] as? String == "A", "\(object)")
        #expect(statuses(object) == ["P3": "applied", "P19": "applied"])
        let alsoChanged = try #require(object["also_changed"] as? [Any])
        #expect(alsoChanged.isEmpty)
        #expect(await fake.text("P3") == "7.0 dB")
        #expect(await fake.text("P19") == "2.0 dB")
        let undone = body(await channel.execute(operation: "plugin.undo_parameters_verified", params: request("Phat FX", key: "a")))
        #expect(undone["state"] as? String == "A", "\(undone)")
        #expect((undone["restoration"] as? [String: Any])?["outcome"] as? String == "fully_restored")
        for parameter in unknownPlugin { #expect(await fake.text(parameter.name) == "5.0 dB", "\(parameter.name)") }
        await fake.forgetWrites()
        let again = body(await channel.execute(operation: "plugin.undo_parameters_verified", params: request("Phat FX", key: "a")))
        let wasNoOp = try #require(again["no_op"] as? Bool)
        #expect(wasNoOp)
        #expect(await fake.writes.isEmpty)
    }

    @Test func earlierListCannotReplayOrUndoOnAnIdenticalInsert() async throws {
        let fake = PluginPagesSurface(insert: "Phat FX", parameters: unknownPlugin)
        let channel = listChannel(fake)
        var params = request("Phat FX", key: "switch", changes: two)
        params["project_epoch"] = "0"
        let made = body(await channel.execute(operation: "plugin.apply_parameters_verified", params: params))
        #expect(made["state"] as? String == "A")
        await fake.forgetWrites()
        for (epoch, path) in [("1", "/Other/Same.logicx"), ("2", listProject)] {
            params["project_epoch"] = epoch
            params["project_expected_path"] = path
            let apply = body(await channel.execute(operation: "plugin.apply_parameters_verified", params: params))
            do {
                let held = apply["idempotency_conflict"] as? Bool == true
                #expect(held)
            }
            do {
                let held = apply["write_attempted"] as? Bool == false
                #expect(held)
            }
            let undo = body(await channel.execute(operation: "plugin.undo_parameters_verified", params: params))
            #expect(undo["error"] as? String == "stale_target_reference")
            let differences = path == listProject ? ["project_epoch"] : ["project_epoch", "project_expected_path"]
            #expect(undo["target_mismatch_fields"] as? [String] == differences)
            do {
                let held = undo["write_attempted"] as? Bool == false
                #expect(held)
            }
            #expect(await fake.writes.isEmpty)
        }
    }

    @Test("issued recommendations cannot change their settings, recording or approved insert")
    func issuedAdvice() throws {
        let changes: Value = .array([.object(["param": .string("attack"), "value": .int(5)])])
        let receipt = try #require(PluginsDispatcher.issueAdvice(plugin: OSCParameterTable.compressor,
            fingerprint: "sha256:source", changes: ResourceHandlers.jsonObject(changes)))
        var params: [String: Value] = ["target_ref": .string("ins_a"), "changes": changes, "idempotency_key": .string("one"),
            "recommendation": .object(receipt.mapValues { .string($0) })]
        let preview = try #require(PluginsDispatcher.parameterBatchRefusal(command: "apply_parameters_verified", params: params))
        let issued = try #require(sharedJSONObject(sharedToolText(preview))?["recommendation"] as? [String: String])
        params["recommendation"] = .object(issued.mapValues { .string($0) })
        params["confirmed"] = .bool(true)
        #expect(PluginsDispatcher.parameterBatchRefusal(command: "apply_parameters_verified", params: params) == nil)
        for key in ["target_ref", "changes", "recommendation"] {
            var other = params
            if key == "target_ref" { other[key] = .string("ins_b") }
            if key == "changes" { other[key] = .array([.object(["param": .string("attack"), "value": .int(6)])]) }
            if key == "recommendation" {
                var bad = issued
                bad["artifact_fingerprint"] = "fake"
                other[key] = .object(bad.mapValues { .string($0) })
            }
            #expect(PluginsDispatcher.parameterBatchRefusal(command: "apply_parameters_verified", params: other) != nil)
        }
    }

    @Test("the key binds recording, track index, and settings; a new session has no inverse")
    func provenance() async throws {
        let fake = PluginPagesSurface(insert: "Phat FX", parameters: unknownPlugin)
        let channel = listChannel(fake)
        var params = request("Phat FX", key: "recording", changes: two)
        let receipt = try #require(PluginsDispatcher.issueAdvice(plugin: "Phat FX", fingerprint: "sha256:first",
                                                                changes: two, target: "ins_recording"))
        params["approved_insert"] = "ins_recording"
        params["recommendation"] = ResourceHandlers.encodeJSONObject(receipt)
        let made = body(await channel.execute(operation: "plugin.apply_parameters_verified", params: params))
        #expect(made["state"] as? String == "A")
        await fake.forgetWrites()
        for (key, value) in [("recommendation", #"{"artifact_fingerprint":"sha256:second"}"#), ("track", "1")] {
            let other = params.merging([key: value]) { _, new in new }
            let result = body(await channel.execute(operation: "plugin.apply_parameters_verified", params: other))
            let conflict = try #require(result["idempotency_conflict"] as? Bool)
            #expect(conflict)
        }
        let restarted = body(await listChannel(fake).execute(operation: "plugin.undo_parameters_verified", params: params))
        #expect(restarted["state"] as? String == "C")
        #expect(await fake.writes.isEmpty)
    }

    @Test("a scalar measured write cannot succeed or compensate after a project switch")
    func scalarProjectDrift() async throws {
        let parameters = try measured(OSCParameterTable.compressor)
        let fake = PluginPagesSurface(insert: "Compressor", parameters: parameters, steps: start(parameters))
        await fake.changeProjectOnWrite()
        let params = request("Compressor").merging(["param": "attack", "value": "5", "unit": "ms"]) { _, new in new }
        let result = await listChannel(fake).execute(operation: "plugin.set_param_verified", params: params)
        #expect(!result.isSuccess)
        #expect(await fake.writes == ["Attack"])
    }

    @Test("losing the project after one write forbids the next write and the inverse")
    func projectDrift() async {
        let fake = PluginPagesSurface(insert: "Phat FX", parameters: unknownPlugin)
        await fake.changeProjectOnWrite()
        let result = body(await listChannel(fake).execute(operation: "plugin.apply_parameters_verified",
            params: request("Phat FX", key: "drift", changes: two)))
        #expect(result["state"] as? String == "C")
        #expect(statuses(result) == ["P3": "unknown", "P19": "not_attempted"])
        #expect((result["restoration"] as? [String: Any])?["outcome"] as? String == "outcome_unknown")
        #expect(await fake.writes == ["P3"])
    }

    @Test("MCP cancellation reaches the detached parameter worker after its first send", arguments: [false, true])
    func serverCancellation(_ undo: Bool) async throws {
        let fake = PluginPagesSurface(insert: "Phat FX", parameters: unknownPlugin)
        let channel = listChannel(fake)
        let plan = request("Phat FX", key: "interrupt", changes: two)
        if undo {
            let applied = await channel.execute(operation: "plugin.apply_parameters_verified", params: plan)
            try #require(applied.isSuccess)
            await fake.forgetWrites()
        }
        let command = undo ? "undo_parameters_verified" : "apply_parameters_verified"
        let params = undo ? request("Phat FX", key: "interrupt") : plan
        await fake.pauseFirstWriteUntilCancelled(channel)
        let caller = Task {
            await LogicProServer.runWithDeadline(tool: "logic_plugins", command: command) {
                toolTextResult(await channel.execute(operation: "plugin." + command, params: params))
            }
        }
        let limit = ContinuousClock.now.advanced(by: .seconds(2))
        while ContinuousClock.now < limit {
            if await !fake.writes.isEmpty { break }
            try await Task.sleep(for: .milliseconds(1))
        }
        caller.cancel()
        let response = await caller.value
        let fields = try #require(response.structuredContent?.objectValue)
        #expect(fields["state"]?.stringValue == "C")
        #expect(await fake.text("P3") == "5.0 dB")
        if undo {
            #expect(await fake.writes == ["P3"])
            #expect(await fake.text("P19") == "2.0 dB")
        } else {
            let cancellationHint = try #require(fields["hint"]?.stringValue)
            #expect(cancellationHint.contains("cancelled"))
            #expect(fields["restoration"]?.objectValue?["outcome"]?.stringValue == "fully_restored")
            #expect(await fake.writes == ["P3", "P3"])
            #expect(await fake.text("P19") == "5.0 dB")
        }
    }

    @Test("cancellation during the last write still reconciles its inverse")
    func cancelledLastWrite() async {
        let fake = PluginPagesSurface(insert: "Phat FX", parameters: unknownPlugin)
        let channel = listChannel(fake)
        await fake.cancelAfterWrite(channel)
        let result = body(await channel.execute(operation: "plugin.apply_parameters_verified",
            params: request("Phat FX", key: "cancel", changes: [two[0]])))
        #expect(result["state"] as? String == "C")
        #expect((result["restoration"] as? [String: Any])?["outcome"] as? String == "fully_restored")
        #expect(await fake.text("P3") == "5.0 dB")
    }

    @Test("A page or value change during the project check prevents the slot write", arguments: [true, false])
    func staleSlot(_ movePage: Bool) async throws {
        let fake = PluginPagesSurface(insert: "Phat FX", parameters: unknownPlugin)
        await fake.driftAfterSlotRead(movePage: movePage)
        let result = await listChannel(fake).execute(operation: "plugin.apply_parameters_verified",
            params: request("Phat FX", key: "drift", changes: [two[0]]))
        #expect(!result.isSuccess)
        #expect(await fake.writes.isEmpty)
        let attempted = try #require(body(result)["write_attempted"] as? Bool)
        #expect(!attempted)
        if !movePage { #expect(await fake.text("P3") == "8.0 dB") }
    }

    @Test("A moving Compressor Knee leaves the other nineteen readings intact")
    func movingOverlap() async throws {
        let parameters = try measured(OSCParameterTable.compressor)
        let fake = PluginPagesSurface(insert: "Compressor", parameters: parameters, steps: start(parameters))
        let index = try #require(parameters.firstIndex(where: { $0.name == "Knee" }))
        await fake.editOverlap(at: index)
        let result = body(await listChannel(fake).execute(operation: "plugin.get_parameters_verified", params: request("Compressor")))
        #expect(result["state"] as? String == "B")
        #expect(result["unread"] as? [String] == ["Knee"])
        let rows = try #require(result["parameters"] as? [[String: Any]])
        #expect(rows.count == 20)
        let knee = try #require(rows.first(where: { $0["param"] as? String == "Knee" }))
        #expect(knee["control"] is NSNull && knee["display"] is NSNull)
        #expect(rows.filter({ $0["display"] is String && $0["control"] is Double }).count == 19)
    }

    @Test("A moving Knee is unread beside a stable Attack write")
    func movingPeer() async throws {
        let parameters = try measured(OSCParameterTable.compressor)
        let fake = PluginPagesSurface(insert: "Compressor", parameters: parameters, steps: start(parameters))
        let index = try #require(parameters.firstIndex(where: { $0.name == "Knee" }))
        await fake.editOverlap(at: index)
        let result = body(await listChannel(fake).execute(operation: "plugin.apply_parameters_verified",
            params: request("Compressor", key: "moving", changes: [["param": "attack", "value": 5]])))
        #expect(result["state"] as? String == "B")
        let unread = try #require(result["unread_peers"] as? [[String: Any]])
        #expect(unread.compactMap { $0["param"] as? String } == ["Knee"])
        #expect(await fake.writes == ["Attack"])
    }

    @Test("A moving overlap beside a verified no-op is reported without writing")
    func movingPeerNoOp() async throws {
        let fake = PluginPagesSurface(insert: "Phat FX", parameters: unknownPlugin)
        await fake.editOverlap()
        let result = body(await listChannel(fake).execute(operation: "plugin.apply_parameters_verified",
            params: request("Phat FX", key: "page", changes: [["param": "P3", "value": 0.5]])))
        #expect(result["state"] as? String == "B")
        let unread = try #require(result["unread_peers"] as? [[String: Any]])
        #expect(unread.compactMap { $0["param"] as? String } == ["P6"])
        #expect(await fake.writes.isEmpty)
    }

    @Test("an unresolved page, conflicting overlap or stale no-op cannot succeed", arguments: [0, 1, 2])
    func pageEvidence(_ scenario: Int) async {
        let fake = PluginPagesSurface(insert: "Phat FX", parameters: unknownPlugin)
        switch scenario {
        case 0: await fake.dropAdvance()
        case 1: await fake.editOverlap()
        default: await fake.editAfterRead()
        }
        let result = await listChannel(fake).execute(operation: "plugin.apply_parameters_verified",
            params: request("Phat FX", key: "page", changes: [["param": scenario == 1 ? "P6" : "P3", "value": scenario == 0 ? 0.7 : 0.5]]))
        #expect(!result.isSuccess)
        #expect(await fake.writes.isEmpty)
    }

    @Test("an explicit undo stops on cancellation and reports collateral movement", arguments: [false, true])
    func interruptedUndo(_ cancel: Bool) async {
        let fake = PluginPagesSurface(insert: "Phat FX", parameters: unknownPlugin)
        let channel = listChannel(fake)
        let result = await channel.execute(operation: "plugin.apply_parameters_verified",
            params: request("Phat FX", key: "stop", changes: two))
        #expect(result.isSuccess)
        if cancel { await fake.cancelAfterWrite(channel) } else { await fake.intrude(after: 3, "P7", 8) }
        let undo = body(await channel.execute(operation: "plugin.undo_parameters_verified", params: request("Phat FX", key: "stop")))
        #expect(undo["state"] as? String == "C")
        if cancel { #expect(await fake.text("P19") == "2.0 dB") }
        else { #expect(await fake.text("P7") == "8.0 dB") }
    }

    @Test("a one-step EQ edit inside echo tolerance is not ours")
    func adjacentGain() async throws {
        let (parameters, initial) = try eqPages()
        let fake = PluginPagesSurface(insert: "Channel EQ", parameters: parameters, steps: initial)
        await fake.intrude(after: 1, "Peak1Gai", 209)
        let result = await listChannel(fake).execute(operation: "plugin.apply_parameters_verified",
            params: request("Channel EQ", key: "adjacent", changes: [["param": "peak_1_gain", "value": -3]]))
        #expect(!result.isSuccess)
        #expect(await fake.writes == ["Peak1Gai"])
        #expect(await fake.text("Peak1Gai") == "-3.1 dB")
    }

    @Test("saved control must be a measured step for the supplied text")
    func forgedSnapshot() throws {
        let entry = try #require(OSCParameterTable.entry(plugin: OSCParameterTable.compressor, param: "attack"))
        let row: [String: Any] = ["control": 1, "display": "5.0 ms", "value": 5]
        if case .success = OSCChannel.wanted(row, entry: entry) { Issue.record("accepted 200 ms as 5 ms") }
    }

    @Test("an inverse echo without a final page cannot establish restoration")
    func lostUndoRead() async throws {
        let fake = PluginPagesSurface(insert: "Phat FX", parameters: unknownPlugin)
        let channel = listChannel(fake)
        let result = body(await channel.execute(operation: "plugin.apply_parameters_verified",
            params: request("Phat FX", key: "inverse", changes: [two[0]])))
        #expect(result["state"] as? String == "A")
        await fake.silenceAfterEcho(2)
        let undo = body(await channel.execute(operation: "plugin.undo_parameters_verified", params: request("Phat FX", key: "inverse")))
        let restoration = try #require(undo["restoration"] as? [String: Any])
        #expect(undo["state"] as? String == "C")
        #expect(restoration["outcome"] as? String == "outcome_unknown")
        #expect(statuses(restoration) == ["P3": "unknown"])
        await fake.resumeFeedback()
        await fake.turn("P3", to: 7)
        await fake.forgetWrites()
        _ = await channel.execute(operation: "plugin.undo_parameters_verified", params: request("Phat FX", key: "inverse"))
        #expect(await fake.writes.isEmpty)
    }

    @Test("lost final page invalidates write echoes, including on replay")
    func lostFinalRead() async {
        let fake = PluginPagesSurface(insert: "Phat FX", parameters: unknownPlugin)
        let channel = listChannel(fake)
        await fake.silenceAfterEcho(2)
        let params = request("Phat FX", key: "lost", changes: two)
        for _ in 0..<2 {
            let result = body(await channel.execute(operation: "plugin.apply_parameters_verified", params: params))
            #expect(result["state"] as? String == "C")
            #expect(statuses(result) == ["P3": "unknown", "P19": "unknown"])
            #expect((result["restoration"] as? [String: Any])?["outcome"] as? String == "outcome_unknown")
        }
    }

    @Test("expected_before stays in the requested unit, including controls with a zero endpoint")
    func expectedUnit() {
        let threshold = OSCChannel.SurfaceValue(position: 2, name: "Thrs", location: .init(page: 1, slot: 2), control: 0, display: "-50.0 dB")
        let row: [String: Any] = ["param": "threshold", "unit": "osc_control", "expected_before": -50, "value": 0.3]
        let checked = OSCChannel.check([row], against: [threshold], plugin: OSCParameterTable.compressor)
        #expect(checked.first?.status == "changed_since_read")
    }

    @Test("a user edit smaller than the echo tolerance still owns the control")
    func fineEdit() async throws {
        let parameter = PluginPagesSurface.Parameter(name: "Fine", texts: Array(repeating: "same", count: 1001))
        let fake = PluginPagesSurface(insert: "Phat FX", parameters: [parameter] + Array(unknownPlugin.dropFirst()))
        let channel = listChannel(fake)
        let result = body(await channel.execute(operation: "plugin.apply_parameters_verified",
            params: request("Phat FX", key: "fine", changes: [["param": "Fine", "value": 0.7]])))
        #expect(result["state"] as? String == "A")
        await fake.turn("Fine", to: 701)
        await fake.forgetWrites()
        let undo = body(await channel.execute(operation: "plugin.undo_parameters_verified", params: request("Phat FX", key: "fine")))
        #expect(undo["state"] as? String == "C")
        let attempted = try #require(undo["write_attempted"] as? Bool)
        #expect(!attempted)
        #expect(await fake.writes.isEmpty)
    }

    @Test("An unread overlap value is reported for a peer but blocks that target")
    func unreadPeer() async throws {
        let fake = PluginPagesSurface(insert: "Phat FX", parameters: unknownPlugin)
        await fake.dropDisplayOnSecondPage("P7")
        let channel = listChannel(fake)
        let blocked = await channel.execute(operation: "plugin.apply_parameters_verified",
            params: request("Phat FX", key: "blocked", changes: [["param": "P7", "value": 0.7]]))
        #expect(!blocked.isSuccess)
        #expect(await fake.writes.isEmpty)
        let result = body(await channel.execute(operation: "plugin.apply_parameters_verified",
            params: request("Phat FX", key: "peer", changes: [two[0]])))
        #expect(result["state"] as? String == "B")
        let unread = try #require(result["unread_peers"] as? [[String: Any]])
        #expect(unread.first?["param"] as? String == "P7")
        let undo = body(await channel.execute(operation: "plugin.undo_parameters_verified",
            params: request("Phat FX", key: "peer")))
        #expect(undo["state"] as? String == "B")
        let restoration = try #require(undo["restoration"] as? [String: Any])
        #expect(restoration["outcome"] as? String == "outcome_unknown")
        #expect(statuses(restoration)["P7"] == "unread")
        #expect(await fake.writes == ["P3", "P3"])
    }

    @Test("An unproven page end can return a partial read without authorizing writes")
    func partialRead() async {
        let fake = PluginPagesSurface(insert: "Phat FX", parameters: unknownPlugin)
        await fake.dropAdvance()
        let read = body(await listChannel(fake).execute(operation: "plugin.get_parameters_verified", params: request("Phat FX")))
        #expect(read["state"] as? String == "B")
        #expect((read["parameters"] as? [[String: Any]])?.count == 16)
        #expect(read["unread_reason"] as? String == "last parameter page not confirmed")
    }

    @Test("control-only movement is collateral even when the display rounded to the same text")
    func roundedPeer() {
        let before = OSCChannel.SurfaceValue(position: 2, name: "P", location: .init(page: 1, slot: 2), control: 0.3, display: "3")
        let after = OSCChannel.SurfaceValue(position: 2, name: "P", location: before.location, control: 0.301, display: "3")
        let changes = OSCChannel.alsoChanged([before], [after], except: [])
        #expect(changes.first?["control_after"] as? Double == 0.301)
        let diff = OSCChannel.compare([["param": "P", "display": "3"]], [after], plugin: "Phat FX")
        #expect(diff["unknown"] as? [String] == ["P"])
    }

    @Test("one key writes once: a repeat gives the first answer, another list under it is refused")
    func idempotency() async throws {
        let fake = PluginPagesSurface(insert: "Phat FX", parameters: unknownPlugin)
        let channel = listChannel(fake)
        _ = await channel.execute(operation: "plugin.apply_parameters_verified", params: request("Phat FX", key: "a", changes: two))
        await fake.turn("P3", to: 1)
        await fake.forgetWrites()
        let again = body(await channel.execute(operation: "plugin.apply_parameters_verified", params: request("Phat FX", key: "a", changes: two)))
        let wasReplayed = try #require(again["replayed"] as? Bool)
        #expect(wasReplayed)
        #expect(again["state"] as? String == "A")
        let other = body(await channel.execute(operation: "plugin.apply_parameters_verified", params: request("Phat FX", key: "a", changes: [two[0]])))
        let wasConflict = try #require(other["idempotency_conflict"] as? Bool)
        #expect(wasConflict)
        #expect(other["state"] as? String == "C")
        #expect(await fake.writes.isEmpty)
        #expect(await fake.text("P3") == "1.0 dB")
    }

    private static let badRows: [(row: String, status: String)] = [
        (#"{"param":"P5","value":0.4,"position":5.5}"#, "invalid_request"),
        (#"{"param":"P5","value":0.4,"position":"5"}"#, "invalid_request"),
        (#"{"param":"P5","value":0.4,"unit":false}"#, "invalid_request"),
        (#"{"param":"P5","value":0.4,"control":0.2}"#, "invalid_request"),
        (#"{"param":"P5","control":0.2,"display":null}"#, "invalid_request"),
        (#"{"param":"Nope","value":0.5}"#, "unknown_parameter"), (#"{"param":"P5","value":1.5}"#, "out_of_range"),
        (#"{"param":"P5","value":"loud"}"#, "out_of_range"), (#"{"param":"P3","value":0.1}"#, "duplicate_parameter"),
        (#"{"param":"P5","value":0.1,"expected_before":0.9}"#, "changed_since_read"), (#"{"param":"P5"}"#, "invalid_request"),
        (#"{"param":"P5","value":3,"unit":"dB"}"#, "invalid_request"),
    ]

    @Test("a row that cannot be written refuses the whole list before the first write, and the key stays free", arguments: badRows)
    func refusedBeforeWriting(_ text: String, _ status: String) async throws {
        let bad = try #require(sharedJSONObject(text))
        let fake = PluginPagesSurface(insert: "Phat FX", parameters: unknownPlugin)
        let channel = listChannel(fake)
        let object = body(await channel.execute(operation: "plugin.apply_parameters_verified", params: request("Phat FX", key: "a", changes: two + [bad])))
        #expect(object["state"] as? String == "C")
        let attempted = try #require(object["write_attempted"] as? Bool)
        #expect(!attempted)
        #expect((object["entries"] as? [[String: Any]])?.last?["status"] as? String == status, "\(object)")
        #expect(await fake.writes.isEmpty)
        let good = body(await channel.execute(operation: "plugin.apply_parameters_verified", params: request("Phat FX", key: "a", changes: two)))
        #expect(good["state"] as? String == "A")
    }

    @Test("a proved full walk must still reject an echo that the host did not keep")
    func discardedWrite() async {
        let fake = PluginPagesSurface(insert: "Phat FX", parameters: unknownPlugin)
        await fake.echoWithoutHolding("P3")
        let result = await listChannel(fake).execute(operation: "plugin.apply_parameters_verified",
            params: request("Phat FX", key: "discarded", changes: [two[0]]))
        #expect(!result.isSuccess)
        #expect(await fake.writes == ["P3"])
        #expect(await fake.text("P3") == "5.0 dB")
    }

    @Test("A page that echoes a change but retains the old value cannot verify a batch")
    func echoIsNotPersistence() async throws {
        let fake = PluginPagesSurface(insert: "Phat FX", parameters: Array(unknownPlugin.prefix(8)))
        await fake.echoWithoutHolding("P3")
        let result = body(await listChannel(fake).execute(operation: "plugin.apply_parameters_verified",
            params: request("Phat FX", key: "echo", changes: [two[0]])))
        #expect(result["state"] as? String == "C", "\(result)")
        #expect(await fake.text("P3") == "5.0 dB")
    }

    @Test("A silent unchanged step is sent once more after refocus")
    func missedDatagram() async throws {
        let fake = PluginPagesSurface(insert: "Phat FX", parameters: unknownPlugin)
        await fake.makeStuck("P19", at: 5)
        let result = body(await listChannel(fake).execute(operation: "plugin.apply_parameters_verified",
            params: request("Phat FX", key: "miss", changes: two)))
        #expect(result["state"] as? String == "A", "\(result)")
        // The present value goes out before the repeat.
        #expect(await fake.writes == ["P3", "P19", "P19", "P19"])
        #expect(await fake.text("P19") == "2.0 dB")
    }

    @Test("A first 0 on a new connection, which Logic drops, arrives after the present value (LB-171)")
    func firstZero() async throws {
        let fake = PluginPagesSurface(insert: "Phat FX", parameters: unknownPlugin)
        await fake.connectNew()
        let result = body(await listChannel(fake).execute(operation: "plugin.apply_parameters_verified",
            params: request("Phat FX", key: "zero", changes: [["param": "P3", "control": 0.0]])))
        #expect(result["state"] as? String == "A", "\(result)")
        #expect(await fake.writes == ["P3", "P3", "P3"])
        #expect(await fake.controls == [0, 0.5, 0])
        #expect(await fake.text("P3") == "0.0 dB")
    }

    @Test("a write Logic does not take stops the list and puts back what was written before it")
    func failureInTheMiddle() async throws {
        let fake = PluginPagesSurface(insert: "Phat FX", parameters: unknownPlugin)
        await fake.makeStuck("P19", at: 6)
        let channel = listChannel(fake)
        let object = body(await channel.execute(operation: "plugin.apply_parameters_verified",
            params: request("Phat FX", key: "a", changes: two + [["param": "P20", "value": 1.0]])))
        #expect(object["state"] as? String == "C")
        #expect(object["error"] as? String == "readback_mismatch", "\(object)")
        #expect(statuses(object) == ["P3": "applied", "P19": "rejected", "P20": "not_attempted"])
        #expect((object["restoration"] as? [String: Any])?["outcome"] as? String == "fully_restored")
        #expect(await fake.text("P3") == "5.0 dB")
        #expect(!(await fake.writes.contains("P20")))
    }

    @Test("Logic in front with the plug-in window closed takes a write and does not answer: its page is read again and decides")
    func unansweredWrites() async throws {
        let fake = PluginPagesSurface(insert: "Phat FX", parameters: unknownPlugin)
        let channel = listChannel(fake)
        await fake.closeWindow()
        let object = body(await channel.execute(operation: "plugin.apply_parameters_verified", params: request("Phat FX", key: "a", changes: two)))
        #expect(object["state"] as? String == "A", "\(object)")
        #expect(statuses(object) == ["P3": "applied", "P19": "applied"])
        await fake.closeWindow()
        let undone = body(await channel.execute(operation: "plugin.undo_parameters_verified", params: request("Phat FX", key: "a")))
        #expect((undone["restoration"] as? [String: Any])?["outcome"] as? String == "fully_restored", "\(undone)")
        await fake.closeWindow()
        let single = body(await channel.execute(operation: "plugin.set_param_verified",
            params: request("Phat FX").merging(["param": "P3", "value": "0.9", "unit": "osc_control"]) { _, new in new }))
        #expect(single["state"] as? String == "A", "\(single)")
        #expect(await fake.text("P3") == "9.0 dB")
    }

    @Test(arguments: [0.55, 0.58, 0.54, 0.1])
    func silentThirdValue(requested: Double) async {
        let fake = PluginPagesSurface(insert: "Phat FX", parameters: unknownPlugin)
        let channel = listChannel(fake)
        // Focusing the insert can reopen the window before the first write.
        await fake.withholdNextEcho()
        await fake.makeStuck("P5", at: 6)
        let other = body(await channel.execute(operation: "plugin.apply_parameters_verified",
            params: request("Phat FX", key: "b", changes: [["param": "P5", "value": requested]])))
        let rounded = requested == 0.55 || requested == 0.58
        #expect(statuses(other) == ["P5": rounded ? "rejected" : "unknown"], "\(other)")
        let outcome = (other["restoration"] as? [String: Any])?["outcome"] as? String
        #expect(outcome == (rounded ? "fully_restored" : "restoration_failed"))
        #expect(await fake.writes == (rounded ? ["P5", "P5"] : ["P5"]))
        #expect(await fake.text("P5") == (rounded ? "5.0 dB" : "6.0 dB"))
    }

    @Test("no answer to a write is reported as unknown, never as unchanged")
    func silence() async throws {
        let fake = PluginPagesSurface(insert: "Phat FX", parameters: unknownPlugin)
        await fake.fallSilent(after: 1)
        let object = body(await listChannel(fake).execute(operation: "plugin.apply_parameters_verified", params: request("Phat FX", key: "a", changes: two)))
        #expect(object["state"] as? String == "C")
        #expect(statuses(object)["P19"] == "unknown", "\(object)")
        #expect((object["restoration"] as? [String: Any])?["outcome"] as? String == "outcome_unknown")
        let safeToRetry = try #require(object["safe_to_retry"] as? Bool)
        #expect(!safeToRetry)
    }

    @Test("a value the user moved afterwards is left alone by the undo")
    func userEdit() async throws {
        let fake = PluginPagesSurface(insert: "Phat FX", parameters: unknownPlugin)
        let channel = listChannel(fake)
        _ = await channel.execute(operation: "plugin.apply_parameters_verified", params: request("Phat FX", key: "a", changes: two))
        await fake.turn("P3", to: 9)
        let undone = body(await channel.execute(operation: "plugin.undo_parameters_verified", params: request("Phat FX", key: "a")))
        let restoration = try #require(undone["restoration"] as? [String: Any])
        #expect(restoration["outcome"] as? String == "partially_restored")
        #expect(statuses(restoration) == ["P3": "changed_by_others", "P19": "restored"])
        #expect(await fake.text("P3") == "9.0 dB")
        #expect(await fake.text("P19") == "5.0 dB")
        #expect(undone["state"] as? String == "C")
        // Returning to the same two positions later does not renew the first call's ownership.
        await fake.turn("P3", to: 7)
        await fake.turn("P19", to: 2)
        await fake.forgetWrites()
        let repeated = body(await channel.execute(operation: "plugin.undo_parameters_verified", params: request("Phat FX", key: "a")))
        #expect(repeated["state"] as? String == "C")
        #expect(await fake.writes.isEmpty)
    }

    @Test("a value moved while the list runs is not written over")
    func intrusion() async throws {
        let fake = PluginPagesSurface(insert: "Phat FX", parameters: unknownPlugin)
        await fake.intrude(after: 1, "P19", 8)
        let object = body(await listChannel(fake).execute(operation: "plugin.apply_parameters_verified", params: request("Phat FX", key: "a", changes: two)))
        #expect(object["state"] as? String == "C")
        #expect(statuses(object)["P19"] == "rejected", "\(object)")
        #expect(await fake.text("P19") == "8.0 dB")
        #expect(await fake.text("P3") == "5.0 dB")
    }

    @Test("Cancellation restores the owned row but cannot certify a changed or unread peer", arguments: [true, false])
    func cancelledWithPeer(_ unread: Bool) async throws {
        let fake = PluginPagesSurface(insert: "Phat FX", parameters: unknownPlugin)
        let channel = listChannel(fake)
        if unread { await fake.dropDisplayOnSecondPage("P7") }
        else { await fake.intrude(after: 1, "P7", 3) }
        await fake.cancelAfterWrite(channel)
        let result = body(await channel.execute(operation: "plugin.apply_parameters_verified",
            params: request("Phat FX", key: "cancel-peer", changes: two)))
        #expect(result["state"] as? String == "C")
        let restoration = try #require(result["restoration"] as? [String: Any])
        #expect(restoration["outcome"] as? String == (unread ? "outcome_unknown" : "partially_restored"))
        #expect(statuses(restoration)["P3"] == "restored")
        #expect(await fake.writes == ["P3", "P3"])
        #expect(await fake.text("P7") == (unread ? "5.0 dB" : "3.0 dB"))
    }

    @Test("Unwritten requests and edits between walks survive cancellation and repeated undo",
          arguments: ["unattempted", "between", "peer"])
    func reconcileCancelledList(_ timing: String) async throws {
        let fake = PluginPagesSurface(insert: "Phat FX", parameters: unknownPlugin)
        let channel = listChannel(fake)
        let peer = timing == "unattempted" ? "P19" : "P7"
        if timing == "between" { await fake.editBeforeRecovery() }
        else { await fake.intrude(after: 1, peer, 3) }
        await fake.cancelAfterWrite(channel)
        let result = body(await channel.execute(operation: "plugin.apply_parameters_verified",
            params: request("Phat FX", key: "recover", changes: two)))
        #expect(statuses(result)["P19"] == "not_attempted")
        if timing == "unattempted" {
            #expect((result["also_changed"] as? [[String: Any]])?.first?["param"] as? String == peer)
        }
        let params = request("Phat FX", key: "recover")
        let retry = body(await channel.execute(operation: "plugin.undo_parameters_verified", params: params))
        for receipt in [result, retry] {
            #expect(receipt["state"] as? String == "C")
            let restoration = try #require(receipt["restoration"] as? [String: Any])
            #expect(restoration["outcome"] as? String == "partially_restored")
            #expect(statuses(restoration)[peer] == "also_changed")
        }
        #expect(await fake.text(peer) == "3.0 dB")
        await fake.turn(peer, to: 5)
        let reconciled = body(await channel.execute(operation: "plugin.undo_parameters_verified", params: params))
        #expect((reconciled["restoration"] as? [String: Any])?["outcome"] as? String == "fully_restored")
        #expect(await fake.writes == ["P3", "P3"])
    }

    @Test("a parameter that moved along is named, and undo refuses another insert and an unknown key")
    func alsoChangedAndWrongTarget() async throws {
        let fake = PluginPagesSurface(insert: "Phat FX", parameters: unknownPlugin)
        await fake.intrude(after: 2, "P7", 3)
        let channel = listChannel(fake)
        let object = body(await channel.execute(operation: "plugin.apply_parameters_verified", params: request("Phat FX", key: "a", changes: two)))
        #expect(object["state"] as? String == "C")
        #expect(await fake.text("P7") == "3.0 dB")
        #expect(await fake.text("P3") == "5.0 dB")
        #expect((object["also_changed"] as? [[String: Any]])?.compactMap { $0["param"] as? String } == ["P7"], "\(object)")
        let elsewhere = body(await channel.execute(operation: "plugin.undo_parameters_verified", params: request("Phat FX", track: "1", name: "Keys", key: "a")))
        #expect(elsewhere["error"] as? String == "stale_target_reference")
        let unknown = body(await channel.execute(operation: "plugin.undo_parameters_verified", params: request("Phat FX", key: "b")))
        #expect(unknown["error"] as? String == "invalid_params")
        let unknownAttempted = try #require(unknown["write_attempted"] as? Bool)
        #expect(!unknownAttempted)
    }

    @Test("#862: the twelfth track, beyond the first eight, is named before it is written, and only it changes")
    func beyondTheFirstBank() async throws {
        let names = (1...12).map { "Track \($0)" }
        let fake = PluginPagesSurface(tracks: names, selected: 0, insert: "Phat FX", parameters: unknownPlugin)
        let object = body(await listChannel(fake).execute(operation: "plugin.apply_parameters_verified",
            params: request("Phat FX", track: "11", name: "Track 12", key: "a", changes: two)))
        #expect(object["state"] as? String == "A", "\(object)")
        #expect((object["target_identity"] as? [String: Any])?["track_name"] as? String == "Track 12")
        #expect(await fake.text("P3", track: 11) == "7.0 dB")
        for track in 0..<11 { #expect(await fake.text("P3", track: track) == "5.0 dB", "track \(track)") }
    }

    // MARK: Compressor and Channel EQ by their measured values

    private func measured(_ plugin: String, hidden: [String: Set<Int>] = [:]) throws -> [PluginPagesSurface.Parameter] {
        try #require(OSCParameterTable.parameters[plugin]).map { entry in
            let texts: [String] = switch entry.scale {
            case .numbers(let numbers): numbers.map { $0.isNaN ? "?" : "\($0) \(entry.unit)" }
            case .choices(let choices): choices.map(\.text)
            case .onOff: ["Off", "On"]
            }
            return .init(name: entry.surfaceName, texts: texts, hiddenInTypes: hidden[entry.key] ?? [])
        }
    }

    private func start(_ parameters: [PluginPagesSurface.Parameter]) -> [Int] { parameters.map { $0.name == "CirctTyp" ? 0 : $0.texts.count / 2 } }

    @Test("#299: advice applies once, reads back and restores on each measured circuit", arguments: 0..<7)
    func advisedCircuit(_ circuit: Int) async throws {
        let parameters = try measured(OSCParameterTable.compressor)
        let fake = PluginPagesSurface(insert: "Compressor", parameters: parameters, steps: start(parameters))
        await fake.turn("CirctTyp", to: circuit)
        await fake.connectNew()
        let channel = listChannel(fake)
        let levels = (0..<1200).map { $0 / 60 % 2 == 0 ? -30.0 : -14.0 }
        let advice = CompressorRecommendation(DynamicsAnalysis(
            blocks: levels.map { (power: pow(10, $0 / 10), peak: pow(10, ($0 + 3) / 20)) }, artifactFingerprint: "sha256:recording"))
        let changes = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(advice.changes)) as? [[String: Any]])
        #expect(changes.count == 7)
        let params = request("Compressor", key: "advice", changes: changes)
        let result = body(await channel.execute(operation: "plugin.apply_parameters_verified", params: params))
        #expect(result["state"] as? String == "A", "\(result)")
        let read = body(await channel.execute(operation: "plugin.get_parameters_verified", params: request("Compressor")))
        let rows = try #require(read["parameters"] as? [[String: Any]])
        #expect(rows.count == 20)
        for change in changes {
            let key = try #require(change["param"] as? String)
            let row = try #require(rows.first(where: { $0["param_key"] as? String == key }))
            let expected = try #require(change["value"] as? NSObject)
            let actual = try #require(row["value"] as? NSObject)
            #expect(expected == actual)
        }
        await fake.forgetWrites()
        let again = body(await channel.execute(operation: "plugin.apply_parameters_verified",
            params: request("Compressor", key: "noop", changes: changes)))
        let attempted = try #require(again["write_attempted"] as? Bool)
        #expect(!attempted)
        #expect(await fake.writes.isEmpty)
        let undo = body(await channel.execute(operation: "plugin.undo_parameters_verified", params: request("Compressor", key: "advice")))
        #expect(undo["state"] as? String == "A")
        for (parameter, step) in zip(parameters, start(parameters)) {
            #expect(await fake.text(parameter.name) == parameter.texts[parameter.name == "CirctTyp" ? circuit : step])
        }
    }

    @Test("#299: a truncated Compressor page cannot authorize even a visible knob")
    func truncatedCompressor() async throws {
        let parameters = Array(try measured(OSCParameterTable.compressor).prefix(16))
        let fake = PluginPagesSurface(insert: "Compressor", parameters: parameters, steps: start(parameters))
        let channel = listChannel(fake)
        let read = body(await channel.execute(operation: "plugin.get_parameters_verified", params: request("Compressor")))
        #expect(read["state"] as? String == "B")
        #expect(read["unread"] as? [String] == ["Mode", "Freq", "Q", "Gain"])
        let result = await channel.execute(operation: "plugin.apply_parameters_verified",
            params: request("Compressor", key: "short", changes: [["param": "attack", "value": 5]]))
        #expect(body(result)["state"] as? String == "C")
        #expect(await fake.writes.isEmpty)
    }

    @Test("#299: a foreign step during a measured write is never treated as our inverse", arguments: [false, true])
    func measuredInterference(_ batch: Bool) async throws {
        let parameters = try measured(OSCParameterTable.compressor)
        let fake = PluginPagesSurface(insert: "Compressor", parameters: parameters, steps: start(parameters))
        await fake.intrude(after: 1, "Attack", 30)
        let channel = listChannel(fake)
        let result: ChannelResult
        if batch {
            result = await channel.execute(operation: "plugin.apply_parameters_verified",
                params: request("Compressor", key: "edit", changes: [["param": "attack", "value": 5]]))
        } else {
            let params = request("Compressor").merging(["param": "attack", "value": "5", "unit": "ms"]) { _, new in new }
            result = await channel.execute(operation: "plugin.set_param_verified", params: params)
        }
        #expect(body(result)["state"] as? String == "C")
        #expect(await fake.writes == ["Attack"])
        #expect(await fake.text("Attack") == "15.0 ms")
    }

    @Test("#299: a circuit change by the user stops dependent writes and undo", arguments: [true, false])
    func externalCircuit(_ during: Bool) async throws {
        let parameters = try measured(OSCParameterTable.compressor)
        let fake = PluginPagesSurface(insert: "Compressor", parameters: parameters, steps: start(parameters))
        let channel = listChannel(fake)
        if during { await fake.intrude(after: 1, "CirctTyp", 2) }
        let result = body(await channel.execute(operation: "plugin.apply_parameters_verified", params: request("Compressor",
            key: "type", changes: [["param": "threshold", "value": -10], ["param": "attack", "value": 5]])))
        #expect(result["state"] as? String == (during ? "C" : "A"))
        if during { #expect(await fake.writes == ["Thrs"]) }
        await fake.turn("CirctTyp", to: 2)
        await fake.forgetWrites()
        let undone = body(await channel.execute(operation: "plugin.undo_parameters_verified", params: request("Compressor", key: "type")))
        #expect(undone["state"] as? String == "C")
        #expect(await fake.writes.isEmpty)
    }

    @Test("Unknown circuits keep ordinary verification and Platinum Digital still accepts an unchanged On")
    func autoReleaseScope() {
        let auto = OSCChannel.SurfaceValue(position: 6, name: "Auto Rel", location: .init(page: 1, slot: 6),
                                           control: 1, display: "On")
        let platinum = OSCChannel.SurfaceValue(position: 1, name: "CirctTyp", location: .init(page: 1, slot: 1),
                                               control: 0, display: "PltnDigt")
        let off = OSCChannel.check([["param": "auto_release", "value": false]], against: [auto], plugin: OSCParameterTable.compressor)
        let on = OSCChannel.check([["param": "auto_release", "value": true]], against: [platinum, auto], plugin: OSCParameterTable.compressor)
        #expect(off.first?.status == "change")
        #expect(on.first?.status == "unchanged")
    }

    @Test("Platinum Digital reaches Off on the first and later writes through apply and undo",
          arguments: ["auto_release", "auto_gain"], [false, true])
    func platinumOff(_ key: String, _ undoOff: Bool) async throws {
        let parameters = try measured(OSCParameterTable.compressor)
        let fake = PluginPagesSurface(insert: "Compressor", parameters: parameters, steps: start(parameters))
        let gain = key == "auto_gain"
        let name = gain ? "AutoGain" : "Auto Rel"
        let channel = listChannel(fake)
        await fake.turn(name, to: undoOff ? 0 : (gain ? 2 : 1))
        await fake.connectNew()
        for iteration in 0...1 {
            let id = "off-\(iteration)"
            let setting: Any
            if gain { setting = undoOff ? "-12 dB" : "Off" } else { setting = undoOff }
            let expectedControls: [Double] = iteration == 0 ? [0, 1, 0] : [0]
            let applied = body(await channel.execute(operation: "plugin.apply_parameters_verified",
                params: request("Compressor", key: id, changes: [["param": key, "value": setting]])))
            #expect(applied["state"] as? String == "A", "\(applied)")
            if undoOff {
                #expect(await fake.text(name) == (gain ? "-12dB" : "On"))
                if iteration == 0 { await fake.connectNew() }
                await fake.forgetWrites()
            } else {
                #expect(await fake.text(name) == "Off")
                #expect(await fake.controls == expectedControls)
            }
            let undone = body(await channel.execute(operation: "plugin.undo_parameters_verified",
                params: request("Compressor", key: id)))
            #expect(undone["state"] as? String == "A", "\(undone)")
            if undoOff {
                #expect(await fake.controls == expectedControls)
                #expect(await fake.text(name) == "Off")
            } else {
                #expect(await fake.text(name) == (gain ? "-12dB" : "On"))
            }
            #expect(await fake.text("CirctTyp") == "PltnDigt")
            await fake.forgetWrites()
        }
    }

    @Test("A user edit after a dropped zero or the present value survives retry and rollback", arguments: [1, 2], [false, true])
    func editDuringRetry(_ after: Int, _ reportEdit: Bool) async throws {
        let parameters = try measured(OSCParameterTable.compressor)
        let fake = PluginPagesSurface(insert: "Compressor", parameters: parameters, steps: start(parameters))
        await fake.turn("AutoGain", to: 2)
        await fake.connectNew(reportEdit: reportEdit)
        await fake.intrude(after: after, "AutoGain", 1)
        let result = body(await listChannel(fake).execute(operation: "plugin.apply_parameters_verified",
            params: request("Compressor", key: "edit", changes: [["param": "auto_gain", "value": "Off"]])))
        #expect(result["state"] as? String == "C", "\(result)")
        #expect(await fake.controls == (after == 1 ? [0] : [0, 1]))
        #expect(await fake.text("AutoGain") == "0dB")
    }

    @Test("#299: ratio, attack, release and make-up in their own units, the circuit type by name and first")
    func compressorInUnits() async throws {
        let parameters = try measured(OSCParameterTable.compressor)
        let fake = PluginPagesSurface(insert: "Compressor", parameters: parameters, steps: start(parameters))
        let channel = listChannel(fake)
        func some(_ key: String, _ part: Double) throws -> Double {
            guard case .numbers(let numbers) = try #require(OSCParameterTable.entry(plugin: OSCParameterTable.compressor, param: key)).scale else { throw CancellationError() }
            let read = numbers.filter { !$0.isNaN }
            return read[Int(Double(read.count) * part)]
        }
        let changes: [[String: Any]] = [
            ["param": "ratio", "value": try some("ratio", 0.3), "unit": ":1"], ["param": "attack", "value": try some("attack", 0.2), "unit": "ms"],
            ["param": "release", "value": try some("release", 0.6)], ["param": "makeup", "value": try some("makeup", 0.7), "unit": "dB"],
            ["param": "limiter_on", "value": true], ["param": "circuit_type", "value": "Studio VCA"],
        ]
        let object = body(await channel.execute(operation: "plugin.apply_parameters_verified", params: request("Compressor", key: "a", changes: changes)))
        #expect(object["state"] as? String == "A", "\(object)")
        #expect(await fake.writes.first == "CirctTyp")
        let entries = try #require(object["entries"] as? [[String: Any]])
        for row in entries {
            let index = try #require(row["request_index"] as? Int)
            let name = try #require(changes[index]["param"] as? String)
            #expect(row["param"] as? String == name)
        }
        #expect(statuses(object).values.allSatisfy { $0 == "applied" || $0 == "unchanged" })
        let read = body(await channel.execute(operation: "plugin.get_param_verified",
            params: request("Compressor").merging(["param": "circuit_type"]) { _, new in new }))
        #expect(read["observed_raw"] as? String == "Studio VCA", "\(read)")
        let ratio = body(await channel.execute(operation: "plugin.get_param_verified",
            params: request("Compressor").merging(["param": "ratio"]) { _, new in new }))
        #expect(ratio["raw_unit"] as? String == ":1")
        #expect(ratio["observed_raw"] as? Double == (try some("ratio", 0.3)))
        _ = await channel.execute(operation: "plugin.undo_parameters_verified", params: request("Compressor", key: "a"))
        for (parameter, step) in zip(parameters, start(parameters)) { #expect(await fake.text(parameter.name) == parameter.texts[step], "\(parameter.name)") }
    }

    @Test("a single parameter is set in its unit; a value between two steps is refused with both")
    func singleInUnit() async throws {
        let parameters = try measured(OSCParameterTable.compressor)
        let fake = PluginPagesSurface(insert: "Compressor", parameters: parameters, steps: start(parameters))
        let channel = listChannel(fake)
        let entry = try #require(OSCParameterTable.entry(plugin: OSCParameterTable.compressor, param: "ratio"))
        guard case .numbers(let numbers) = entry.scale else { Issue.record("ratio has no numbers"); return }
        func set(_ param: String, _ value: String, _ unit: String?) async -> [String: Any] {
            var params = request("Compressor").merging(["param": param, "value": value]) { _, new in new }
            params["unit"] = unit
            return body(await channel.execute(operation: "plugin.set_param_verified", params: params))
        }
        #expect(!numbers[20].isNaN && !numbers[21].isNaN && numbers[20] != numbers[21])
        let done = await set("ratio", String(numbers[20]), ":1")
        #expect(done["state"] as? String == "A", "\(done)")
        #expect(await fake.text("Ratio") == parameters.first { $0.name == "Ratio" }?.texts[20])
        await fake.forgetWrites()
        let refused = await set("ratio", String((numbers[20] + numbers[21]) / 2), ":1")
        #expect(refused["error"] as? String == "invalid_params")
        let stepsHint = try #require(refused["hint"] as? String)
        #expect(stepsHint.contains("steps beside it"), "\(refused)")
        #expect(await fake.writes.isEmpty)
        #expect(await set("circuit_type", "Studio FET", nil)["state"] as? String == "A")
        #expect(await set("input_gain", "3", "dB")["state"] as? String == "C")
        await fake.echoWithoutHolding("Ratio")
        #expect(await set("ratio", String(numbers[21]), ":1")["state"] as? String == "C")
    }

    @Test("a value between two steps is refused in a list, and taken to the closest step only when the row says so")
    func nearestStep() async throws {
        let parameters = try measured(OSCParameterTable.compressor)
        let fake = PluginPagesSurface(insert: "Compressor", parameters: parameters, steps: start(parameters))
        let channel = listChannel(fake)
        let refused = body(await channel.execute(operation: "plugin.apply_parameters_verified",
            params: request("Compressor", key: "a", changes: [["param": "ratio", "value": 4, "unit": ":1"]])))
        let refusedAttempted = try #require(refused["write_attempted"] as? Bool)
        #expect(!refusedAttempted)
        #expect(statuses(refused) == ["ratio": "between_steps"])
        let betweenHint = try #require(refused["hint"] as? String)
        #expect(betweenHint.contains("3.9 and 4.1"), "\(refused)")
        let taken = body(await channel.execute(operation: "plugin.apply_parameters_verified",
            params: request("Compressor", key: "a", changes: [["param": "ratio", "value": 4, "unit": ":1", "nearest": true]])))
        #expect(taken["state"] as? String == "A", "\(taken)")
        let used = try #require((taken["entries"] as? [[String: Any]])?.first?["value_used"] as? Double)
        #expect(used == 3.9 || used == 4.1)
        #expect(await fake.text("Ratio") == "\(used) :1")
        let outside = body(await channel.execute(operation: "plugin.apply_parameters_verified",
            params: request("Compressor", key: "b", changes: [["param": "ratio", "value": 40, "nearest": true]])))
        #expect(statuses(outside) == ["ratio": "out_of_range"])
    }

    @Test("a step that was never read is called that, not absent; the closest one read is taken on request")
    func unreadStep() throws {
        let entry = SurfaceParameter(key: "q", surfaceName: "Q", unit: "Q", scale: .numbers([0.5, 0.6, .nan, 0.8, 1]))
        guard case .failure(let refusal) = entry.wanted(0.7) else { Issue.record("0.7 was taken"); return }
        #expect(refusal.detail.contains("were not read") && refusal.detail.contains("0.6 and 0.8"))
        guard case .failure(let absent) = entry.wanted(0.9) else { Issue.record("0.9 was taken"); return }
        #expect(absent.detail.contains("has no 0.9"))
        #expect(entry.nearest(0.78) == 0.8)
        guard case .failure(let outside) = entry.wanted(3.0) else { Issue.record("3 was taken"); return }
        #expect(outside.status == "out_of_range")
    }

    @Test("reset is the state of a newly inserted plug-in, every value of it one Logic can show", arguments: [
        OSCParameterTable.compressor, OSCParameterTable.channelEQ,
    ])
    func startStates(_ plugin: String) throws {
        let start = try #require(OSCParameterTable.startState[plugin]), table = try #require(OSCParameterTable.parameters[plugin])
        // In Logic's order; the Channel EQ has a blank parameter in 39th place.
        #expect(start.map(\.position) == Array(1...(start.last?.position ?? 0)).filter { plugin != OSCParameterTable.channelEQ || $0 != 39 })
        #expect(Set(table.map(\.surfaceName)).isSubset(of: Set(start.map(\.name))))
        for value in start {
            // The Channel EQ's analyzer settings have no measured unit; they are written back by position.
            guard let entry = OSCParameterTable.entry(plugin: plugin, surfaceName: value.name) else { continue }
            let shown = try #require(entry.value(ofDisplay: value.display), "\(value.name) \(value.display)")
            let wanted = try entry.wanted(shown).get()
            #expect(wanted.holds(value.control, value.display), "\(value.name)")
        }
    }

    private func eqPages() throws -> (parameters: [PluginPagesSurface.Parameter], initial: [Int]) {
        let start = try #require(OSCParameterTable.startState[OSCParameterTable.channelEQ])
        var parameters: [PluginPagesSurface.Parameter] = []
        var initial: [Int] = []
        for row in start {
            if row.position == 40 {
                parameters.append(.init(name: "", texts: ["", ""], hiddenInTypes: [2000]))
                initial.append(0)
            }
            if row.position == 3 {
                var gain = Array(repeating: "?", count: 481)
                gain[120] = "-12.0 dB"; gain[209] = "-3.1 dB"; gain[210] = "-3.0 dB"; gain[240] = row.display
                parameters.append(.init(name: row.name, texts: gain))
                initial.append(120)
                continue
            }
            let step = Int((row.control * 10_000).rounded())
            var texts = Array(repeating: "?", count: 10_001)
            texts[step] = row.display
            let gain = (3...6).contains(row.position)
            if gain { texts[2500] = "-12.0 dB" }
            parameters.append(.init(name: row.name, texts: texts))
            initial.append(gain ? 2500 : step)
        }
        return (parameters, initial)
    }

    @Test("a complete EQ plan resets all four peaks, including undo across the blank 39th position")
    func eqReset() async throws {
        let start = try #require(OSCParameterTable.startState[OSCParameterTable.channelEQ])
        let (parameters, initial) = try eqPages()
        let fake = PluginPagesSurface(insert: "Channel EQ", parameters: parameters, steps: initial)
        let channel = listChannel(fake)
        let changes: [[String: Any]] = start.map { ["param": $0.name, "position": $0.position, "control": $0.control, "display": $0.display] }
        let result = body(await channel.execute(operation: "plugin.apply_parameters_verified",
            params: request("Channel EQ", key: "reset", changes: changes)))
        #expect(result["state"] as? String == "A", "\(result)")
        #expect(statuses(result).count == 41)
        let reports = try #require(result["entries"] as? [[String: Any]])
        #expect(reports.allSatisfy { $0["observed_after"] != nil })
        for row in start { #expect(await fake.text(row.name) == row.display) }
        let undo = body(await channel.execute(operation: "plugin.undo_parameters_verified", params: request("Channel EQ", key: "reset")))
        #expect(undo["state"] as? String == "A")
        for (parameter, step) in zip(parameters, initial) { #expect(await fake.text(parameter.name) == parameter.texts[step]) }
    }

    // MARK: Command

    private static let unclear: [(command: String, params: String, part: String)] = [
        ("apply_parameters_verified", #"{"target_ref":"ins_x","idempotency_key":"a","confirmed":true,"reset":true,"recommendation":{}}"#, "artifact_fingerprint"),
        ("apply_parameters_verified", #"{"target_ref":"ins_x","idempotency_key":"a","changes":[{"param":"ratio","value":2}]}"#, "confirmation_required"),
        ("apply_parameters_verified", #"{"target_ref":"ins_x","idempotency_key":"a","confirmed":true}"#, "changes, reset:true, or both"),
        ("apply_parameters_verified", #"{"target_ref":"ins_x","idempotency_key":"a","confirmed":true,"reset":false}"#, "changes, reset:true, or both"),
        ("apply_parameters_verified", #"{"target_ref":"ins_x","confirmed":true,"reset":true}"#, "idempotency_key"),
        ("undo_parameters_verified", #"{"target_ref":"ins_x"}"#, "idempotency_key"),
        ("get_parameters_verified", "{}", "requires target_ref"),
        ("get_parameters_verified", #"{"target_ref":"ins_x","compare_to":[]}"#, "compare_to"),
    ]

    @Test("a request that is not confirmed, or not clear, is refused before anything is taken", arguments: unclear)
    func requests(_ command: String, _ text: String, _ part: String) async throws {
        let params = try JSONDecoder().decode(Value.self, from: Data(text.utf8))
        let gate = VerifiedOpGate()
        #expect(gate.tryAcquire())   // held: a request that got past the check would say so
        let result = await PluginsDispatcher.handle(verifiedGate: gate, command: command, params: params.objectValue ?? [:],
                                                    router: ChannelRouter(), cache: StateCache())
        let flagged = try #require(result.isError)
        #expect(flagged)
        #expect(sharedToolText(result).contains(part), "\(sharedToolText(result))")
    }
}
