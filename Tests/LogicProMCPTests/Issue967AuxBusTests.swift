@preconcurrency import ApplicationServices
import Foundation
import MCP
import Testing
@testable import LogicProMCP

/// A Mixer in memory that does what Logic 13.0 did in probe2-1223 (Korean): slot menus hang under the Mixer, a bus no
/// strip reads makes an Aux before Stereo Out, every change redraws all strips, and Delete asks when the bus is still fed.
private final class FakeMixer: @unchecked Sendable {
    struct Send { var label: String; var level = 0 }
    struct Strip {
        var name: String, input: String?, output: String?, sends: [Send] = [], plugins: [String] = [], volume = 173.0, slots = true
    }
    static let levels = ["-∞", "-12.0", "-6.0", "0.0"]

    let b = FakeAXRuntimeBuilder()
    let app: AXUIElement, window: AXUIElement, area: AXUIElement, editButton: AXUIElement, toolbar: AXUIElement
    let play: AXUIElement
    var strips: [Strip] { didSet { draw() } }
    var mode = "모두" { didSet { drawView() } }
    var offFilters: Set<String> = [] { didSet { drawView() } }
    var tracks: [String] { didSet { drawTracks() } }
    /// What the press of a menu leaf leaves undone.
    var deaf = false
    var renameWorks = true
    private(set) var pressed: [String] = []
    private(set) var asked = false
    private var actions: [Int: (String) -> Void] = [:]
    private var next = 91_000
    private var elements: [AXUIElement] = []
    private let rail: AXUIElement
    private var modes: [String: AXUIElement] = [:], filters: [String: AXUIElement] = [:]
    // Side chain window
    var sideChain = "내부"
    var sideChainEntries: [(String, [String])] = [("오디오", ["오디오 1 (Audio 1)  (오디오 1)", "오디오 2 (Audio 2)  (오디오 2)"]),
                                                  ("버스", ["Bus 7  (버스 7)"]), ("입력", ["Input 1  (입력 1)"])]
    var hasSideChain = true
    var firstOpenDoesNothing = false

    init(tracks: [String] = ["오디오 1", "오디오 2"], strips: [Strip]? = nil) {
        self.tracks = tracks
        self.strips = strips ?? [
            Strip(name: "오디오 1", input: "입력 1", output: "스테레오 출력", plugins: ["Compressor"]),
            Strip(name: "오디오 2", input: "입력 1", output: "스테레오 출력"),
            Strip(name: "Stereo Out", input: nil, output: nil, slots: false),
        ]
        app = b.element(90_000); window = b.element(90_001); area = b.element(90_002); editButton = b.element(90_003)
        toolbar = b.element(90_004); play = b.element(90_005); rail = b.element(90_006)
        func put(_ element: AXUIElement, _ role: String, _ description: String? = nil) {
            b.setRole(element, role)
            if let description { b.setAttribute(element, kAXDescriptionAttribute as String, description) }
        }
        put(area, kAXLayoutAreaRole as String, "믹서"); put(rail, kAXGroupRole as String, "트랙 헤더")
        put(editButton, kAXMenuButtonRole as String); b.setAttribute(editButton, kAXTitleAttribute as String, "편집")
        actions[b.elementID(editButton)] = { [unowned self] _ in openMenu(under: editButton, [("삭제", [])], identifier: "delete:") { _ in self.delete() } }
        let bar = make(kAXGroupRole as String, "컨트롤 막대"), record = make(kAXCheckBoxRole as String, "녹음")
        put(play, kAXCheckBoxRole as String, "재생")
        for box in [play, record] { b.setAttribute(box, kAXValueAttribute as String, 0) }
        b.setChildren(bar, [play, record])
        for label in ["단일", "트랙", "모두"] {
            let radio = make(kAXRadioButtonRole as String, label)
            modes[label] = radio
            actions[b.elementID(radio)] = { [unowned self] _ in mode = label }
        }
        for label in ["오디오", "악기", "Aux", "버스", "입력", "출력", "마스터/VCA", "MIDI"] {
            let box = make(kAXCheckBoxRole as String, label)
            filters[label] = box
            actions[b.elementID(box)] = { [unowned self] _ in if offFilters.contains(label) { offFilters.remove(label) } else { offFilters.insert(label) } }
        }
        let radios = make(kAXRadioGroupRole as String), boxes = make(kAXGroupRole as String), pane = make(kAXGroupRole as String, "믹서")
        b.setChildren(radios, ["단일", "트랙", "모두"].map { modes[$0]! })
        b.setChildren(boxes, ["오디오", "악기", "Aux", "버스", "입력", "출력", "마스터/VCA", "MIDI"].map { filters[$0]! })
        put(toolbar, kAXGroupRole as String, "믹서")
        b.setChildren(toolbar, [editButton, radios, boxes]); b.setChildren(pane, [toolbar, area])
        put(window, kAXWindowRole as String)
        b.setAttribute(window, kAXSubroleAttribute as String, kAXStandardWindowSubrole as String)
        b.setAttribute(window, kAXTitleAttribute as String, "Aux.logicx - 트랙")
        b.setAttribute(window, kAXDocumentAttribute as String, "file:///tmp/Aux.logicx")
        b.setChildren(window, [bar, rail, pane])
        b.setAttribute(app, kAXMainWindowAttribute as String, window)
        b.setAttribute(app, kAXWindowsAttribute as String, [window])
        drawTracks(); drawView(); draw()
    }

    private func make(_ role: String, _ description: String? = nil) -> AXUIElement {
        next += 1
        let element = b.element(next)
        b.setRole(element, role)
        if let description { b.setAttribute(element, kAXDescriptionAttribute as String, description) }
        return element
    }
    private func on(_ element: AXUIElement, _ act: @escaping (String) -> Void) { actions[b.elementID(element)] = act }
    private func drawTracks() { b.setChildren(rail, tracks.map { make(kAXLayoutItemRole as String, "1개의 ‘\($0)’ 트랙") }) }
    private func drawView() {
        for (label, radio) in modes { b.setAttribute(radio, kAXValueAttribute as String, label == mode ? 1 : 0) }
        for (label, box) in filters { b.setAttribute(box, kAXValueAttribute as String, offFilters.contains(label) ? 0 : 1) }
    }

    private func draw() {
        elements = strips.indices.map { index in
            let strip = strips[index], item = make(kAXLayoutItemRole as String, strip.name)
            let field = make(kAXTextFieldRole as String, "이름")
            b.setAttribute(field, kAXValueAttribute as String, strip.name)
            on(field) { [unowned self] action in
                guard action == kAXConfirmAction as String, renameWorks, let text = b.attributeValue(field, kAXValueAttribute as String) as? String else { return }
                b.setAttribute(app, kAXFocusedUIElementAttribute as String, area)
                strips[index].name = text
            }
            let fader = make(kAXSliderRole as String, "볼륨 페이더")
            b.setAttribute(fader, kAXValueAttribute as String, strip.volume)
            let peak = make(kAXButtonRole as String, "피크 레벨 측정기")
            b.setAttribute(peak, kAXValueAttribute as String, "\(next)")
            var children = [field, fader, peak]
            if strip.slots {
                if let output = strip.output {
                    let slot = make(kAXButtonRole as String, output)
                    b.setAttribute(slot, kAXHelpAttribute as String, "출력 슬롯. 선택합니다.")
                    on(slot) { [unowned self] _ in openMenu(under: area, slotMenu(send: false)) { self.route(index, send: nil, to: $0) } }
                    children.append(slot)
                }
                if let input = strip.input {
                    let slot = make(kAXButtonRole as String, input)
                    b.setAttribute(slot, kAXHelpAttribute as String, "입력 슬롯. 선택합니다.")
                    children.append(slot)
                }
                let empty = make(kAXButtonRole as String, "보내기 버튼")
                b.setAttribute(empty, kAXHelpAttribute as String, "센드 슬롯. 보냅니다.")
                on(empty) { [unowned self] _ in openMenu(under: area, slotMenu(send: true)) { self.route(index, send: -1, to: $0) } }
                children.append(empty)
                var knobs: [AXUIElement] = []   // several sends: all groups, then all knobs
                for (number, send) in strip.sends.enumerated() {
                    let group = make(kAXGroupRole as String, send.label), bypass = make(kAXCheckBoxRole as String, "바이패스"), list = make(kAXButtonRole as String, "목록")
                    b.setAttribute(bypass, kAXValueAttribute as String, 0)
                    b.setChildren(group, [bypass, list])
                    on(list) { [unowned self] _ in openMenu(under: area, slotMenu(send: true)) { self.route(index, send: number, to: $0) } }
                    let knob = make(kAXSliderRole as String, "센드 노브")
                    b.setAttribute(knob, kAXHelpAttribute as String, "센드 레벨 노브. 설정합니다.")
                    b.setAttribute(knob, kAXMinValueAttribute as String, 0.0); b.setAttribute(knob, kAXMaxValueAttribute as String, Double(FakeMixer.levels.count - 1))
                    setLevel(knob, send.level)
                    levelOf[b.elementID(knob)] = (index, number)
                    children.append(group); knobs.append(knob)
                }
                children += knobs
                for (row, plugin) in strip.plugins.enumerated() {
                    let slot = make(kAXGroupRole as String, plugin), bypass = make(kAXCheckBoxRole as String, "바이패스")
                    b.setAttribute(bypass, kAXValueAttribute as String, 0)
                    let open = make(kAXButtonRole as String, "열기"), list = make(kAXButtonRole as String, "목록")
                    b.setActionNames(open, [kAXPressAction as String]); b.setActionNames(list, [kAXPressAction as String, kAXShowMenuAction as String])
                    b.setChildren(slot, [bypass, open, list])
                    b.setAttribute(slot, kAXPositionAttribute as String, axPoint(100, 300 + CGFloat(row) * 20))
                    b.setAttribute(slot, kAXSizeAttribute as String, axSize(58, 16))
                    on(open) { [unowned self] _ in openEditor(plugin, on: strip.name) }
                    children.append(slot)
                }
            }
            b.setChildren(item, children)
            return item
        }
        b.setChildren(area, elements)
        b.setAttribute(area, kAXSelectedChildrenAttribute as String, [AXUIElement]())
    }
    private var levelOf: [Int: (Int, Int)] = [:]
    private func setLevel(_ knob: AXUIElement, _ level: Int) {
        b.setAttribute(knob, kAXValueAttribute as String, Double(level))
        b.setAttribute(knob, kAXValueDescriptionAttribute as String, FakeMixer.levels[level])
    }

    private func slotMenu(send: Bool) -> [(String, [String])] {
        let busses = (1...8).map { bus in
            let reader = strips.first { $0.input == "버스 \(bus)" }
            return "버스 \(bus)" + (reader.map { " → \($0.name)" } ?? "")
        }
        return (send ? [("센드 없음", [])] : [("출력 없음", [])]) + [("출력", ["Stereo Output"]), ("버스", busses)]
    }
    private func route(_ index: Int, send: Int?, to title: String) {
        if deaf { return }
        let label = title.components(separatedBy: " → ")[0]
        var now = strips
        if let send, title == "센드 없음" { now[index].sends.remove(at: send) }
        else if let send { if send < 0 { now[index].sends.append(.init(label: label)) } else { now[index].sends[send].label = label } }
        else { now[index].output = label == "Stereo Output" ? "스테레오 출력" : label }
        if label.hasPrefix("버스"), !now.contains(where: { $0.input == label }) {
            let count = now.filter { $0.name.hasPrefix("Aux") }.count
            now.insert(.init(name: "Aux \(count + 1)", input: label, output: "스테레오 출력"), at: now.count - 1)
        }
        strips = now
    }
    private func delete() {
        guard let chosen = b.attributeValue(area, kAXSelectedChildrenAttribute as String) as? [AXUIElement], chosen.count == 1,
              let index = elements.firstIndex(where: { CFEqual($0, chosen[0]) }) else { return }
        let input = strips[index].input
        if strips.contains(where: { $0.output == input || $0.sends.contains { $0.label == input } }) { asked = true; return }
        strips.remove(at: index)
    }

    private func openMenu(under host: AXUIElement, _ content: [(String, [String])], identifier: String? = nil, mark: String? = nil,
                          _ choose: @escaping (String) -> Void) {
        let menu = make(kAXMenuRole as String), old = b.makeAXRuntime().children(host)
        func close() { b.setChildren(host, b.makeAXRuntime().children(host).filter { !CFEqual($0, menu) }) }
        func item(_ title: String) -> AXUIElement {
            let item = make(kAXMenuItemRole as String)
            b.setAttribute(item, kAXTitleAttribute as String, title); b.setAttribute(item, kAXEnabledAttribute as String, true)
            if title == mark { b.setAttribute(item, "AXMenuItemMarkChar", "✓") }
            if let identifier { b.setAttribute(item, kAXIdentifierAttribute as String, identifier) }
            on(item) { [unowned self] _ in pressed.append(title); close(); choose(title) }
            return item
        }
        b.setChildren(menu, content.map { title, below in
            let entry = item(title)
            if !below.isEmpty { let sub = make(kAXMenuRole as String); b.setChildren(sub, below.map(item)); b.setChildren(entry, [sub]) }
            return entry
        })
        on(menu) { if $0 == kAXCancelAction as String { close() } }
        b.setChildren(host, old + [menu])
    }

    private func openEditor(_ plugin: String, on track: String) {
        if firstOpenDoesNothing { firstOpenDoesNothing = false; return }
        let editor = make(kAXWindowRole as String), popup = make(kAXPopUpButtonRole as String), close = make(kAXButtonRole as String, "닫기")
        b.setAttribute(editor, kAXSubroleAttribute as String, kAXDialogSubrole as String)
        b.setAttribute(editor, kAXTitleAttribute as String, track)
        b.setAttribute(popup, kAXHelpAttribute as String, "사이드 체인 팝업 메뉴. 사이드 체인 소스를 선택합니다.")
        b.setAttribute(popup, kAXValueAttribute as String, "내부")   // stays, as Logic's does
        let names = [plugin, track].map { name in let text = make(kAXStaticTextRole as String); b.setAttribute(text, kAXValueAttribute as String, name); return text }
        on(popup) { [unowned self] _ in
            let echo = sideChain == "내부" ? [] : [(sideChain, [String]())]
            openMenu(under: popup, echo + [("내부", [])] + sideChainEntries, mark: sideChain) { if !self.deaf { self.sideChain = $0 } }
        }
        b.setAttribute(editor, kAXCloseButtonAttribute as String, close)
        on(close) { [unowned self] _ in b.setAttribute(app, kAXWindowsAttribute as String, [window]) }
        b.setChildren(editor, [close, make(kAXCheckBoxRole as String, "바이패스")] + (hasSideChain ? [popup] : []) + names)
        b.setAttribute(app, kAXWindowsAttribute as String, [editor, window])
    }
    var editorIsOpen: Bool { (b.attributeValue(app, kAXWindowsAttribute as String) as? [AXUIElement])?.count == 2 }
    var openMenus: Int { b.makeAXRuntime().children(area).filter { b.attributeValue($0, kAXRoleAttribute as String) as? String == kAXMenuRole as String }.count }

    var runtime: AXLogicProElements.Runtime {
        b.makeLogicRuntime(appElement: app, setAttributeHandler: { [self] element, attribute, value in
            if let (strip, send) = levelOf[b.elementID(element)], attribute == kAXValueAttribute as String {
                let old = strips[strip].sends[send].level, goal = (value as? NSNumber)?.doubleValue ?? 0
                let new = Double(old) < goal ? old + 1 : (Double(old) > goal ? old - 1 : old)
                quietly { strips[strip].sends[send].level = new }
                setLevel(element, new)
                return true
            }
            if attribute == kAXFocusedAttribute as String { b.setAttribute(app, kAXFocusedUIElementAttribute as String, element); return true }
            if attribute == kAXSelectedChildrenAttribute as String { b.setAttribute(element, attribute, value as? [AXUIElement] ?? []); return true }
            if !renameWorks, b.attributeValue(element, kAXRoleAttribute as String) as? String == kAXTextFieldRole as String { return false }
            b.setAttribute(element, attribute, value)
            return true
        }, performActionHandler: { [self] element, action in
            actions[b.elementID(element)]?(action)
            return false   // AX answers -25204 to presses that worked
        })
    }
    /// A knob moves without a redraw.
    private func quietly(_ change: () -> Void) {
        let children = b.makeAXRuntime().children(area)
        change()
        b.setChildren(area, children)
        elements = children
    }
}

@Suite("#967 a track's return: made, found again, taken back", .serialized)
struct Issue967AuxBusTests {
    private let timing = AccessibilityChannel.MixerPopupTiming(popup: 0.2, landing: 0.4, poll: 0.001)
    private func object(_ result: ChannelResult) throws -> [String: Any] { try #require(sharedJSONObject(result.message)) }
    private func ensure(_ f: FakeMixer, _ kept: AuxBusReceipts, _ params: [String: String] = [:]) async throws -> [String: Any] {
        try object(await AccessibilityChannel.ensureAuxBus(params: ["track": "0"].merging(params) { $1 }, runtime: f.runtime, timing: timing, receipts: kept))
    }
    private func remove(_ f: FakeMixer, _ kept: AuxBusReceipts, _ made: [String: Any]) async throws -> [String: Any] {
        try object(await AccessibilityChannel.removeAuxBus(params: ["receipt": try #require(made["receipt"] as? String)], runtime: f.runtime, timing: timing, receipts: kept))
    }

    @Test func aSendGetsAFreeBusItsAuxANameAndALevelAndIsTakenBack() async throws {
        let f = FakeMixer(), kept = AuxBusReceipts()
        f.strips[1].sends = [.init(label: "버스 1", level: 1)]   // a bus somebody feeds, without a reader
        let r = try await ensure(f, kept, ["name": "Reverb", "level_db": "-6.0"])
        #expect(r["state"] as? String == "A", "\(r)")
        #expect(r["bus"] as? Int == 2)
        let reused = try #require(r["reused"] as? Bool)
        #expect(!reused)
        #expect(r["send_level_db"] as? String == "-6.0")
        #expect((r["created_aux"] as? [String: Any])?["name"] as? String == "Reverb")
        #expect(f.strips.map(\.name) == ["오디오 1", "오디오 2", "Reverb", "Stereo Out"])
        #expect(f.openMenus == 0)

        let again = try await ensure(f, kept, ["name": "Reverb"])
        #expect(again["state"] as? String == "A")
        let changed = try #require(again["changed"] as? Bool)
        #expect(!changed)
        let againAttempted = try #require(again["write_attempted"] as? Bool)
        #expect(!againAttempted)
        #expect(f.strips.count == 4)

        let other = try await ensure(f, kept, ["track": "1", "name": "Reverb", "level_db": "-6.0"])
        #expect(other["state"] as? String == "A", "\(other)")
        let otherReused = try #require(other["reused"] as? Bool)
        #expect(otherReused)
        #expect(other["bus"] as? Int == 2)
        #expect(f.strips[1].sends.map(\.level) == [1, 2])   // its own knob, not the one of the older send
        #expect(f.strips.count == 4)
        // Somebody else feeds the bus now, so the first receipt takes nothing away.
        let refused = try await remove(f, kept, r)
        #expect(refused["state"] as? String == "C")
        #expect(f.strips.count == 4)
        let second = try await remove(f, kept, other)
        #expect(second["state"] as? String == "A", "\(second)")
        #expect(f.strips[1].sends.count == 1)

        let gone = try await remove(f, kept, r)
        #expect(gone["state"] as? String == "A", "\(gone)")
        let auxRemoved = try #require(gone["aux_removed"] as? Bool)
        #expect(auxRemoved)
        #expect(f.strips.map(\.name) == ["오디오 1", "오디오 2", "Stereo Out"])
        #expect(f.strips[0].sends.isEmpty)
        #expect(!f.asked)
        #expect(try await remove(f, kept, r)["state"] as? String == "C")
    }

    @Test func anOutputMakesASubgroupAndGoesBackToWhereItWas() async throws {
        let f = FakeMixer(), kept = AuxBusReceipts()
        let r = try await ensure(f, kept, ["via": "output", "bus": "5"])
        #expect(r["state"] as? String == "A", "\(r)")
        #expect(f.strips[0].output == "버스 5")
        #expect((r["created_aux"] as? [String: Any])?["strip_index"] as? Int == 2)
        #expect(try await remove(f, kept, r)["state"] as? String == "A")
        #expect(f.strips.count == 3)
        #expect(f.strips[0].output == "스테레오 출력")
    }

    @Test(arguments: ["volume", "name", "send", "plugin", "source", "track"])
    func whatTheUserChangedStays(_ change: String) async throws {
        let f = FakeMixer(), kept = AuxBusReceipts()
        let r = try await ensure(f, kept)
        #expect(r["state"] as? String == "A")
        switch change {
        case "volume": f.strips[2].volume = 100
        case "name": f.strips[2].name = "Mein Hall"
        case "send": f.strips[2].sends = [.init(label: "버스 8")]
        case "plugin": f.strips[2].plugins = ["ChromaVerb"]
        case "source": f.strips[0].sends[0].level = 2
        default: f.tracks.append("Aux 1")
        }
        let names = f.strips.map(\.name), sends = f.strips[0].sends.count, pressed = f.pressed.count
        let gone = try await remove(f, kept, r)
        #expect(gone["state"] as? String == "C", "\(gone)")
        let goneAttempted = try #require(gone["write_attempted"] as? Bool)
        #expect(!goneAttempted)
        #expect(f.strips.map(\.name) == names)
        #expect(f.strips[0].sends.count == sends)
        #expect(f.pressed.count == pressed)
    }

    @Test func theMixersViewIsWidenedAndPutBack() async throws {
        let f = FakeMixer(), kept = AuxBusReceipts()
        f.mode = "트랙"; f.offFilters = ["Aux"]
        #expect(try await ensure(f, kept)["state"] as? String == "A")
        #expect(f.mode == "트랙")
        #expect(f.offFilters == ["Aux"])
    }

    @Test func noFreeBusIsNamedWhileAStripDoesNotSayWhereItGoes() async throws {
        let f = FakeMixer(), kept = AuxBusReceipts()
        f.strips[1].sends = [.init(label: "Vocal Verb")]
        let r = try await ensure(f, kept)
        #expect(r["error"] as? String == "routing_dependency_unknown")
        #expect(f.pressed.isEmpty)
        #expect(try await ensure(f, kept, ["bus": "4"])["state"] as? String == "A")
    }

    @Test func aPressThatChangesNothingIsNotCalledDone() async throws {
        let f = FakeMixer(), kept = AuxBusReceipts()
        f.deaf = true
        let r = try await ensure(f, kept)
        #expect(r["state"] as? String == "B")
        #expect(r["receipt"] == nil)
    }

    @Test func aNameThatDoesNotTakeIsSaidAndTheReceiptStillWorks() async throws {
        let f = FakeMixer(), kept = AuxBusReceipts()
        f.renameWorks = false
        let r = try await ensure(f, kept, ["name": "Reverb"])
        #expect(r["state"] as? String == "B")
        #expect(r["not_done"] as? [String] == ["name"])
        #expect(try await remove(f, kept, r)["state"] as? String == "A")
    }

    @Test func nothingHappensWhileLogicPlays() async throws {
        let f = FakeMixer(), kept = AuxBusReceipts()
        f.b.setAttribute(f.play, kAXValueAttribute as String, 1)
        #expect(try await ensure(f, kept)["state"] as? String == "C")
        #expect(f.pressed.isEmpty)
    }

    @Test func aFreeBusIsReadByNobodyFedByNobodyAndUnnamed() {
        let strips = [AuxBus.Strip(name: "A", input: .noSlot, output: .destination("버스 1"), sends: []),
                      AuxBus.Strip(name: "B", input: .source("버스 2"), output: .destination("Stereo Output"), sends: [])]
        #expect(AuxBus.free(in: strips, offered: [(1, "버스 1"), (2, "버스 2 → B"), (3, "버스 3 → C"), (4, "버스 4")]) == 4)
        #expect(AuxBus.free(in: strips, offered: [(1, "버스 1")]) == nil)
    }
}

@Suite("#291 R4 the side chain of a plug-in", .serialized)
struct Issue291SideChainTests {
    private let timing = AccessibilityChannel.MixerPopupTiming(popup: 0.2, landing: 0.3, poll: 0.001)
    private func run(_ f: FakeMixer, _ params: [String: String] = [:], writing: Bool = true) async throws -> [String: Any] {
        let result = await AccessibilityChannel.sideChain(params: ["track": "0", "slot": "0", "plugin_name": "Compressor"].merging(params) { $1 },
                                                          writing: writing, runtime: f.runtime, timing: timing)
        return try #require(sharedJSONObject(result.message))
    }

    @Test(arguments: ["bus:7", "track:오디오 2", "input:1"])
    func aSourceIsChosenReadFromTheMenuAndPutBack(_ source: String) async throws {
        let f = FakeMixer()
        let r = try await run(f, ["source": source, "expected_current": "none"])
        #expect(r["state"] as? String == "A", "\(r)")
        #expect((r["after"] as? [String: Any])?["kind"] as? String == source.components(separatedBy: ":")[0])
        #expect(!f.editorIsOpen)
        let read = try await run(f, writing: false)
        #expect((read["source"] as? [String: Any])?["kind"] as? String == source.components(separatedBy: ":")[0])
        let repeated = try await run(f, ["source": source])
        let repeatedChanged = try #require(repeated["changed"] as? Bool)
        #expect(!repeatedChanged)
        #expect(try await run(f, ["source": "none"])["state"] as? String == "A")
        #expect(f.sideChain == "내부")
    }

    @Test func aSourceLogicDoesNotOfferIsRefusedWithTheOnesItDoes() async throws {
        let f = FakeMixer()
        let r = try await run(f, ["source": "bus:12"])
        #expect(r["error"] as? String == "element_not_found")
        #expect((r["offered"] as? [String])?.count == 4)
        #expect(f.sideChain == "내부")
        #expect(!f.editorIsOpen)
    }

    @Test func twoTracksOfOneNameAreNotChosenBetween() async throws {
        let f = FakeMixer()
        f.sideChainEntries = [("오디오", ["Drums (Audio 1)  (오디오 1)", "Drums (Audio 2)  (오디오 2)"])]
        #expect(try await run(f, ["source": "track:Drums"])["error"] as? String == "ambiguous_target_name")
    }

    @Test func aStaleExpectationAPressWithoutEffectAndAMissingPopUp() async throws {
        let f = FakeMixer()
        #expect(try await run(f, ["source": "bus:7", "expected_current": "input:1"])["error"] as? String == "stale_snapshot")
        f.deaf = true
        #expect(try await run(f, ["source": "bus:7"])["state"] as? String == "B")
        f.hasSideChain = false
        #expect(try await run(f, ["source": "bus:7"])["error"] as? String == "param_control_not_found")
        #expect(!f.editorIsOpen)
    }

    @Test func theSlotIsPressedAgainWhenTheFirstPressOpensNothing() async throws {
        let f = FakeMixer()
        f.firstOpenDoesNothing = true
        #expect(try await run(f, ["source": "bus:7"])["state"] as? String == "A")
        #expect(try await run(f, ["plugin_name": "Limiter", "source": "none"])["error"] as? String == "target_plugin_mismatch")
    }

    @Test func titlesAreReadAsLogicWritesThem() {
        #expect(SideChainSource.read("오디오 1 (Audio 1)  (오디오 1)") == .track("오디오 1"))
        #expect(SideChainSource.read("Vox (dry) (Audio 3)") == .track("Vox (dry)"))
        #expect(SideChainSource.read("Input 1  (입력 1)") == .input([1]))
        #expect(SideChainSource.read("Bus 7  (버스 7)") == .bus(7))
        #expect(SideChainSource.read("내부") == nil)
        for source in [SideChainSource.own, .bus(3), .input([1, 2]), .track("a:b")] { #expect(SideChainSource(token: source.token) == source) }
        #expect(SideChainSource.parse(.object(["kind": "bus"])).value == nil)
        #expect(SideChainSource.parse(.object(["kind": "track", "name": "Kick"])).value == .track("Kick"))
    }
}
