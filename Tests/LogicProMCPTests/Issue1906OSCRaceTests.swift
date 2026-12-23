import Foundation
import Testing
@testable import LogicProMCP

/// Logic's side of the surface as it behaves on the wire: every address is its own datagram,
/// delivered after its own delay, de-duplicated against what Logic last sent. `track#` lands
/// before `trackname`, display strings after their control, and a configurable echo can land
/// after the caller gave up on it.
actor DelayedLogicSurface: OSCSurfaceLink {
    struct Delays: Sendable {
        var trackNumberMs = 5
        var trackNameMs = 5
        var controlMs = 5
        var displayMs = 5
        var insertMs = 5
        var parameterNameMs = 5
    }

    var tracks: [String]
    var selected: Int
    var inserts: [[String]]
    var bypassed: [[Bool]]
    var eqNorm: [Double]
    var delays: Delays
    /// Parameter pages of the focused plug-in (all tracks share one plug-in for simplicity).
    var parameterPages: [[String]]
    var parameterNorm: [String: Double] = [:]
    var parameterPage = 0
    var focused = 0
    var sent: [String] = []
    /// When set, every `/4/lofrq` write is also moved by "automation" to this norm 30 ms later.
    var automationNorm: Double?
    /// When set, every `/4/lofrq` write is first answered by this display text (a late echo of an
    /// earlier write), landing with the write. The write's own display is held and lands right
    /// after the channel has read the stale one: ordered by events, not by timers.
    var staleDisplay: String?
    private var heldDisplay: [OSCArgument]?
    func setStaleDisplay(_ text: String?) { staleDisplay = text }
    /// Pressing the first slot's bypass also toggles the second, `delayMs` later.
    var linkedSlots: (Int, Int, Int)?
    /// Parameters that snap every write to the nearest multiple of the step (a stepped control).
    var steppedParameters: [String: Double] = [:]
    func setStepped(_ name: String, step: Double) { steppedParameters[name] = step }
    /// Insert slots whose bypass press Logic ignores.
    var stuckBypassSlots: Set<Int> = []
    func setStuckBypass(_ slot: Int) { stuckBypassSlots.insert(slot) }
    func linkSlots(_ first: Int, _ second: Int, delayMs: Int) { linkedSlots = (first, second, delayMs) }
    private var lastSent: [String: [OSCArgument]] = [:]
    private var cache: [String: OSCEcho] = [:]
    private var seq: UInt64 = 0
    private var page = 1

    init(tracks: [String], selected: Int, inserts: [[String]], eqNorm: Double = 0.5,
         delays: Delays = Delays(), parameterPages: [[String]] = []) {
        self.tracks = tracks
        self.selected = selected
        self.inserts = inserts.map { $0 + Array(repeating: "", count: 12 - $0.count) }
        self.bypassed = tracks.map { _ in Array(repeating: false, count: 12) }
        self.eqNorm = tracks.map { _ in eqNorm }
        self.delays = delays
        self.parameterPages = parameterPages
    }

    static func hz(_ norm: Double) -> String { String(Int((20 * pow(1000, norm)).rounded())) }
    static func percent(_ norm: Double) -> String { String(Int((norm * 100).rounded())) }

    func setDelays(_ value: Delays) { delays = value }
    /// Waits until Logic's datagram for `address` has landed (fixed sleeps race under load).
    func waitLanded(_ address: String) async {
        for _ in 0..<2_000 where cache[address] == nil { advance(1) }
    }

    // Logic's delivery runs on a virtual clock that only the channel's own waits (`pause`, `echo`)
    // move, so what has landed at each wait is the same on a loaded machine as on an idle one.
    private var clock = 0
    private var timerOrder = 0
    private var timers: [(due: Int, order: Int, fire: () -> Void)] = []
    private func after(_ ms: Int, _ fire: @escaping () -> Void) {
        timerOrder += 1
        timers.append((clock + ms, timerOrder, fire))
    }
    private func advance(_ ms: Int) {
        let target = clock + ms
        while let next = timers.filter({ $0.due <= target }).min(by: { ($0.due, $0.order) < ($1.due, $1.order) }) {
            timers.removeAll { $0.order == next.order }
            clock = max(clock, next.due)
            next.fire()
        }
        clock = target
    }
    func setAutomation(_ norm: Double?) { automationNorm = norm }
    func headerNames() -> [Int: String] { Dictionary(uniqueKeysWithValues: tracks.enumerated().map { ($0, $1) }) }
    func selectedTrack() -> Int { selected }
    /// Every track the surface selection rested on, starting with the first.
    private(set) lazy var selectionHistory: [Int] = [selected]
    private func noteSelection() { if selectionHistory.last != selected { selectionHistory.append(selected) } }
    func currentPage() -> Int { page }
    private var keptPages: [[Int]: Int] = [:]
    func setEQ(track: Int, norm: Double) { eqNorm[track] = norm }
    /// Displays are held back only from the first EQ write on.
    private var eqWritten = false
    func currentParameterPage() -> Int { parameterPage }
    func norm(of track: Int) -> Double { eqNorm[track] }
    /// The project changes the value; Logic tells the surface when it next answers for the page.
    /// Answers whose changed parameter names never arrive, while the rest of the answer does.
    private var answersLosingNames = 0
    func loseNames(inAnswers count: Int) { answersLosingNames = count }
    /// Answers for `track` whose changed controls and displays never arrive, while the rest does.
    private var losingValues: (track: Int, answers: Int)?
    func loseValues(track: Int, answers: Int) { losingValues = (track, answers) }
    /// A track's own value; `parameterNorm` is what all tracks share.
    private var trackNorm: [Int: [String: Double]] = [:]
    func setParameter(_ name: String, track: Int, _ norm: Double) { trackNorm[track, default: [:]][name] = norm }
    func parameter(_ name: String, track: Int) -> Double? { trackNorm[track]?[name] }
    func bypassStates(of name: String) -> [Int: Bool]? {
        tracks.firstIndex(of: name).map { Dictionary(uniqueKeysWithValues: bypassed[$0].enumerated().map { ($0, $1) }) }
    }
    func setParameterPages(_ pages: [[String]]) { parameterPages = pages }
    func setParameter(_ name: String, _ norm: Double) { parameterNorm[name] = norm }
    func parameter(_ name: String) -> Double? { parameterNorm[name] }
    func isBypassed(track: Int, slot: Int) -> Bool { bypassed[track][slot] }
    func sends(_ prefix: String) -> [String] { sent.filter { $0.hasPrefix(prefix) } }

    /// Logic decides what to send (de-duplicated) when it sends; the datagram lands later.
    private func schedule(_ address: String, _ arguments: [OSCArgument], after ms: Int) {
        guard lastSent[address] != arguments else { return }
        lastSent[address] = arguments
        if staleDisplay != nil, eqWritten, address == "/4/lofrqval" {
            heldDisplay = arguments
            return
        }
        after(ms) { self.land(address, arguments) }
    }

    private func land(_ address: String, _ arguments: [OSCArgument]) {
        seq += 1
        cache[address] = OSCEcho(sequence: seq, arguments: arguments)
    }

    private func push() {
        switch page {
        case 3:
            schedule("/3/track#", [.string(String(selected + 1))], after: delays.trackNumberMs)
            schedule("/3/trackname", [.string(tracks[selected])], after: delays.trackNameMs)
            for slot in 0..<12 {
                let name = inserts[selected][slot]
                schedule("/3/insertname\(slot + 1)", [.string(bypassed[selected][slot] && !name.isEmpty ? "*" + name : name)],
                         after: delays.insertMs)
                schedule(OSCChannel.insertBypassAddress(slot: slot), [.float(bypassed[selected][slot] ? 0 : 1)],
                         after: delays.insertMs)
            }
            if !parameterPages.isEmpty {
                schedule("/3/pluginname", [.string(inserts[selected][focused].isEmpty ? "" : inserts[selected][focused] + " (s/s)")], after: delays.trackNameMs)
                schedule("/3/page#", [.string(String(parameterPage + 1))], after: delays.trackNumberMs)
                // An empty insert slot can be focused too, and blanks every parameter (LB-57).
                let names = inserts[selected][focused].isEmpty ? [] : parameterPages[parameterPage]
                let namesChange = (1...16).contains { lastSent["/3/parname\($0)"] != [.string($0 <= names.count ? names[$0 - 1] : "")] }
                let loseNames = namesChange && answersLosingNames > 0
                if loseNames { answersLosingNames -= 1 }
                func norm(_ name: String) -> Double { name.isEmpty ? 0 : trackNorm[selected]?[name] ?? parameterNorm[name] ?? 0.5 }
                let valuesChange = (1...16).contains { slot in
                    lastSent["/3/value\(slot)"] != [.string(slot <= names.count ? Self.percent(norm(names[slot - 1])) : "")]
                }
                var loseValues = false
                if valuesChange, let losing = losingValues, losing.track == selected, losing.answers > 0, !names.isEmpty {
                    loseValues = true
                    losingValues = (losing.track, losing.answers - 1)
                }
                for slot in 1...16 {
                    let name = slot <= names.count ? names[slot - 1] : ""
                    if loseNames { lastSent["/3/parname\(slot)"] = [.string(name)] }
                    schedule("/3/parname\(slot)", [.string(name)], after: delays.parameterNameMs)
                    let control: [OSCArgument] = [.float(Float(norm(name)))]
                    let display: [OSCArgument] = [.string(name.isEmpty ? "" : Self.percent(norm(name)))]
                    if loseValues { lastSent["/3/par\(slot)"] = control; lastSent["/3/value\(slot)"] = display }
                    schedule("/3/par\(slot)", control, after: delays.controlMs)
                    schedule("/3/value\(slot)", display, after: delays.displayMs)
                }
            }
        case 4:
            schedule("/4/track#", [.string(String(selected + 1))], after: delays.trackNumberMs)
            schedule("/4/trackname", [.string(tracks[selected])], after: delays.trackNameMs)
            schedule("/4/lofrq", [.float(Float(eqNorm[selected]))], after: delays.controlMs)
            schedule("/4/lofrqval", [.string(Self.hz(eqNorm[selected]))], after: delays.displayMs)
        default:
            break
        }
    }

    func start() async throws {}
    func stop() async {}
    func isConnected() async -> Bool { true }
    func sequence() async -> UInt64 { seq }
    func latest(_ address: String) async -> OSCEcho? {
        let echo = cache[address]
        if address == "/4/lofrqval", let held = heldDisplay {
            heldDisplay = nil
            land(address, held)
        }
        return echo
    }
    func milliseconds() async -> Int { clock }
    func pause(milliseconds: Int) async {
        advance(max(1, milliseconds))
        await Task.yield()
    }
    func echo(_ address: String, after sequence: UInt64, timeoutMs: Int) async -> OSCEcho? {
        let deadline = clock + timeoutMs
        while true {
            if let value = await latest(address), value.sequence > sequence { return value }
            if clock >= deadline { return nil }
            await pause(milliseconds: 20)
        }
    }

    func send(_ address: String, _ arguments: [OSCArgument]) async -> Bool {
        sent.append(address)
        switch address {
        case "/2", "/3", "/4": page = Int(address.dropFirst()) ?? page
        case "/3/track+", "/4/track+": selected = min(tracks.count - 1, selected + 1); noteSelection()
        case "/3/track-", "/4/track-": selected = max(0, selected - 1); noteSelection()
        case "/3/page+": parameterPage = min(parameterPages.count - 1, parameterPage + 1)
        case "/3/page-": parameterPage = max(0, parameterPage - 1)
        case "/4/lofrq":
            eqNorm[selected] = arguments.first?.number ?? eqNorm[selected]
            eqWritten = staleDisplay != nil
            if let stale = staleDisplay {
                // An earlier write's own display, still in flight, is released by this write.
                if let held = heldDisplay { heldDisplay = nil; land("/4/lofrqval", held) }
                land("/4/lofrqval", [.string(stale)])
            }
            if let automation = automationNorm {
                let track = selected
                after(30) { self.automate(track: track, norm: automation) }
            }
        default:
            if address.hasPrefix("/3/mInsertEdit/"), let row = Int(address.split(separator: "/")[2]),
               (1...12).contains(row) {
                // Logic 13 ignores /2/slot±; the page-3 edit grid (reversed rows) moves focus (LB-41).
                // Each insert keeps the page it was left on, also across an empty slot (LB-58).
                if focused != 12 - row {
                    keptPages[[selected, focused]] = parameterPage
                    parameterPage = keptPages[[selected, 12 - row]] ?? 0
                }
                focused = 12 - row
            } else if address.hasPrefix("/3/insertbypass/"), let column = Int(address.split(separator: "/")[2]) {
                if !stuckBypassSlots.contains(12 - column) { bypassed[selected][12 - column].toggle() }
                if let (first, second, delay) = linkedSlots, first == 12 - column {
                    let track = selected
                    after(delay) { self.toggleLinked(track: track, slot: second) }
                }
            } else if address.hasPrefix("/3/par"), let slot = Int(address.dropFirst("/3/par".count)) {
                let names = parameterPages[parameterPage]
                if slot <= names.count, let value = arguments.first?.number {
                    let name = names[slot - 1]
                    let held = steppedParameters[name].map { (value / $0).rounded() * $0 } ?? value
                    if trackNorm[selected]?[name] != nil { trackNorm[selected]?[name] = held } else { parameterNorm[name] = held }
                }
            }
        }
        push()
        return true
    }

    private func toggleLinked(track: Int, slot: Int) {
        bypassed[track][slot].toggle()
        if page == 3, selected == track { push() }
    }

    private func automate(track: Int, norm: Double) {
        eqNorm[track] = norm
        if page == 4, selected == track { push() }
    }
}

let raceProjectPath = "/tmp/issue1906-osc-race.logicx"

func raceChannel(_ fake: DelayedLogicSurface, strip: (name: String, inserts: [Int: String])? = nil,
                 echoTimeoutMs: Int = 80, editors: FakeEditorWindows? = nil) -> OSCChannel {
    OSCChannel(link: fake, host: OSCChannel.Host(
        enabled: { true },
        trackNames: { await fake.headerNames() },
        boundStrip: { strip },
        boundBypass: { if let strip { await fake.bypassStates(of: strip.name) } else { nil } },
        frontDocumentPath: { raceProjectPath },
        enable: {},
        pageSettleMs: 20,
        echoTimeoutMs: echoTimeoutMs,
        quietMs: 40,
        parameterSpec: { pluginID, key in
            pluginID == "logic.stock.effect.compressor" && key == "threshold"
                ? .init(displayName: "Threshold", unit: "%", tolerance: 1) : nil
        },
        watchEditorWindows: editorHook(editors),
        editorOpenMs: 200
    ))
}

private func editorHook(_ editors: FakeEditorWindows?) -> (@Sendable () async -> (any OSCEditorWindowWatch)?)? {
    guard let editors else { return nil }
    return { await editors.begin() }
}

/// Logic's plug-in editor windows: an insert focus press opens one (LB-45). `closes` false: the
/// close button does nothing.
actor FakeEditorWindows: OSCEditorWindowWatch {
    private let fake: DelayedLogicSurface
    private let closes: Bool
    private var pressesAtStart = 0
    private var closed = false
    private(set) var closeCalls = 0
    init(_ fake: DelayedLogicSurface, closes: Bool = true) { self.fake = fake; self.closes = closes }
    func begin() async -> (any OSCEditorWindowWatch)? {
        pressesAtStart = await fake.sends("/3/mInsertEdit/").count
        closed = false
        return self
    }
    func opened() async -> Int? {
        closed ? 0 : (await fake.sends("/3/mInsertEdit/").count > pressesAtStart ? 1 : 0)
    }
    func closeOpened() async -> Bool {
        closeCalls += 1
        closed = closes
        return closes
    }
}

func raceParamParams(value: Double) -> [String: String] {
    ["track": "0", "insert": "0", "plugin": "Compressor", "param": "threshold", "value": String(value),
     "unit": "%", "mode": "duplicate_applyback", "project_expected_path": raceProjectPath]
}

func raceEQParams(track: Int, value: Double) -> [String: String] {
    ["track": String(track), "insert": "0", "band": "Peak 1", "parameter": "Frequency", "value": String(value),
     "unit": "Hz", "mode": "duplicate_applyback", "project_expected_path": raceProjectPath]
}

private func json(_ result: ChannelResult) -> [String: Any] {
    (try? JSONSerialization.jsonObject(with: Data(result.message.utf8))) as? [String: Any] ?? [:]
}

@Suite("#1906 review — OSC surface under realistic delivery order")
struct Issue1906OSCRaceTests {
    @Test("MAJOR 1: a trackname that lands after track# never selects the wrong track")
    func lateTrackNameDoesNotSelectWrongTrack() async {
        let fake = DelayedLogicSurface(tracks: ["Drums", "Bass", "Vox", "Keys"], selected: 0,
                                       inserts: [["Gain"], ["Gain"], ["Channel EQ"], ["Channel EQ"]])
        let channel = raceChannel(fake, strip: ("Vox", [0: "Channel EQ"]))
        // Logic's state as the surface last saw it, then names that trail track# by half a step:
        // when step k+1's track# lands, the name that has just landed is step k's.
        _ = await fake.send("/3", [])
        await fake.waitLanded("/3/trackname")
        await fake.waitLanded(OSCChannel.insertBypassAddress(slot: 11))
        var delays = DelayedLogicSurface.Delays()
        delays.trackNumberMs = 50
        delays.trackNameMs = 100
        await fake.setDelays(delays)
        let result = await channel.execute(operation: "plugin.set_bypass_verified", params: ["slot": "0", "bypassed": "true"])
        // The defect under review: Keys must never be bypassed in Vox's place.
        #expect(await !fake.isBypassed(track: 3, slot: 0), "Keys was bypassed instead of Vox")
                let steps = await fake.sends("/3/track")
        #expect(result.isSuccess, "\(result.message) steps=\(steps)")
        #expect(await fake.isBypassed(track: 2, slot: 0), "Vox was not bypassed")
        #expect(await fake.selectedTrack() == 2)
    }

    @Test("MAJOR 3: an echo that lands during a later write is not that write's reading")
    func lateEchoIsNotCreditedToLaterWrite() async {
        let fake = DelayedLogicSurface(tracks: ["Bass", "Keys"], selected: 0, inserts: [["Channel EQ"], ["Channel EQ"]])
        await fake.setEQ(track: 1, norm: 0.2)
        let channel = raceChannel(fake)
        // Prime the cache while delivery is quick.
        _ = await channel.execute(operation: "plugin.set_eq_band_verified", params: raceEQParams(track: 0, value: 632))
        // From now on each write is first answered by an earlier write's late display (the target),
        // and its own display lands 100 ms later.
        // The target is not where the first probe (start 0.5 + 0.01) lands, so only the late echo
        // shows it; a probe that really reaches it would be a true success.
        let target = DelayedLogicSurface.hz(0.53)
        var delays = DelayedLogicSurface.Delays()
        delays.displayMs = 100
        await fake.setDelays(delays)
        await fake.setStaleDisplay(target)
        let result = await channel.execute(operation: "plugin.set_eq_band_verified", params: raceEQParams(track: 0, value: Double(target)!))
        // Expected: the late echo is caught at confirmation, so no success, and nothing else may act.
        #expect(!result.isSuccess, "\(result.message)")
        #expect((json(result)["error"] as? String) == "readback_unavailable")
    }

    @Test("MAJOR 3: a value automation moves after the write is a conflict, never success")
    func automationChangeIsConflict() async {
        let fake = DelayedLogicSurface(tracks: ["Bass", "Keys"], selected: 0, inserts: [["Channel EQ"], ["Channel EQ"]])
        await fake.setEQ(track: 1, norm: 0.2)
        let channel = raceChannel(fake, echoTimeoutMs: 150)
        _ = await channel.execute(operation: "plugin.set_eq_band_verified", params: raceEQParams(track: 0, value: 632))
        await fake.setAutomation(0.9)
        let result = await channel.execute(operation: "plugin.set_eq_band_verified", params: raceEQParams(track: 0, value: 250))
        #expect(!result.isSuccess, "\(result.message)")
        #expect((json(result)["error"] as? String) == "readback_unavailable")
    }

    @Test("MAJOR 2: a parameter name left over from the previous page is never written")
    func staleParameterNameIsNotWritten() async {
        var delays = DelayedLogicSurface.Delays()
        delays.parameterNameMs = 110 // the new page's names land after the 80 ms wait
        // Page 1 shows "Threshold" in slot 2; page 2 shows "Ratio" there. Logic sits on page 2.
        let fake = DelayedLogicSurface(tracks: ["Bass", "Keys"], selected: 0, inserts: [["Compressor", "Gain"], ["Compressor", "Gain"]],
                                       parameterPages: [["Attack", "Threshold"], ["Knee", "Ratio"]])
        let channel = raceChannel(fake)
        _ = await fake.send("/3", []) // Logic's last push: page 1 names
        await fake.pause(milliseconds: 50)
        _ = await fake.send("/3/page+", [.float(1)])
        await fake.pause(milliseconds: 150)
        await fake.setDelays(delays)
        let result = await channel.execute(operation: "plugin.set_param_verified", params: raceParamParams(value: 70))
        // Expected: the page-1 names that land inside the latency bound are the ones read.
        #expect(result.isSuccess, "\(result.message)")
        #expect(await fake.parameter("Ratio") == nil, "Ratio was written as Threshold")
        let threshold = await fake.parameter("Threshold").map(DelayedLogicSurface.percent)
        #expect(threshold == "70")
    }

    @Test("LB-41: a plug-in on insert 1 is focused through the page-3 edit grid, never /2/slot±")
    func pluginOnSecondInsertIsFocused() async {
        let fake = DelayedLogicSurface(tracks: ["Bass", "Keys"], selected: 0,
                                       inserts: [["Channel EQ", "Compressor"], ["Channel EQ", "Compressor"]],
                                       parameterPages: [["Attack", "Threshold"], ["Knee", "Ratio"]])
        var params = raceParamParams(value: 70)
        params["insert"] = "1"
        let result = await raceChannel(fake, echoTimeoutMs: 150).execute(operation: "plugin.set_param_verified", params: params)
        #expect(result.isSuccess, "\(result.message)")
        #expect(await !fake.sends("/3/mInsertEdit/11/1").isEmpty)
        #expect(await fake.sends("/2/slot").isEmpty)
        #expect(OSCChannel.unbypassedName("*Compressor (s/s)") == "Compressor")
        #expect(OSCChannel.unbypassedName("Channel EQ (m->s)") == "Channel EQ")
        #expect(OSCChannel.unbypassedName("Gain (m)") == "Gain")
    }

    @Test("LB-45: the editor window an insert focus press opened is closed again; a stuck one is not reported restored")
    func editorWindowOpenedByFocusIsClosed() async throws {
        for closes in [true, false] {
            let fake = DelayedLogicSurface(tracks: ["Bass", "Keys"], selected: 1,
                                           inserts: [["Channel EQ", "Compressor"], ["Channel EQ", "Compressor"]],
                                           parameterPages: [["Attack", "Threshold"], ["Knee", "Ratio"]])
            let editors = FakeEditorWindows(fake, closes: closes)
            var params = raceParamParams(value: 70)
            params["insert"] = "1"
            params.removeValue(forKey: "value")
            params.removeValue(forKey: "unit")
            params.removeValue(forKey: "mode")
            let result = await raceChannel(fake, echoTimeoutMs: 150, editors: editors)
                .execute(operation: "plugin.get_param_verified", params: params)
            let json = (try? JSONSerialization.jsonObject(with: Data(result.message.utf8))) as? [String: Any] ?? [:]
            #expect(await editors.closeCalls == 1, "\(result.message)")
            let restored = try #require(json["editor_window_restored"] as? Bool, "\(closes) \(result.message)")
            #expect(restored == closes)
            #expect(result.isSuccess == closes, "\(result.message)")
            #expect(await fake.selectedTrack() == 1)
        }
    }

    @Test("an operation that opened no editor window closes nothing")
    func noEditorWindowNothingClosed() async {
        let fake = DelayedLogicSurface(tracks: ["Bass", "Keys"], selected: 0, inserts: [["Compressor"], ["Compressor"]],
                                       parameterPages: [["Attack", "Threshold"]])
        let editors = FakeEditorWindows(fake)
        let result = await raceChannel(fake, echoTimeoutMs: 150, editors: editors)
            .execute(operation: "plugin.set_param_verified", params: raceParamParams(value: 70))
        #expect(result.isSuccess, "\(result.message)")
        #expect(await editors.closeCalls == 0)
    }

    @Test("MAJOR 2: set_param finds the parameter on its page and writes it from Logic's echo")
    func parameterOnSecondPageIsWritten() async {
        let fake = DelayedLogicSurface(tracks: ["Bass", "Keys"], selected: 0, inserts: [["Compressor", "Gain"], ["Compressor", "Gain"]],
                                       parameterPages: [["Attack", "Knee"], ["Ratio", "Threshold"]])
        let result = await raceChannel(fake, echoTimeoutMs: 150)
            .execute(operation: "plugin.set_param_verified", params: raceParamParams(value: 70))
        #expect(result.isSuccess, "\(result.message)")
        let written = await fake.parameter("Threshold").map(DelayedLogicSurface.percent)
        #expect(written == "70")
        #expect(await fake.parameter("Ratio") == nil)
    }

    @Test("MAJOR 4: a bypass press Logic does not echo is terminal, so Accessibility cannot press again")
    func unechoedBypassIsTerminal() async {
        var delays = DelayedLogicSurface.Delays()
        let fake = DelayedLogicSurface(tracks: ["Bass", "Keys"], selected: 0, inserts: [["Channel EQ"], ["Channel EQ"]])
        let channel = raceChannel(fake, strip: ("Bass", [0: "Channel EQ"]))
        // Prime, then make the bypass echo land far too late.
        _ = await channel.execute(operation: "plugin.set_bypass_verified", params: ["slot": "0", "bypassed": "false"])
        delays.insertMs = 1_000
        await fake.setDelays(delays)
        let result = await channel.execute(operation: "plugin.set_bypass_verified", params: ["slot": "0", "bypassed": "true"])
        #expect(!result.isSuccess)
        #expect(!result.isNotSent,
                "\(result.message)")
    }

    @Test("MINOR 6: a refusal after moving the selection walks it back")
    func refusalRestoresSelection() async {
        let fake = DelayedLogicSurface(tracks: ["Drums", "Bass", "Keys"], selected: 0,
                                       inserts: [["Gain"], ["Compressor", "Channel EQ"], ["Gain"]])
        let result = await raceChannel(fake).execute(operation: "plugin.set_eq_band_verified", params: raceEQParams(track: 1, value: 250))
        #expect((json(result)["error"] as? String) == "surface_not_applicable")
        #expect(await fake.selectedTrack() == 0)
        #expect(await fake.sends("/4/lo").isEmpty)
    }

    @Test("MINOR 9: another slot's change that lands after the target echo is still caught")
    func lateOtherSlotChangeIsCaught() async {
        let fake = DelayedLogicSurface(tracks: ["Bass", "Keys"], selected: 0,
                                       inserts: [["Channel EQ", "Compressor"], ["Channel EQ", "Compressor"]])
        let channel = raceChannel(fake, strip: ("Bass", [0: "Channel EQ", 1: "Compressor"]))
        _ = await channel.execute(operation: "plugin.set_bypass_verified", params: ["slot": "1", "bypassed": "false"])
        await fake.linkSlots(0, 1, delayMs: 30)
        let result = await channel.execute(operation: "plugin.set_bypass_verified", params: ["slot": "0", "bypassed": "true"])
        #expect(!result.isSuccess, "\(result.message)")
        #expect((json(result)["error"] as? String) == "unexpected_side_effect")
    }

    @Test("After osc_off re-enable returns immediately without claiming fresh feedback")
    func reconnectAtFirstBank() async {
        actor Bound: OSCSurfaceLink {
            var seq: UInt64 = 0
            var time = 0
            var stops = 0
            func start() async throws {}
            func stop() async { stops += 1 }
            func isConnected() async -> Bool { true }
            func send(_ address: String, _ arguments: [OSCArgument]) async -> Bool {
                if seq == 0 || address == "/3" { seq += 1 }
                return true
            }
            func sequence() async -> UInt64 { seq }
            func latest(_ address: String) async -> OSCEcho? { nil }
            func milliseconds() async -> Int { time }
            func pause(milliseconds: Int) async { time += milliseconds }
        }
        let host = OSCChannel.Host(enabled: { true }, trackNames: { nil }, boundStrip: { nil },
                                   frontDocumentPath: { nil }, enable: {}, pageSettleMs: 0, echoTimeoutMs: 10,
                                   latencyBoundMs: 1, closeSetupWindow: { true })
        let link = Bound()
        let channel = OSCChannel(link: link, host: host)
        #expect(await channel.setUp(timeoutMs: 500) == .connected(messages: 1, setupWindowClosed: true))
        await channel.disable()
        #expect(await link.stops == 0)
        #expect(!(await channel.healthCheck()).available)
        #expect(await channel.echoSnapshot() == nil)
        let before = await link.milliseconds()
        #expect(await channel.setUp(timeoutMs: 4000) == .enabledPendingFeedback)
        #expect(await link.milliseconds() == before)
        #expect(await link.sequence() == 1)
        #expect(await channel.echoSnapshot() == nil)
        #expect((await channel.healthCheck()).available)
        await channel.stop()
        #expect(await link.stops == 1)
    }

    @Test("setup closes the Control Surface Setup window Logic opens for a new surface, every time")
    func setupClosesTheSetupWindow() async {
        actor Answering: OSCSurfaceLink {
            var seq: UInt64 = 0
            func start() async throws {}
            func stop() async {}
            func isConnected() async -> Bool { seq > 0 }
            func send(_ address: String, _ arguments: [OSCArgument]) async -> Bool { seq += 1; return true }
            func sequence() async -> UInt64 { seq }
            func latest(_ address: String) async -> OSCEcho? { nil }
        }
        final class Closes: @unchecked Sendable { var calls = 0 }
        let closes = Closes()
        let host = OSCChannel.Host(enabled: { true }, trackNames: { nil }, boundStrip: { nil }, frontDocumentPath: { nil },
                                   enable: {}, pageSettleMs: 0, echoTimeoutMs: 10, latencyBoundMs: 1,
                                   closeSetupWindow: { closes.calls += 1; return true })
        let channel = OSCChannel(link: Answering(), host: host)
        #expect(await channel.setUp(timeoutMs: 500) == .connected(messages: 1, setupWindowClosed: true))
        #expect(await channel.setUp(timeoutMs: 500) == .connected(messages: 1, setupWindowClosed: true))
        #expect(closes.calls == 2)
    }

    @Test("an EQ start value that equals the neighbour's and does not arrive is not written over")
    func startValueSharedWithNeighbourIsRefused() async {
        let fake = DelayedLogicSurface(tracks: ["Bass", "Keys"], selected: 0, inserts: [["Channel EQ"], ["Channel EQ"]])
        let target = DelayedLogicSurface.hz(0.5)
        // Logic already sent this value earlier and the neighbour's EQ shows the same: it cannot be made to arrive.
        _ = await fake.send("/4", [])
        await fake.waitLanded("/4/lofrqval")
        let before = await fake.sends("/4/lofrq").count
        let result = await raceChannel(fake, echoTimeoutMs: 150)
            .execute(operation: "plugin.set_eq_band_verified", params: raceEQParams(track: 0, value: Double(target)!))
        let writes = await fake.sends("/4/lofrq").count - before
        #expect((json(result)["error"] as? String) == "surface_not_applicable", "\(result.message)")
        #expect(writes == 0, "a start value that did not arrive was written over")
        let held = DelayedLogicSurface.hz(await fake.norm(of: 0))
        #expect(held == target)
    }

    @Test("the setup window is closed only when it is a plain window with no document, and only if setup opened it")
    func setupWindowGuard() async {
        #expect(ControlSurfaceSetup.isClosableSetupWindow(document: nil, role: "AXWindow"))
        #expect(!ControlSurfaceSetup.isClosableSetupWindow(document: "file:///x.logicx", role: "AXWindow"))
        #expect(!ControlSurfaceSetup.isClosableSetupWindow(document: nil, role: "AXSheet"))
        actor Answering: OSCSurfaceLink {
            var seq: UInt64 = 0
            func start() async throws {}
            func stop() async {}
            func isConnected() async -> Bool { seq > 0 }
            func send(_ address: String, _ arguments: [OSCArgument]) async -> Bool { seq += 1; return true }
            func sequence() async -> UInt64 { seq }
            func latest(_ address: String) async -> OSCEcho? { nil }
        }
        final class Closes: @unchecked Sendable { var calls = 0 }
        let closes = Closes()
        let host = OSCChannel.Host(enabled: { true }, trackNames: { nil }, boundStrip: { nil }, frontDocumentPath: { nil },
                                   enable: {}, pageSettleMs: 0, echoTimeoutMs: 10, latencyBoundMs: 1,
                                   closeSetupWindow: { closes.calls += 1; return true },
                                   setupWindowOpen: { true })
        let outcome = await OSCChannel(link: Answering(), host: host).setUp(timeoutMs: 500)
        #expect(outcome == .connected(messages: 1, setupWindowClosed: nil))
        #expect(closes.calls == 0, "a Setup window the user had open was closed")
    }

    @Test("an unknown port is looked up again on a later datagram, so a new Logic socket is learned")
    func newLogicPortIsLearned() async {
        final class Ports: @unchecked Sendable { var current: Set<UInt16> = [1111] }
        let ports = Ports()
        let surface = UDPOSCSurface(port: 9000, resolveLogicPorts: { _, _ in ports.current }, portRecheckInterval: 0)
        surface.adoptHostIP("192.0.2.1")
        let packet = OSCCodec.encode(OSCMessage(address: "/1/bar", arguments: [.string("5")]))
        surface.ingest(packet, from: "192.0.2.1", port: 2222)
        #expect(await surface.latest("/1/bar") == nil)
        ports.current = [2222]   // Logic re-bound from a new port
        surface.ingest(packet, from: "192.0.2.1", port: 2222)
        #expect(await surface.latest("/1/bar")?.arguments == [.string("5")])
    }
}

@Suite("#1906 P0 — a Mixer strip reference survives Logic rebuilding the Mixer")
struct Issue1906MixerRebindTests {
    let doc = "file:///Users/x/run.logicx/"

    @Test("the same document, position and unique name re-find the live strip")
    func relocatesRebuiltStrip() {
        #expect(AXMixerStripBinding.relocatedIndex(heldDocument: doc, liveDocument: doc,
            liveNames: ["OSC Alpha", "OSC Beta", "Stereo Out"], index: 0, name: "OSC Alpha") == 0)
    }

    @Test("anything that does not prove the same strip refuses")
    func refusesUnproved() {
        let names: [String?] = ["OSC Alpha", "OSC Beta"]
        #expect(AXMixerStripBinding.relocatedIndex(heldDocument: doc, liveDocument: "file:///Users/x/other.logicx/",
            liveNames: names, index: 0, name: "OSC Alpha") == nil, "another document")
        #expect(AXMixerStripBinding.relocatedIndex(heldDocument: doc, liveDocument: doc,
            liveNames: ["OSC Beta", "OSC Alpha"], index: 0, name: "OSC Alpha") == nil, "moved strip")
        #expect(AXMixerStripBinding.relocatedIndex(heldDocument: doc, liveDocument: doc,
            liveNames: ["OSC Alpha", "OSC Alpha"], index: 0, name: "OSC Alpha") == nil, "duplicate name")
        #expect(AXMixerStripBinding.relocatedIndex(heldDocument: doc, liveDocument: doc,
            liveNames: ["OSC Alpha", nil], index: 0, name: "OSC Alpha") == nil, "unread name")
        #expect(AXMixerStripBinding.relocatedIndex(heldDocument: doc, liveDocument: doc,
            liveNames: names, index: 5, name: "OSC Alpha") == nil, "position gone")
        #expect(AXMixerStripBinding.relocatedIndex(heldDocument: doc, liveDocument: doc,
            liveNames: ["", "OSC Beta"], index: 0, name: "") == nil, "empty name")
    }
}
