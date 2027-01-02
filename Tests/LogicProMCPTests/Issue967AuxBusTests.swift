@preconcurrency import ApplicationServices
import Foundation
import MCP
import Testing
@testable import LogicProMCP

/// A Mixer in memory that does what Logic 13.0 did in probe2-1223 (Korean): slot menus hang under the Mixer, a bus no
/// strip reads makes an Aux before Stereo Out, edits redraw the controls of retained strips, and Delete asks when the bus is still fed.
private final class FakeMixer: @unchecked Sendable {
    struct Send { var label: String; var level = 0 }
    struct Strip {
        var identity = UUID()
        var name: String, input: String?, output: String?, sends: [Send] = [], plugins: [String] = [], volume = 173.0, slots = true
    }
    static let levels = ["-∞", "-12.0", "-6.0", "0.0"]

    let b = FakeAXRuntimeBuilder()
    let app: AXUIElement, window: AXUIElement, area: AXUIElement, editButton: AXUIElement, toolbar: AXUIElement
    let play: AXUIElement
    var strips: [Strip] { didSet { if !quiet { draw() } } }
    private var quiet = false
    var mode = "모두" { didSet {
        if mode == "트랙" { tracksViews += 1 } else if let late = inputDrawnLate { inputDrawnLate = nil; strips[0].input = late }
        drawView()
    } }
    /// A strip out of view names its input only after the Mixer has shown all strips once.
    var inputDrawnLate: String?
    /// How often the Tracks view was reached, and how many readings of the selection come back empty after its return.
    var tracksViews = 0, lateSelectionReads = 0
    var offFilters: Set<String> = [] { didSet { drawView() } }
    /// Beside an open Browser Logic puts the view and the types into one nameless menu button.
    var narrow = false { didSet { drawView() } }
    var foldedFiltersOnly = false { didSet { drawView() } }
    var omitFoldedMIDI = false
    var hidden = false { didSet { drawView() } }
    private var wideToolbar: [AXUIElement] = []
    private var fold: AXUIElement!, pane: AXUIElement!, mixerBox: AXUIElement!, above: [AXUIElement] = []
    var tracks: [String] { didSet { drawTracks() } }
    /// What the press of a menu leaf leaves undone.
    var rebuildOnWrite = true
    var redrawOnViewChange = false
    var replaceKnobAfterFirstMove = false
    var levelTexts = FakeMixer.levels
    private var mixerReads = 0
    private(set) var readsAtMoves: [Int] = []

    var exposeOwnerIDs = false
    var extraPadding = 0 { didSet { draw() } }
    var changePeerOnDelete = false
    var deaf = false
    var ignoreFirstNameFocus = false
    var popupLeavesMixerFocused = false
    private(set) var tracksFocusWrites = 0
    private var editingName = false
    private(set) var lostEditor = false
    private(set) var nameFocusAttempts = 0
    var renameWorks = true
    var acknowledgeIgnoredName = false
    var moveSendDuringRename = false
    var addTrackOnCreation = false
    var omitAuxField: String?
    var identifyNewAux = true
    var newAuxOutput = "스테레오 출력"
    var editWhileDeleting = false
    var hideCheck = false
    var unreadableFilterMark = false
    var refuseFilter = false
    var redrawRestoredOutput = false
    var replaceOnUnlink = false
    var replaceOnCancel = false
    var menuChromeDecoy = false
    var playOnMenuOpen = false
    var deadlineAtMenu: (LateMenuClock, String)?
    private(set) var pressed: [String] = []
    private(set) var asked = false
    private var actions: [Int: (String) -> Void] = [:]
    private var next = 91_000
    private var stripElements: [UUID: AXUIElement] = [:]
    private var elements: [AXUIElement] = []
    private let rail: AXUIElement
    private var modes: [String: AXUIElement] = [:], filters: [String: AXUIElement] = [:]
    // Side chain window
    var sideChain = "내부"
    var loseOriginalAfterSelection = false
    var sideChainEntries: [(String, [String])] = [("오디오", ["오디오 1 (Audio 1)  (오디오 1)", "오디오 2 (Audio 2)  (오디오 2)"]),
                                                  ("버스", ["Bus 7  (버스 7)"]), ("입력", ["Input 1  (입력 1)"])]
    var hasSideChain = true
    var noSideChainPlugin: String?
    var firstOpenDoesNothing = false
    var redrawOpenButton = false
    var redrawSideSelector = false
    var replaceInsertOnOpen = false
    var insertPresses = 0
    private var clipped: [(item: AXUIElement, input: AXUIElement, output: AXUIElement)] = []
    private var redrawProfile: String?
    private(set) var stackScrolls: [String] = []
    var neverDraw: String?
    var bankSize = 25
    var inputOnlyGap = false
    /// The new Aux right of the view: a generic caption until Scroll To Outputs has shown it.
    private var newAux: (input: AXUIElement, output: AXUIElement)?
    private var newAuxDrawn = false

    private var anchored: Bool { redrawProfile?.hasPrefix("anchor") == true }

    private func positionBank(_ left: Int) {
        for (i, element) in elements.enumerated() {
            b.setAttribute(element, kAXPositionAttribute as String, axPoint(CGFloat(left + i * 73), 300))
            b.setAttribute(element, kAXSizeAttribute as String, axSize(73, 700))
        }
    }

    func simulateClippedRedraw(_ profile: String) {
        redrawProfile = profile
        if anchored { positionBank(-450) }
        if profile == "stack" {
            draw()
            b.setAttribute(app, kAXFrontmostAttribute as String, true)
            b.setAttribute(app, kAXFocusedWindowAttribute as String, window)
        }
        b.setAttribute(area, kAXPositionAttribute as String, axPoint(0, 300))
        b.setAttribute(area, kAXSizeAttribute as String, axSize(profile == "stack" ? CGFloat(bankSize * 73) : 1903, 700))
        let view = make(kAXMenuButtonRole as String, "View")
        b.setAttribute(view, kAXEnabledAttribute as String, true)
        if profile == "stack" { b.setActionNames(view, [kAXPressAction as String]) }
        wideToolbar.append(view)
        drawView()
        on(view) { [unowned self] _ in
            openMenu(under: view, [("Scroll To", ["Audio", "Outputs"])],
                     viewContainer: profile == "stack" ? pane : nil) { title in
                let audio = title == "Audio"
                if profile == "stack" {
                    self.stackScrolls.append(title)
                    self.positionBank(audio ? 0 : (self.bankSize - self.strips.count) * 73)
                    for (offset, row) in self.clipped.enumerated() {
                        let i = self.bankSize + offset
                        let strip = self.strips[i]
                        let shown = !audio && i >= self.strips.count - self.bankSize && strip.name != self.neverDraw
                        self.b.setAttribute(row.input, kAXDescriptionAttribute as String, shown ? (strip.input ?? "") : "")
                        self.b.setAttribute(row.output, kAXDescriptionAttribute as String, (shown || self.inputOnlyGap) ? (strip.output ?? "") : "output")
                    }
                    return
                }
                if self.anchored {
                    let origin = self.strips.count == 34 ? -523 : -450
                    self.positionBank(audio ? 0 : origin - (profile == "anchor_change" ? 1 : 0))
                }
                if !audio, let new = self.newAux, let strip = self.strips.first(where: { $0.input?.hasPrefix("버스") == true }) {
                    self.newAuxDrawn = true
                    self.b.setAttribute(new.input, kAXDescriptionAttribute as String, strip.input ?? "")
                    self.b.setAttribute(new.output, kAXDescriptionAttribute as String, strip.output ?? "")
                }
                for (i, row) in self.clipped.enumerated() {
                    let visible = audio && profile != "unread"
                        && !(profile == "unread_after_unlink" && self.routingSelections.count > 1)
                    let output = profile == "exposed_change" && i == 3 ? "Bus 5" : "스테레오 출력"
                    if !self.anchored {
                        self.b.setAttribute(row.item, kAXPositionAttribute as String, axPoint(CGFloat((i - (audio ? 0 : 5)) * 73), 300))
                    }
                    self.b.setAttribute(row.input, kAXDescriptionAttribute as String, visible ? "입력 1" : "")
                    self.b.setAttribute(row.output, kAXDescriptionAttribute as String, visible ? output : "output")
                }
            }
        }
    }
    var untitledSeparator = false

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
        b.setAttributeSettable(area, kAXSelectedChildrenAttribute as String, true)
        put(area, kAXLayoutAreaRole as String, "믹서"); put(rail, kAXGroupRole as String, "트랙 헤더")
        put(editButton, kAXMenuButtonRole as String); b.setAttribute(editButton, kAXTitleAttribute as String, "편집")
        actions[b.elementID(editButton)] = { [unowned self] _ in
            if editWhileDeleting { self.tracks.append("New automation") }
            openMenu(under: editButton, [("삭제", [])], identifier: "delete:") { _ in self.delete() }
        }
        let bar = make(kAXGroupRole as String, "컨트롤 막대"), record = make(kAXCheckBoxRole as String, "녹음")
        put(play, kAXCheckBoxRole as String, "재생")
        for box in [play, record] { b.setAttribute(box, kAXValueAttribute as String, 0) }
        mixerBox = make(kAXCheckBoxRole as String, "믹서")
        b.setAttribute(mixerBox, kAXIdentifierAttribute as String, "controlBar/mixerButton")
        on(mixerBox) { [unowned self] _ in hidden.toggle() }
        b.setChildren(bar, [play, record, mixerBox])
        for label in ["단일", "트랙", "모두"] {
            let radio = make(kAXRadioButtonRole as String, label)
            modes[label] = radio
            actions[b.elementID(radio)] = { [unowned self] _ in
                mode = label
                if redrawOnViewChange { redraw() }
            }
        }
        for label in ["오디오", "악기", "Aux", "버스", "입력", "출력", "마스터/VCA", "MIDI"] {
            let box = make(kAXCheckBoxRole as String, label)
            filters[label] = box
            actions[b.elementID(box)] = { [unowned self] _ in
                guard !refuseFilter else { return }
                offFilters.formSymmetricDifference([label])
            }
        }
        let radios = make(kAXRadioGroupRole as String), widths = make(kAXRadioGroupRole as String), boxes = make(kAXGroupRole as String)
        pane = make(kAXGroupRole as String, "믹서")
        b.setChildren(radios, ["단일", "트랙", "모두"].map { modes[$0]! })
        b.setChildren(boxes, ["오디오", "악기", "Aux", "버스", "입력", "출력", "마스터/VCA", "MIDI"].map { filters[$0]! })
        put(toolbar, kAXGroupRole as String, "믹서")
        let width = [1, 0].map { on -> AXUIElement in   // strip width: no description, as in Logic 13.0
            let button = make(kAXRadioButtonRole as String)
            b.setAttribute(button, kAXValueAttribute as String, on)
            return button
        }
        b.setChildren(widths, width)
        fold = make(kAXMenuButtonRole as String)
        on(fold) { [unowned self] _ in
            let types = ["오디오", "악기", "Aux", "버스", "입력", "출력", "마스터/VCA", "MIDI"]
            let entries = (foldedFiltersOnly ? [] : ["단일", "트랙", "모두"]) + types.filter { !omitFoldedMIDI || $0 != "MIDI" }
            openMenu(under: toolbar, entries.map { ($0, []) }, marks: Set(types.filter { !offFilters.contains($0) } + [mode])) { title in
                if types.contains(title) { self.offFilters.formSymmetricDifference([title]) } else { self.mode = title }
            }
        }
        wideToolbar = [editButton, radios, boxes, widths]
        b.setChildren(pane, [toolbar, area])
        put(window, kAXWindowRole as String)
        b.setAttribute(window, kAXSubroleAttribute as String, kAXStandardWindowSubrole as String)
        b.setAttribute(window, kAXTitleAttribute as String, "Aux.logicx - 트랙")
        b.setAttribute(window, kAXDocumentAttribute as String, "file:///tmp/Aux.logicx")
        let tracksGroup = make(kAXGroupRole as String)
        b.setChildren(tracksGroup, [rail])
        above = [bar, tracksGroup]
        b.setAttribute(app, kAXFocusedUIElementAttribute as String, pane!)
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
    func replaceHeader(_ index: Int) {
        var rows = b.makeAXRuntime().children(rail)
        rows[index] = make(kAXLayoutItemRole as String, "1개의 ‘\(tracks[index])’ 트랙")
        b.setChildren(rail, rows)
    }

    private func drawTracks() {
        b.setChildren(rail, tracks.map { make(kAXLayoutItemRole as String, "1개의 ‘\($0)’ 트랙") })
        setRail([])
    }

    var unreadableSelection = false
    var refuseIsolation = false
    var region: AXUIElement?
    var ignoreRegionToggle = false
    var toggleSelectsTrack = false
    var inverseClearsRegion = false
    var regionWrites = 0

    func selectRegionOnFourthTrack() {
        let content = make(kAXGroupRole as String, "Tracks contents")
        let item = make(kAXLayoutItemRole as String, "MIDI Take")
        region = item
        b.setAttribute(item, kAXSelectedAttribute as String, true)
        b.setAttribute(item, kAXHelpAttribute as String, "Region starts at 1 bars and ends at 2 bars, MIDI region.")
        b.setAttribute(item, kAXPositionAttribute as String, axPoint(240, 288))
        b.setAttribute(item, kAXSizeAttribute as String, axSize(320, 24))
        b.setChildren(content, [item])
        b.setAttribute(window, kAXPositionAttribute as String, axPoint(0, 0))
        b.setAttribute(window, kAXSizeAttribute as String, axSize(1200, 500))
        for (index, header) in b.makeAXRuntime().children(rail).enumerated() {
            b.setAttribute(header, kAXPositionAttribute as String, axPoint(0, CGFloat(100 + index * 60)))
            b.setAttribute(header, kAXSizeAttribute as String, axSize(200, 40))
            b.setChildren(header, [])
        }
        above.append(content)
        drawView()
    }

    var changePeerInsert = false
    private(set) var selectionWrites: [[Int]] = []
    private(set) var routingSelections: [[Int]] = []
    private(set) var menuSelections: [[Int]] = []
    private var selectedOwners: Set<UUID> = []

    private func setRail(_ indices: [Int]) {
        for (i, header) in b.makeAXRuntime().children(rail).enumerated() {
            b.setAttribute(header, kAXSelectedAttribute as String, indices.contains(i))
        }
    }

    var railSelection: [Int] {
        b.makeAXRuntime().children(rail).enumerated().compactMap { i, header in
            b.attributeValue(header, kAXSelectedAttribute as String) as? Bool == true ? i : nil
        }
    }

    func select(_ indices: [Int], rail: [Int]? = nil) {
        selectedOwners = Set(indices.map { strips[$0].identity })
        b.setAttribute(area, kAXSelectedChildrenAttribute as String, indices.map { elements[$0] })
        let headers = indices.compactMap { tracks.firstIndex(of: strips[$0].name) }
        if let rail { setRail(rail) }
        else if !headers.isEmpty || indices.isEmpty { setRail(headers) }
    }
    private func drawView() {
        for (label, radio) in modes { b.setAttribute(radio, kAXValueAttribute as String, label == mode ? 1 : 0) }
        for (label, box) in filters { b.setAttribute(box, kAXValueAttribute as String, offFilters.contains(label) ? 0 : 1) }
        var controls = wideToolbar
        if foldedFiltersOnly { controls[2] = fold }
        b.setChildren(toolbar, narrow ? [editButton, fold] + wideToolbar.suffix(1) : controls)
        b.setAttribute(mixerBox, kAXValueAttribute as String, hidden ? 0 : 1)
        b.setChildren(window, above + (hidden ? [] : [pane]))
    }

    // AX objects retire together. The strip model (including its owner) survives.
    private func retireDrawing() {
        for old in elements { b.setChildren(old, []) }
        stripElements.removeAll()
        levelOf.removeAll()
    }

    func redraw() {
        retireDrawing()
        draw()
    }

    func redrawPeer(_ index: Int) {
        b.setChildren(elements[index], [])
        stripElements.removeValue(forKey: strips[index].identity)
        draw()
    }

    func select(_ index: Int) {
        select([index])
    }

    var selection: [Int] {
        let selected = b.attributeValue(area, kAXSelectedChildrenAttribute as String) as? [AXUIElement] ?? []
        return selected.compactMap { item in elements.firstIndex { CFEqual($0, item) } }
    }

    private func draw() {
        let clipping = redrawProfile != nil && redrawProfile != "stack" && (strips.count == 34 || !clipped.isEmpty)
        clipped.removeAll()
        elements = strips.indices.map { index in
            let strip = strips[index], item = stripElements[strips[index].identity] ?? make(kAXLayoutItemRole as String, strip.name)
            stripElements[strip.identity] = item
            if exposeOwnerIDs { b.setAttribute(item, kAXIdentifierAttribute as String, strip.identity.uuidString) }
            b.setAttribute(item, kAXDescriptionAttribute as String, strip.name)
            let field = make(kAXTextFieldRole as String, "이름")
            b.setAttribute(field, kAXValueAttribute as String, strip.name)
            on(field) { [unowned self] action in
                guard action == kAXConfirmAction as String, renameWorks, let text = b.attributeValue(field, kAXValueAttribute as String) as? String else { return }
                b.setAttribute(app, kAXFocusedUIElementAttribute as String, pane!)
                if rebuildOnWrite { retireDrawing() }
                strips[index].name = text
                if moveSendDuringRename { strips[0].sends[0].level = 1 }
            }
            let fader = make(kAXSliderRole as String, "볼륨 페이더")
            b.setAttribute(fader, kAXValueAttribute as String, strip.volume)
            let peak = make(kAXButtonRole as String, "피크 레벨 측정기")
            b.setAttribute(peak, kAXValueAttribute as String, "\(next)")
            var children = [field, fader, peak]
            if strip.input?.hasPrefix("버스") == true {
                if identifyNewAux { b.setAttribute(item, kAXIdentifierAttribute as String, strip.identity.uuidString) }
                if omitAuxField != "format" {
                    let format = make(kAXButtonRole as String, "채널 모드")
                    b.setAttribute(format, kAXValueAttribute as String, "Stereo")
                    children.append(format)
                }
                if omitAuxField != "pan" {
                    let pan = make(kAXSliderRole as String, AXLocalePolicy.sliderPanHint.canonical)
                    b.setAttribute(pan, kAXValueAttribute as String, 0.0)
                    children.append(pan)
                }
                if omitAuxField == "volume" { children.remove(at: 1) }
            }
            if strip.slots {
                if let output = strip.output {
                    let slot = make(kAXButtonRole as String, output)
                    if clipping && index == 5 {
                        b.setAttribute(item, kAXPositionAttribute as String, axPoint(0, 300))
                        b.setAttribute(item, kAXSizeAttribute as String, axSize(73, 700))
                    }
                    if clipping && index == 5 && redrawProfile == "drawn_change" {
                        b.setAttribute(slot, kAXDescriptionAttribute as String, "Bus 5")
                    }
                    b.setAttribute(slot, kAXHelpAttribute as String, "출력 슬롯. 선택합니다.")
                    on(slot) { [unowned self] _ in openRoute(index, send: nil) }
                    children.append(slot)
                }
                if let input = strip.input {
                    let slot = make(kAXButtonRole as String, input)
                    if redrawProfile == "stack", index >= bankSize, let output = children.last {
                        clipped.append((item, slot, output))
                        b.setAttribute(slot, kAXDescriptionAttribute as String, "")
                        if !inputOnlyGap { b.setAttribute(output, kAXDescriptionAttribute as String, "output") }
                    }
                    if clipping, index < (anchored ? (strips.count == 34 ? 7 : 6) : 5), let output = children.last {
                        clipped.append((item, slot, output))
                        b.setAttribute(item, kAXPositionAttribute as String, axPoint(CGFloat((index - 5) * 73), 300))
                        b.setAttribute(item, kAXSizeAttribute as String, axSize(73, 700))
                        if index < 5 {
                            b.setAttribute(slot, kAXDescriptionAttribute as String, "")
                            b.setAttribute(output, kAXDescriptionAttribute as String, "output")
                        }
                    }
                    if clipping, redrawProfile == "new_undrawn", input.hasPrefix("버스"), let output = children.last {
                        newAux = (slot, output)
                        b.setAttribute(item, kAXPositionAttribute as String, axPoint(1950, 300))
                        b.setAttribute(item, kAXSizeAttribute as String, axSize(73, 700))
                        if !newAuxDrawn {
                            b.setAttribute(slot, kAXDescriptionAttribute as String, "")
                            b.setAttribute(output, kAXDescriptionAttribute as String, "output")
                        }
                    }
                    b.setAttribute(slot, kAXHelpAttribute as String, "입력 슬롯. 선택합니다.")
                    children.append(slot)
                }
                let height = (strips.map { $0.sends.count }.max() ?? 0) + 1 + extraPadding
                for _ in 0..<(height - strip.sends.count) {
                    let empty = make(kAXButtonRole as String, "보내기 버튼")
                    b.setAttribute(empty, kAXHelpAttribute as String, "센드 슬롯. 보냅니다.")
                    on(empty) { [unowned self] _ in openMenu(under: area, slotMenu(send: true)) { self.route(index, send: -1, to: $0) } }
                    children.append(empty)
                }
                var knobs: [AXUIElement] = []   // several sends: all groups, then all knobs
                for (number, send) in strip.sends.enumerated() {
                    let group = make(kAXGroupRole as String, send.label), bypass = make(kAXCheckBoxRole as String, "바이패스"), list = make(kAXButtonRole as String, "목록")
                    b.setAttribute(bypass, kAXValueAttribute as String, 0)
                    b.setChildren(group, [bypass, list])
                    on(list) { [unowned self] _ in openRoute(index, send: number) }
                    let knob = make(kAXSliderRole as String, "센드 노브")
                    b.setAttribute(knob, kAXHelpAttribute as String, "센드 레벨 노브. 설정합니다.")
                    b.setAttribute(knob, kAXMinValueAttribute as String, 0.0); b.setAttribute(knob, kAXMaxValueAttribute as String, Double(levelTexts.count - 1))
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
                    on(open) { [unowned self] _ in
                        insertPresses += 1
                        if replaceInsertOnOpen {
                            replaceInsertOnOpen = false
                            redrawPeer(index)
                            return
                        }
                        if redrawOpenButton {
                            redrawOpenButton = false
                            let fresh = make(kAXButtonRole as String, "열기")
                            b.setActionNames(fresh, [kAXPressAction as String])
                            b.setAttribute(fresh, kAXEnabledAttribute as String, false)
                            b.setChildren(slot, [bypass, fresh, list])
                            on(open) { _ in }
                            on(fresh) { [unowned self] _ in openEditor(plugin, on: strip.name) }
                            return
                        }
                        openEditor(plugin, on: strip.name)
                    }
                    children.append(slot)
                }
            }
            b.setChildren(item, children)
            return item
        }
        if clipping && anchored { positionBank(-431) }
        if redrawProfile == "stack" { positionBank(0) }
        b.setChildren(area, redrawOnViewChange && mode == "트랙" ? Array(elements.dropFirst()) : elements)
        // Redraw replaces handles, not the user's selection.
        let held = strips.indices.filter { selectedOwners.contains(strips[$0].identity) }
        b.setAttribute(area, kAXSelectedChildrenAttribute as String, held.map { elements[$0] })
    }
    private var levelOf: [Int: (Int, Int)] = [:]
    private func setLevel(_ knob: AXUIElement, _ level: Int) {
        b.setAttribute(knob, kAXValueAttribute as String, Double(level))
        b.setAttribute(knob, kAXValueDescriptionAttribute as String, levelTexts[level])
    }

    private func openRoute(_ index: Int, send: Int?) {
        let label = send.map { strips[index].sends[$0].label } ?? strips[index].output ?? ""
        var items = slotMenu(send: send != nil)
        let echo = items.flatMap { $0.1 }.first { $0.components(separatedBy: " → ")[0] == label } ?? "Stereo Output"
        items.insert((echo, []), at: 0)
        openMenu(under: area, items, mark: hideCheck ? nil : echo) { self.route(index, send: send, to: $0) }
        if index == 2, send == nil, let (clock, stage) = deadlineAtMenu, stage == "configure" { clock.expire() }
    }

    var swappedMenu = false
    private func slotMenu(send: Bool) -> [(String, [String])] {
        let busses = (1...20).map { bus in
            let reader = strips.first { $0.input == "버스 \(bus)" }
            return "버스 \(bus)" + (reader.map { " → \($0.name)" } ?? "")
        }
        let markers = send != swappedMenu ? ["센드 없음", "포스트 패닝", "포스트 페이더", "프리 페이더"] : ["출력 없음"]
        return markers.map { ($0, [String]()) } + [("출력", ["Stereo Output"]), ("버스", busses)]
    }
    private func route(_ index: Int, send: Int?, to title: String) {
        routingSelections.append(selection)
        if deaf { return }
        let label = title.components(separatedBy: " → ")[0]
        var now = strips
        if let send, title == "센드 없음" {
            now[index].sends.remove(at: send)
            if replaceOnUnlink { now[index].identity = UUID() }
        } else if let send { if send < 0 { now[index].sends.insert(.init(label: label), at: 0) } else { now[index].sends[send].label = label } }
        else { now[index].output = label == "Stereo Output" ? "스테레오 출력" : label }
        if label.hasPrefix("버스"), !now.contains(where: { $0.input == label }) {
            let count = now.filter { $0.name.hasPrefix("Aux") }.count
            if addTrackOnCreation { tracks.append("Added track") }
            let end = now.firstIndex { !$0.slots } ?? now.endIndex
            now.insert(.init(name: "Aux \(count + 1)", input: label, output: newAuxOutput), at: end)
        }
        if changePeerInsert { now[1].plugins = ["Compressor"] }
        if redrawRestoredOutput && label == "Stereo Output" {
            for i in strips.indices where i == index || !strips[i].slots { redrawPeer(i) }
        } else if rebuildOnWrite && !replaceOnUnlink { retireDrawing() }
        strips = now
        if popupLeavesMixerFocused { b.setAttribute(app, kAXFocusedUIElementAttribute as String, pane!) }
    }
    private func delete() {
        guard let chosen = b.attributeValue(area, kAXSelectedChildrenAttribute as String) as? [AXUIElement], chosen.count == 1,
              let index = elements.firstIndex(where: { CFEqual($0, chosen[0]) }) else { return }
        let input = strips[index].input
        if strips.contains(where: { $0.output == input || $0.sends.contains { $0.label == input } }) { asked = true; return }
        if rebuildOnWrite { retireDrawing() }
        strips.remove(at: index)
        if changePeerOnDelete { strips[1].output = "버스 8" }
    }

    private func openMenu(under host: AXUIElement, _ content: [(String, [String])], identifier: String? = nil, mark: String? = nil, marks: Set<String> = [],
                          viewContainer: AXUIElement? = nil, _ choose: @escaping (String) -> Void) {
        if CFEqual(host, area) { menuSelections.append(selection) }
        let menu = make(kAXMenuRole as String), old = b.makeAXRuntime().children(host)
        func close() { b.setChildren(host, b.makeAXRuntime().children(host).filter { !CFEqual($0, menu) }) }
        func item(_ title: String) -> AXUIElement {
            let item = make(kAXMenuItemRole as String)
            b.setAttribute(item, kAXTitleAttribute as String, title); b.setAttribute(item, kAXEnabledAttribute as String, true)
            if title == mark || marks.contains(title) { b.setAttribute(item, "AXMenuItemMarkChar", "✓") }
            if let identifier { b.setAttribute(item, kAXIdentifierAttribute as String, identifier) }
            on(item) { [unowned self] _ in pressed.append(title); close(); choose(title) }
            return item
        }
        let separators = untitledSeparator && !CFEqual(host, area) ? [make(kAXMenuItemRole as String)] : []
        b.setChildren(menu, separators + content.map { title, below in
            let entry = item(title)
            if !below.isEmpty {
                let sub = make(kAXMenuRole as String), leaves = below.map(item)
                if viewContainer != nil {
                    for leaf in leaves { b.setActionNames(leaf, [kAXPressAction as String]) }
                }
                b.setChildren(sub, leaves)
                b.setChildren(entry, [sub])
            }
            return entry
        })
        on(menu) { [unowned self] action in
            guard action == kAXCancelAction as String else { return }
            close()
            if replaceOnCancel, CFEqual(host, area) { strips[0].identity = UUID() }
        }
        if CFEqual(host, area) {
            if playOnMenuOpen { b.setAttribute(play, kAXValueAttribute as String, 1) }
            if menuChromeDecoy, let item = b.makeAXRuntime().children(menu).first {
                let decoy = make(kAXGroupRole as String, "컨트롤 막대")
                b.setChildren(decoy, [make(kAXCheckBoxRole as String, "재생")])
                b.setChildren(item, b.makeAXRuntime().children(item) + [decoy])
            }
        }
        b.setChildren(host, old + [menu])
        if let viewContainer {
            // View lists the root, but Logic reports the group two levels above View as its parent.
            b.setAttribute(menu, kAXParentAttribute as String, viewContainer)
            b.setActionNames(menu, [kAXCancelAction as String])
        }
        if let (clock, stage) = deadlineAtMenu {
            if stage == "delete" && identifier == "delete:" { clock.expire() }
            if ["connect", "disconnect"].contains(stage), CFEqual(host, area) { clock.expire() }
        }
    }

    func openEditor(_ plugin: String, on track: String) {
        if firstOpenDoesNothing { firstOpenDoesNothing = false; return }
        let editor = make(kAXWindowRole as String), popup = make(kAXPopUpButtonRole as String), close = make(kAXButtonRole as String, "닫기")
        b.setAttribute(editor, kAXSubroleAttribute as String, kAXDialogSubrole as String)
        b.setAttribute(editor, kAXTitleAttribute as String, track)
        b.setAttribute(popup, kAXHelpAttribute as String, "사이드 체인 팝업 메뉴. 사이드 체인 소스를 선택합니다.")
        b.setAttribute(popup, kAXValueAttribute as String, "내부")   // stays, as Logic's does
        let names = [plugin, track].map { name in let text = make(kAXStaticTextRole as String); b.setAttribute(text, kAXValueAttribute as String, name); return text }
        func bindSelector(_ popup: AXUIElement) {
            on(popup) { [unowned self] _ in
                let echo = sideChain == "내부" ? [] : [(sideChain, [String]())]
                openMenu(under: popup, echo + [("내부", [])] + sideChainEntries, mark: sideChain) { title in
                    if !self.deaf { self.sideChain = title }
                    if self.redrawSideSelector {
                        let next = self.make(kAXPopUpButtonRole as String)
                        self.b.setAttribute(next, kAXHelpAttribute as String, "사이드 체인 팝업 메뉴. 사이드 체인 소스를 선택합니다.")
                        self.b.setAttribute(next, kAXValueAttribute as String, "내부")
                        bindSelector(next)
                        self.b.setChildren(editor, self.b.makeAXRuntime().children(editor).map { CFEqual($0, popup) ? next : $0 })
                    }
                    if self.loseOriginalAfterSelection { self.sideChainEntries.removeAll { $0.0 == "버스" } }
                }
            }
        }
        bindSelector(popup)
        b.setAttribute(editor, kAXCloseButtonAttribute as String, close)
        on(close) { [unowned self] _ in b.setAttribute(app, kAXWindowsAttribute as String, [window]) }
        b.setChildren(editor, [close, make(kAXCheckBoxRole as String, "바이패스")] + (hasSideChain && plugin != noSideChainPlugin ? [popup] : []) + names)
        b.setAttribute(app, kAXWindowsAttribute as String, [editor, window])
    }
    var editorIsOpen: Bool { (b.attributeValue(app, kAXWindowsAttribute as String) as? [AXUIElement])?.count == 2 }
    var openMenus: Int {
        let ax = b.makeAXRuntime()
        return (ax.children(area) + ax.children(toolbar)).filter {
            b.attributeValue($0, kAXRoleAttribute as String) as? String == kAXMenuRole as String
        }.count
    }

    var runtime: AXLogicProElements.Runtime {
        guard redrawProfile == "stack" else { return plainRuntime }
        let base = plainRuntime
        return .init(logicProPID: base.logicProPID, ax: base.ax, executeAppleScript: base.executeAppleScript,
            onScreenWindowList: base.onScreenWindowList, postPopupMenuEscape: base.postPopupMenuEscape,
            focusedApplicationPID: base.logicProPID)
    }

    private var plainRuntime: AXLogicProElements.Runtime {
        b.makeLogicRuntime(appElement: app, attributeValueHandler: { [self] element, key in
            guard lateSelectionReads > 0, tracksViews > 1, CFEqual(element, area),
                  key == kAXSelectedChildrenAttribute as String else { return nil }
            lateSelectionReads -= 1
            return .some([AXUIElement]() as NSArray)
        }, attributeValueResultHandler: { [self] element, key in
            if unreadableSelection, CFEqual(element, area), key == kAXSelectedChildrenAttribute as String {
                return .failure(.init(raw: AXError.cannotComplete.rawValue))
            }
            if lateSelectionReads > 0, tracksViews > 1, CFEqual(element, area), key == kAXSelectedChildrenAttribute as String {
                lateSelectionReads -= 1
                return .success([AXUIElement]() as CFArray)
            }
            // Logic's Mixer pane has none of the attributes of a text field, and says so.
            if redrawProfile == "stack", CFEqual(element, pane),
               [kAXValueAttribute, kAXSelectedTextAttribute, kAXNumberOfCharactersAttribute,
                kAXInsertionPointLineNumberAttribute].contains(where: { $0 as String == key }) {
                return .failure(.init(raw: AXError.attributeUnsupported.rawValue))
            }
            // Reproduce focus.log: a census while the name editor is open
            // transfers focus to the header controls before the setter runs.
            if editingName && (CFEqual(element, window) || CFEqual(element, play)) {
                lostEditor = true
                b.setAttribute(app, kAXFocusedUIElementAttribute as String, play)
            }
            guard unreadableFilterMark, key == "AXMenuItemMarkChar",
                  b.attributeValue(element, kAXTitleAttribute as String) as? String == "Aux" else { return nil }
            return .failure(.init(raw: AXError.cannotComplete.rawValue))
        }, childrenHandler: { [self] element in
            if CFEqual(element, area) { mixerReads += 1 }
            return nil
        }, childrenResultHandler: { [self] element in
            if CFEqual(element, area) { mixerReads += 1 }
            return nil
        }, setAttributeHandler: { [self] element, attribute, value in
            if let (strip, send) = levelOf[b.elementID(element)], attribute == kAXValueAttribute as String {
                let old = strips[strip].sends[send].level, goal = (value as? NSNumber)?.doubleValue ?? 0
                let new = Double(old) < goal ? old + 1 : (Double(old) > goal ? old - 1 : old)
                quietly { strips[strip].sends[send].level = new }
                readsAtMoves.append(mixerReads)
                setLevel(element, new)
                if replaceKnobAfterFirstMove && readsAtMoves.count == 1 { draw() }
                return true
            }
            if attribute == kAXFocusedAttribute as String {
                if b.attributeValue(element, kAXRoleAttribute as String) as? String == kAXTextFieldRole as String {
                    nameFocusAttempts += 1
                    let focused: AXUIElement? = AXHelpers.getAttribute(app, kAXFocusedUIElementAttribute as String, runtime: b.makeAXRuntime())
                    if focused.map({ CFEqual($0, pane) }) == true || (ignoreFirstNameFocus && nameFocusAttempts == 1) {
                        return true
                    }
                }
                let role = b.attributeValue(element, kAXRoleAttribute as String) as? String
                editingName = role == kAXTextFieldRole as String
                if role == kAXGroupRole as String && !CFEqual(element, pane) { tracksFocusWrites += 1 }
                b.setAttribute(app, kAXFocusedUIElementAttribute as String, element)
                return true
            }
            if attribute == kAXSelectedChildrenAttribute as String, CFEqual(element, area) {
                let rows = (value as? [AXUIElement] ?? []).compactMap { child in elements.firstIndex { CFEqual(child, $0) } }
                if let region, !toggleSelectsTrack || regionWrites == 0 || inverseClearsRegion {
                    b.setAttribute(region, kAXSelectedAttribute as String, false)
                }
                selectionWrites.append(rows)
                if !refuseIsolation { select(rows) }
                return true
            }
            if let region, CFEqual(element, region), attribute == kAXSelectedAttribute as String {
                regionWrites += 1
                if toggleSelectsTrack { select(3) }
                if !ignoreRegionToggle { b.setAttribute(region, attribute, !(b.attributeValue(region, attribute) as? Bool ?? false)) }
                return true
            }
            if !renameWorks, b.attributeValue(element, kAXRoleAttribute as String) as? String == kAXTextFieldRole as String {
                return acknowledgeIgnoredName
            }
            b.setAttribute(element, attribute, value)
            return true
        }, performActionHandler: { [self] element, action in
            if redrawProfile == "stack" {
                guard b.makeAXRuntime().actionNames(element).contains(action),
                      let perform = actions[b.elementID(element)] else { return false }
                perform(action)
                return true
            }
            if action == kAXConfirmAction as String { editingName = false }
            actions[b.elementID(element)]?(action)
            return false   // AX answers -25204 to presses that worked
        })
    }
    /// A knob moves without a redraw.
    private func quietly(_ change: () -> Void) {
        quiet = true
        change()
        quiet = false
    }
}

@Suite("#967 a track's return: made, found again, taken back", .serialized)
struct Issue967AuxBusTests {
    @Test func twoFifteenStripBanksLeaveMiddleInputsUnread() async throws {
        let names = (0..<62).map { "Track \($0)" }
        let rows = names.map { FakeMixer.Strip(name: $0, input: "입력 1", output: "스테레오 출력") }
        let f = FakeMixer(tracks: names, strips: rows)
        f.bankSize = 15
        f.inputOnlyGap = true
        f.select(0)
        f.simulateClippedRedraw("stack")
        var restoration = AccessibilityChannel.StackRestoration()
        let reading = await OperationTraceContext.$current.withValue(.init(mutationGateAcquired: true)) {
            await AccessibilityChannel.stackDrawing(f.runtime, owner: f.window, restoration: &restoration, timing: timing)
        }
        let drawing = try #require(reading)
        #expect(restoration.restored)
        #expect(restoration.unverified == Array(names[15..<47]))
        #expect(AccessibilityChannel.commonStackOutput(names: Array(names[30...31]), routes: drawing.routes) != nil)
        #expect(!AuxBus.allocationReadable(drawing.routes, source: 0))
        #expect(f.stackScrolls == ["Outputs", "Audio"])
        #expect(f.selectionWrites.isEmpty && f.routingSelections.isEmpty)
    }

    @Test(arguments: ["complete", "unreadBefore", "unreadAfter"])
    func wideSummingStackReadsEachBoundaryOnce(profile: String) async throws {
        let names = (1...40).map { "Track \($0)" }
        let rows = names.map { FakeMixer.Strip(name: $0, input: "입력 1", output: "스테레오 출력") }
        let f = FakeMixer(tracks: names, strips: rows)
        f.select(0)
        f.simulateClippedRedraw("stack")
        if profile == "unreadBefore" { f.neverDraw = names[32] }
        var restoration = AccessibilityChannel.StackRestoration()
        // A scroll belongs to an admitted command: it needs the gate.
        func drawing() async -> AuxBus.Drawing? {
            await OperationTraceContext.$current.withValue(.init(mutationGateAcquired: true)) {
                await AccessibilityChannel.stackDrawing(f.runtime, owner: f.window, restoration: &restoration, timing: timing)
            }
        }
        let first = await drawing()
        let trip = ["Outputs", "Audio"]
        #expect(f.stackScrolls == trip)
        #expect(restoration.restored)
        if profile == "unreadBefore" {
            let partial = try #require(first)
            #expect(AccessibilityChannel.commonStackOutput(names: [names[32]], routes: partial.routes) == nil)
            let reply = restoration.reporting(.error("{}"))
            let body = try #require(SagaWire.jsonObject(reply.message) as? [String: Any])
            #expect(body["unverified_strips"] as? [String] == ["Track 33"])
            #expect(f.routingSelections.isEmpty)
            return
        }
        let before = try #require(first)
        var created = rows
        for i in 36..<40 { created[i].output = "버스 7" }
        created.insert(.init(name: "Sum", input: "버스 7", output: "스테레오 출력"), at: 36)
        f.strips = created
        f.tracks = created.map(\.name)
        f.select(Array(36...40))
        if profile == "unreadAfter" { f.neverDraw = "Sum" }
        let second = await drawing()
        if profile == "unreadAfter" {
            let partial = try #require(second)
            #expect(AccessibilityChannel.stackReceiver(before: before.routes, after: partial.routes, bus: 7,
                name: "Sum", sources: Array(names.suffix(4))) == nil)
            #expect(restoration.unverified == ["Sum"])
            #expect(f.stackScrolls == trip + trip)
            #expect(f.strips.count == 41)
            return
        }
        let after = try #require(second)
        #expect(AccessibilityChannel.stackReceiver(before: before.routes, after: after.routes, bus: 7,
            name: "Sum", sources: Array(names.suffix(4))) == 36)
        #expect(after.follows(before, inserted: 36))
        #expect(f.stackScrolls == trip + trip)
        #expect(f.selection == Array(36...40))
        #expect(f.selectionWrites.isEmpty)
        let held = try #require(AccessibilityChannel.StackSelection(mixer: f.area, runtime: f.runtime))
        f.select(Array(36...39))
        #expect(!held.selectionsMatch(f.runtime))
        f.select(Array(36...40))
        var surface = AXTrackStackSurface(runtime: f.runtime)
        surface.drawnPeers = restoration.drawnPeers
        let rail = f.tracks.map { TrackStackRow(name: $0, isStackHeader: $0 == "Sum") }
        let local = try #require(surface.routes(for: rail, range: rail.indices))
        #expect(local == after.routes)
        let inverse = await drawing()
        let fresh = try #require(inverse)
        #expect(fresh.routes == after.routes)
        #expect(fresh.follows(after))
        #expect(restoration.restored)
        let threeTrips = Array(repeating: trip, count: 3).flatMap { $0 }
        #expect(f.stackScrolls == threeTrips)
        f.strips = rows
        f.tracks = names
        f.select(0)
        let returned = await drawing()
        let restored = try #require(returned)
        #expect(restored.routes == before.routes)
        #expect(restored.follows(after, deleted: 36))
        let fourTrips = Array(repeating: trip, count: 4).flatMap { $0 }
        #expect(f.stackScrolls == fourTrips)
    }

    @Test func allocationUsesOnlyDrawnRoutesFromTheSameStrip() {
        let empty = [SendSlotObservation(ordinal: 0, state: .observedEmpty)]
        let missing = AuxBus.Strip(name: "Peer", input: .unreadable, output: .destination("output"), sends: empty)
        let shown = AuxBus.Strip(name: "Peer", input: .source("Bus 7"), output: .destination("Stereo Output"), sends: empty)
        var bad = shown
        bad.output = .unreadable
        let element = FakeAXRuntimeBuilder().element(967)
        var peers = AccessibilityChannel.AuxPeers()
        let edge = AuxBus.Strip(name: "Edge", input: .unreadable, output: shown.output, sends: empty)
        let outputOnly = AuxBus.Strip(name: "Click", input: .noSlot, output: .destination("sortie"), sends: empty)
        #expect(AccessibilityChannel.AuxPeers.undrawnRoutes([shown, missing, edge, outputOnly]) == [1, 2, 3])
        #expect(AccessibilityChannel.AuxPeers.undrawnRoutes([bad, missing]) == [1])
        peers.observeDrawn(missing, at: 1, element: element, original: missing)
        #expect(peers.rows.isEmpty)
        peers.observeDrawn(shown, at: 1, element: element, original: missing)
        #expect(peers.rows[1]?.baseline.inputBus == 7)
        #expect(peers.shownRoute(missing, on: element) == shown)
        // The main strip of a new folder says its old name until it is drawn. Another strip's name is no new name.
        let old = AuxBus.Strip(name: "Sub 1", input: .unreadable, output: .destination("output"), sends: empty)
        var folder = AccessibilityChannel.AuxPeers()
        folder.observeDrawn(shown, at: 2, element: element, original: old, names: ["Sub 1", "A"])
        #expect(folder.valid && folder.rows[2]?.baseline == shown)
        folder = AccessibilityChannel.AuxPeers()
        folder.observeDrawn(shown, at: 2, element: element, original: old, names: ["Sub 1", "Peer"])
        #expect(!folder.valid)
        // A strip at the edge first lacks its input only, and out of the view its output too.
        var fading = AccessibilityChannel.AuxPeers()
        let half = AuxBus.Strip(name: "Peer", input: .unreadable, output: shown.output, sends: empty)
        fading.observeDrawn(missing, at: 0, element: element, original: half)
        #expect(fading.valid && fading.rows.isEmpty)
        #expect(AccessibilityChannel.AuxPeers.lostDrawing(missing, of: shown) && !AccessibilityChannel.AuxPeers.lostDrawing(shown, of: missing))
        #expect(peers.shownRoute(edge, on: element) == edge)
        #expect(peers.shownRoute(missing, on: FakeAXRuntimeBuilder().element(968)) == missing)
        // Each view draws elements of its own: one strip of that name is enough, two or another reading are not.
        let elsewhere = FakeAXRuntimeBuilder().element(968)
        peers.holdCensus([shown, shown])
        #expect(peers.shownRoute(missing, on: FakeAXRuntimeBuilder().element(968)) == missing)
        var census = AccessibilityChannel.AuxPeers()
        census.holdCensus([shown, bad])
        #expect(census.shownRoute(missing, on: elsewhere) == missing)
        census.holdCensus([shown])
        #expect(census.shownRoute(missing, on: elsewhere) == shown)
        let rerouted = AuxBus.Strip(name: "Peer", input: .unreadable, output: .destination("Bus 3"), sends: empty)
        #expect(census.shownRoute(rerouted, on: elsewhere) == rerouted)
        var changed = shown
        changed.output = .destination("Bus 3")
        peers.observeDrawn(changed, at: 1, element: element, original: missing)
        #expect(!peers.valid)
    }

    @Test func passiveAllocationNamesOnlyUnreadRoutes() {
        var row = ChannelStripState(trackIndex: 0)
        row.name = "Source"
        row.inputObservation = .init(state: .noSlot, source: nil)
        row.outputObservation = .init(state: .observedDestination, destination: "Stereo Out")
        row.sendSlots = []
        row.sendEvidence = .init(slots: [], clusters: [])
        #expect(ApprovedSessionRepair.proposedOutput(row, checked: [], passive: true) == .stereoOutput)
        #expect(ApprovedSessionRepair.proposedOutput(row, checked: [], passive: false) == nil)
        #expect(ApprovedSessionRepair.unreadAllocationRows([row]).isEmpty)
        var clipped = row
        clipped.name = "Peer"
        clipped.outputObservation = .init(state: .observedDestination, destination: "output")
        #expect(ApprovedSessionRepair.unreadAllocationRows([row, clipped]).isEmpty)
        clipped.inputObservation = .init(state: .unreadable, source: nil)
        #expect(ApprovedSessionRepair.unreadAllocationRows([row, clipped]) == ["Peer"])
    }

    private let timing = AccessibilityChannel.MixerPopupTiming(popup: 0.2, landing: 0.4, poll: 0.001)
    private func request(_ f: FakeMixer, _ journal: SagaJournal, _ params: [String: Value],
                         removing: Bool = false, epoch: UInt64 = 0, compensatingRepair: Bool = false, strictSettings: Bool = false,
                         deadline: ContinuousClock.Instant? = nil,
                         cancelled: @escaping @Sendable () -> Bool = { false }) async throws -> [String: Any] {
        let args = params.compactMapValues { $0.stringValue }
        let gate = LogicMutationGate()
        let claim = try #require(gate.tryAcquire(operation: "967-aux-bus"))
        defer { gate.release(claim) }
        let context = OperationTraceContext(mutationGateAcquired: true, ownsGate: { gate.stillOwns(claim) },
                                            deadline: deadline, cancellationRequested: cancelled)
        let result = await OperationTraceContext.$current.withValue(context) {
            await MixerDispatcher.auxRequest(removing ? "remove_aux_bus_verified" : "ensure_aux_bus_verified",
                                             params, journal, projectEpoch: epoch) {
                if removing {
                    return toolTextResult(await AccessibilityChannel.removeAuxBus(params: args, runtime: f.runtime,
                        timing: timing, compensatingRepair: compensatingRepair))
                }
                return toolTextResult(await AccessibilityChannel.ensureAuxBus(params: args, runtime: f.runtime, timing: timing, requireInitialSettings: strictSettings))
            }
        }
        guard case .text(let raw, _, _)? = result.content.first else { throw CocoaError(.coderReadCorrupt) }
        return try #require(sharedJSONObject(raw))
    }

    private func approve(_ preview: [String: Any], _ params: [String: Value]) throws -> [String: Value] {
        var approved = params
        approved["confirmed"] = .bool(true)
        approved["allow_create_aux"] = .bool(true)
        for key in ["idempotency_key", "confirmed_plan_hash"] {
            approved[key] = .string(try #require(preview[key] as? String))
        }
        return approved
    }

    private func ensure(_ f: FakeMixer, _ kept: SagaJournal, _ params: [String: String] = [:], strictSettings: Bool = false) async throws -> [String: Any] {
        let args = ["track": "0"].merging(params) { $1 }.mapValues { Value.string($0) }
        let preview = try await request(f, kept, args)
        guard preview["outcome"] as? String == "preview" else { return preview }
        return try await request(f, kept, approve(preview, args), strictSettings: strictSettings)
    }
    private func remove(_ f: FakeMixer, _ kept: SagaJournal, _ made: [String: Any]) async throws -> [String: Any] {
        let id = try #require(made["receipt"] as? String)
        return try await request(f, kept, ["receipt": .string(id), "confirmed": .bool(true)], removing: true)
    }

    @Test func heldSourceWithIdenticalUnrelatedRoutes() async throws {
        let f = FakeMixer()
        f.strips.insert(.init(name: "오디오 2", input: "입력 1", output: "스테레오 출력"), at: 2)
        let strip = try #require(f.b.makeAXRuntime().children(f.area).first)
        let owner = AXMixerStripBinding.Binding(window: f.window, mixer: f.area,
            strip: strip, document: "file:///tmp/Aux.logicx")
        let journal = SagaJournal()
        let args: [String: Value] = ["target_ref": .string("mix_test")]
        let made = try await AXMixerStripBinding.$current.withValue(owner) {
            let preview = try await request(f, journal, args)
            return try await request(f, journal, approve(preview, args))
        }
        #expect(made["state"] as? String == "A")
        #expect(f.strips[0].sends.count == 1)
        #expect(f.strips[1].sends.isEmpty && f.strips[2].sends.isEmpty)
    }

    @Test(arguments: ["unchanged", "source", "hidden_peer"])
    func physicalReferenceSurvivesOurTwoViewChangesOnlyWithTheSameContent(_ change: String) async throws {
        let changed = change != "unchanged"
        let f = FakeMixer(), journal = SagaJournal()
        f.mode = "트랙"
        f.redrawOnViewChange = true
        f.redraw()
        let strip = try #require(f.b.makeAXRuntime().children(f.area).first)
        let owner = AXMixerStripBinding.Binding(window: f.window, mixer: f.area, strip: strip,
                                                document: "file:///tmp/Aux.logicx")
        let args: [String: Value] = ["target_ref": .string("mix_test")]
        let preview = try await AXMixerStripBinding.$current.withValue(owner) {
            try await request(f, journal, args)
        }
        #expect(preview["mixer_strip_index"] as? Int == 1, "\(preview)")
        #expect(f.mode == "트랙")
        #expect(owner.currentIndex(runtime: f.runtime) == nil)
        if changed { f.strips[change == "source" ? 1 : 0].name = "Other" }
        let approved = try approve(preview, args)
        let result = try await AXMixerStripBinding.$current.withValue(owner) {
            try await request(f, journal, approved)
        }
        #expect(result["state"] as? String == (changed ? "C" : "A"), "\(result)")
        #expect(f.strips[0].sends.isEmpty)
        #expect(f.strips[1].sends.count == (changed ? 0 : 1))
        #expect(f.mode == "트랙")
    }

    @Test(arguments: ["toggle", "ignored", "selectsTrack", "clearedAgain"])
    func auxReturnsRegionOnAnotherTrack(effect: String) async throws {
        let ignored = effect == "ignored"
        let names = ["오디오 1", "오디오 2", "오디오 3", "오디오 4"]
        let f = FakeMixer(tracks: names, strips: names.map {
            FakeMixer.Strip(name: $0, input: "입력 1", output: "스테레오 출력")
        } + [.init(name: "Stereo Out", input: nil, output: nil, slots: false)])
        let journal = SagaJournal()
        f.select(2)
        f.selectRegionOnFourthTrack()
        f.ignoreRegionToggle = ignored
        f.inverseClearsRegion = effect == "clearedAgain"
        f.toggleSelectsTrack = effect == "selectsTrack" || f.inverseClearsRegion
        let args: [String: Value] = ["track": .string("0"), "name": .string("Hall"), "level_db": .string("-6.0")]
        let preview = try await request(f, journal, args)
        #expect(f.regionWrites == 0 && f.selectionWrites.isEmpty)
        let made = try await request(f, journal, approve(preview, args))
        #expect(made["state"] as? String == "A")
        #expect(f.selection == [2] && f.railSelection == [2])
        #expect(f.regionWrites == 1)
        let regions = try #require(made["region_selection_restored"] as? Bool)
        let all = try #require(made["selection_restored"] as? Bool)
        let expected = !ignored && !f.inverseClearsRegion
        #expect(regions == expected && all == expected)
        let item = try #require(f.region)
        let actual = try #require(f.b.attributeValue(item, kAXSelectedAttribute as String) as? Bool)
        #expect(actual == expected)
    }

    @Test(arguments: [false, true])
    func isolateOnceAcrossAuxCreationAndRemoval(divergent: Bool) async throws {
        let f = FakeMixer(), journal = SagaJournal()
        let group = [0, 1], original = divergent ? [0] : group
        f.hidden = true
        f.select(group, rail: original)
        let args: [String: Value] = ["track": .string("0"), "name": .string("Hall"), "level_db": .string("-6.0")]
        let preview = try await request(f, journal, args)
        #expect(f.selectionWrites.isEmpty && f.routingSelections.isEmpty)
        #expect(f.menuSelections == [group])
        let made = try await request(f, journal, approve(preview, args))
        #expect(made["state"] as? String == "A", "\(made)")
        #expect(f.selectionWrites == (divergent ? [[0]] : [[0], group]))
        #expect(f.hidden && f.selection == original && f.railSelection == original)
        do {
            let held = (made["selection_restored"] as? Bool) == !divergent
            #expect(held)
        }
        f.select(group, rail: original)
        let gone = try await remove(f, journal, made)
        #expect(gone["state"] as? String == "A", "\(gone)")
        #expect(f.routingSelections == [[0], [0]])
        #expect(f.menuSelections.dropFirst().allSatisfy { $0 == [0] })
        do {
            let held = (gone["selection_restored"] as? Bool) == !divergent
            #expect(held)
        }
        #expect(f.hidden && f.selection == original && f.railSelection == original)
    }

    @Test(arguments: [false, true])
    func auxIsolationRefusalKeepsApprovalAndReceipt(unreadable: Bool) async throws {
        let f = FakeMixer(), journal = SagaJournal()
        f.select([0, 1])
        let args: [String: Value] = ["track": .string("0"), "via": .string("output")]
        let approved = try approve(await request(f, journal, args), args)
        let previews = f.menuSelections
        f.unreadableSelection = unreadable
        f.refuseIsolation = !unreadable
        let refused = try await request(f, journal, approved)
        #expect(refused["state"] as? String == "C")
        do {
            let held = refused["write_attempted"] as? Bool == false
            #expect(held)
        }
        #expect(f.pressed.isEmpty && f.routingSelections.isEmpty && f.menuSelections == previews)
        f.unreadableSelection = false
        f.refuseIsolation = false
        let made = try await request(f, journal, approved)
        #expect(made["state"] as? String == "A", "\(made)")
        let prior = f.pressed, menus = f.menuSelections
        f.refuseIsolation = true
        let blocked = try await remove(f, journal, made)
        #expect(blocked["state"] as? String == "C")
        #expect(f.pressed == prior && f.routingSelections == [[0]] && f.menuSelections == menus)
        f.refuseIsolation = false
        #expect(try await remove(f, journal, made)["state"] as? String == "A")
    }

    @Test func auxAuditDetectsPeerInsertAcrossRedraw() async throws {
        let f = FakeMixer(), journal = SagaJournal()
        f.select([0, 1])
        f.changePeerInsert = true
        let result = try await ensure(f, journal)
        #expect(result["state"] as? String == "B")
        #expect(result["changed_peers"] as? [String] == [f.tracks[1]])
        #expect(f.selection == [0, 1] && f.railSelection == [0, 1])
    }

    @Test func deadlineAfterAuxCreationLeavesItsOriginalOutput() async throws {
        let f = FakeMixer(), journal = SagaJournal(), clock = LateMenuClock()
        f.strips[1].input = "버스 8"
        f.deadlineAtMenu = (clock, "configure")
        let result = try await OperationTraceContext.$current.withValue(clock.context) {
            try await ensure(f, journal, ["output": "bus:8"])
        }
        #expect(result["outcome"] as? String == "configuration_partial")
        #expect(result["created_aux"] != nil)
        #expect(f.strips[2].output == "스테레오 출력")
        #expect(f.openMenus == 0 && f.pressed.count == 1)
    }

    @Test(arguments: ["connect", "disconnect", "delete"])
    func expiryWhileAuxMenuIsOpen(stage: String) async throws {
        let f = FakeMixer(), journal = SagaJournal(), clock = LateMenuClock()
        let args: [String: Value] = ["track": .string("0")]
        let approved = try approve(await request(f, journal, args), args)
        let made = stage == "connect" ? nil : try await request(f, journal, approved)
        let before = f.pressed.count
        f.select(1)
        f.hidden = true
        f.deadlineAtMenu = (clock, stage)
        let result = try await OperationTraceContext.$current.withValue(clock.context) {
            if let made { return try await remove(f, journal, made) }
            return try await request(f, journal, approved)
        }
        #expect(f.pressed.count == before + (stage == "delete" ? 1 : 0))
        #expect(f.hidden && f.selection == [1])
        do {
            let held = result["mixer_view_restored"] as? Bool == true
            #expect(held)
        }
        #expect(AccessibilityChannel.MixerPopup.menus(in: [f.area, f.editButton], runtime: f.runtime.ax).isEmpty)
        if stage == "delete" {
            do {
                let held = result["connection_removed"] as? Bool == true
                #expect(held)
            }
            do {
                let held = result["aux_removed"] as? Bool == false
                #expect(held)
            }
        } else {
            do {
                let held = result["write_attempted"] as? Bool == false
                #expect(held)
            }
            do {
                let held = result["menu_closed"] as? Bool == true
                #expect(held)
            }
        }
    }

    @Test func previewAndApprovalAreBoundToTheExactNamespace() async throws {
        let f = FakeMixer(), journal = SagaJournal()
        let args: [String: Value] = ["track": .string("0")]
        let preview = try await request(f, journal, args)
        #expect(f.pressed.isEmpty)
        let willCreateAux = try #require(preview["will_create_aux"] as? Bool)
        #expect(willCreateAux)
        let approved = try approve(preview, args)
        f.strips[1].sends = [.init(label: "버스 1")]
        #expect(try await request(f, journal, approved)["state"] as? String == "C")
        #expect(f.pressed.isEmpty)
        #expect(f.strips.count == 3)
        #expect(try await ensure(f, journal, ["bus": "1"])["state"] as? String == "C")
    }

    @Test func approvalRequiresBothLiteralBooleansAndTheOriginalSession() async throws {
        let f = FakeMixer(), journal = SagaJournal()
        let args: [String: Value] = ["track": .string("0")]
        let approved = try approve(await request(f, journal, args), args)
        var missing = approved
        missing["allow_create_aux"] = nil
        #expect(try await request(f, journal, missing)["state"] as? String == "C")
        await journal.clear()
        #expect(try await request(f, journal, approved)["state"] as? String == "C")
        #expect(f.pressed.isEmpty)
    }

    @Test(arguments: ["same", "reopened", "different"])
    func receiptFollowsProjectAcrossAuxTopologyRefresh(change: String) async throws {
        let f = FakeMixer(), journal = SagaJournal(), registry = TargetRegistry()
        let project = ProjectInfo(name: "Aux", filePath: "/tmp/Aux.logicx")
        let initial = await registry.currentSnapshot
        let observed = await registry.snapshotForObservedProject(project, ifCurrent: initial, stoppingWhen: { false })
        let epoch = try #require(observed?.projectEpoch)
        let identity = try #require(await registry.currentProjectIdentity)
        let reference = await registry.bind(kind: .project, descriptor: identity, fingerprint: identity.fingerprint)
        let args: [String: Value] = ["track": .string("0")]
        let preview = try await request(f, journal, args, epoch: epoch)
        let made = try await request(f, journal, approve(preview, args), epoch: epoch)
        let id = try #require(made["receipt"] as? String)
        let pressed = f.pressed

        await registry.bumpTopologyGeneration()
        #expect(await registry.currentProjectIdentity == nil)
        #expect(await registry.resolveCurrentProject(reference) == nil)
        if change == "reopened" { await registry.observedClosure() }
        let next = change == "different" ? ProjectInfo(name: "Aux", filePath: "/other/Aux.logicx") : project
        let snapshot = await registry.currentSnapshot
        let refreshed = await registry.snapshotForObservedProject(next, ifCurrent: snapshot, stoppingWhen: { false })
        let current = try #require(refreshed?.projectEpoch)
        let result = try await request(f, journal, ["receipt": .string(id), "confirmed": .bool(true)],
                                       removing: true, epoch: current)
        if change == "same" {
            #expect(current == epoch)
            #expect(await registry.currentProjectIdentity == identity)
            #expect(await registry.resolveCurrentProject(reference) == nil)
            #expect(result["state"] as? String == "A")
            let removed = try #require(result["aux_removed"] as? Bool)
            #expect(removed)
        } else {
            #expect(current > epoch)
            #expect(result["error"] as? String == "stale_snapshot")
            #expect(f.pressed == pressed)
        }
    }

    @Test func projectSwitchRefusesAuxReceiptAndCachedSuccessBeforeDispatch() async throws {
        let f = FakeMixer(), journal = SagaJournal()
        let args: [String: Value] = ["track": .string("0")]
        let approved = try approve(await request(f, journal, args), args)
        let made = try await request(f, journal, approved)
        let id = try #require(made["receipt"] as? String)
        let pressed = f.pressed
        // Same names, controls and document URL, even on reopening A.
        for epoch: UInt64 in [1, 2] {
            let replay = try await request(f, journal, approved, epoch: epoch)
            #expect(replay["error"] as? String == "idempotency_key_conflict")
            let remove = try await request(f, journal, ["receipt": .string(id), "confirmed": .bool(true)],
                                           removing: true, epoch: epoch)
            #expect(remove["error"] as? String == "stale_snapshot")
            do {
                let held = remove["write_attempted"] as? Bool == false
                #expect(held)
            }
            #expect(f.pressed == pressed)
        }
    }

    @Test func lostAnswersReplayEvenWithoutABusOrName() async throws {
        let f = FakeMixer(), journal = SagaJournal()
        let args: [String: Value] = ["track": .string("0")]
        let approved = try approve(await request(f, journal, args), args)
        let made = try await request(f, journal, approved)
        let pressed = f.pressed
        let repeated = try await request(f, journal, approved)
        #expect(repeated["receipt"] as? String == made["receipt"] as? String)
        #expect(f.pressed == pressed)
        var conflict = approved
        conflict["via"] = .string("output")
        #expect(try await request(f, journal, conflict)["error"] as? String == "idempotency_key_conflict")
        #expect(try await remove(f, journal, made)["state"] as? String == "A")
        let removed = f.pressed
        let replay = try await remove(f, journal, made)
        let auxRemoved = try #require(replay["aux_removed"] as? Bool)
        #expect(auxRemoved)
        #expect(f.pressed == removed)
        #expect(f.strips.count == 3)
    }

    @Test func evictedOrUncertainOutcomeDoesNotRepeatThePress() async throws {
        let f = FakeMixer(), journal = SagaJournal(maxRecords: 1)
        let args: [String: Value] = ["track": .string("0")]
        let approved = try approve(await request(f, journal, args), args)
        f.deaf = true
        #expect(try await request(f, journal, approved)["state"] as? String == "B")
        f.deaf = false
        #expect(try await request(f, journal, approved)["state"] as? String == "B")
        _ = await journal.begin(SagaPlan(steps: [], idempotencyKey: "other"))
        #expect(try await request(f, journal, approved)["error"] as? String == "saga_outcome_unavailable")
        #expect(f.pressed.count == 1)
    }

    @Test func aDisplayWithoutACheckmarkCannotAuthorizeRemoval() async throws {
        let f = FakeMixer(), journal = SagaJournal()
        let made = try await ensure(f, journal)
        f.hideCheck = true
        let pressed = f.pressed
        #expect(try await remove(f, journal, made)["state"] as? String == "C")
        #expect(f.pressed == pressed)
        #expect(f.strips.count == 4)
    }

    @Test(arguments: ["format", "pan", "volume"])
    func missingInitialSettingIsNotAReceipt(field: String) async throws {
        let f = FakeMixer()
        f.omitAuxField = field
        let result = try await ensure(f, SagaJournal(), strictSettings: true)
        #expect(result["state"] as? String == "B")
        #expect(result["receipt"] == nil)
        #expect(result["created_aux"] != nil)
    }

    /// A strip that already has the name Logic gives the next Aux, so a redrawn Aux has a namesake (#2048).
    private func mixerWithANamesake() -> FakeMixer {
        FakeMixer(strips: [
            .init(name: "오디오 1", input: "입력 1", output: "스테레오 출력", plugins: ["Compressor"]),
            .init(name: "오디오 2", input: "입력 1", output: "스테레오 출력"),
            .init(name: "Aux 2", input: "입력 2", output: "스테레오 출력"),
            .init(name: "Stereo Out", input: nil, output: nil, slots: false),
        ])
    }

    @Test(arguments: ["replacement beside a namesake", "sidechain", "unknown"])
    func removalRequiresReceiverAndConsumerProof(fault: String) async throws {
        let f = fault == "sidechain" || fault == "unknown" ? FakeMixer() : mixerWithANamesake()
        let journal = SagaJournal()
        f.identifyNewAux = false
        let made = try await ensure(f, journal, ["bus": "7", "via": "output"])
        let pressed = f.pressed
        if fault == "replacement beside a namesake" {
            #expect(f.strips[3].name == "Aux 2" && f.strips[2].name == "Aux 2")
            f.redrawPeer(3)
        }
        if fault == "sidechain" { f.sideChain = "Bus 7  (버스 7)" }
        if fault == "unknown" { f.hasSideChain = false }
        let receipt = try #require(made["receipt"] as? String)
        let refused = try await request(f, journal, ["receipt": .string(receipt), "confirmed": .bool(true)],
                                        removing: true, compensatingRepair: true)
        #expect(refused["state"] as? String == "C")
        #expect(f.pressed == pressed)
    }

    @Test(arguments: ["format", "pan", "volume"])
    func ordinaryCreationReportsUnavailableSettings(field: String) async throws {
        let f = FakeMixer(), journal = SagaJournal()
        f.omitAuxField = field
        let made = try await ensure(f, journal)
        #expect(made["state"] as? String == "A")
        let unread = try #require(made["initial_settings_unread"] as? [String])
        #expect(unread.contains(field))
        #expect(try await remove(f, journal, made)["state"] as? String == "A")
    }

    @Test(arguments: [false, true])
    func onlyAnObservedSideChainConsumerBlocksOrdinaryRemoval(consumer: Bool) async throws {
        let f = FakeMixer(), journal = SagaJournal()
        let made = try await ensure(f, journal, ["bus": "7", "via": "output"])
        let pressed = f.pressed
        f.hasSideChain = consumer
        if consumer { f.sideChain = "Bus 7  (버스 7)" }
        let result = try await remove(f, journal, made)
        if consumer {
            #expect(result["changed_since"] as? [String] == ["side_chain_consumer"])
            #expect(f.pressed == pressed)
        } else {
            #expect(result["state"] as? String == "A")
            let unread = try #require(result["side_chain_unread"] as? [String])
            #expect(unread.contains(where: { $0.contains("Compressor") }))
        }
    }

    /// new_undrawn: the Aux Logic made stood right of the view and read as "input" and "output" (13.0.1, 12-28), so
    /// nothing was scrolled and a finished connection was answered as unknown.
    /// anchor_change: the Mixer cannot be scrolled back to where it stood; the answer says so and the route counts.
    @Test(arguments: ["restored", "new_undrawn", "anchor", "anchor_change", "unread", "unread_after_unlink", "drawn_change", "exposed_change"])
    func creationRereadsClippedPeerAfterRedraw(profile: String) async throws {
        let names = (1...32).map { "오디오 \($0)" }
        let rows = names.map { FakeMixer.Strip(name: $0, input: "입력 1", output: "스테레오 출력") }
        let f = FakeMixer(tracks: names, strips: rows + [.init(name: "Stereo Out", input: nil, output: nil, slots: false)])
        let journal = SagaJournal()
        f.select(24)
        f.simulateClippedRedraw(profile)
        let made = try await ensure(f, journal, ["track": "24", "bus": "7", "name": "Session Room", "level_db": "-6.0"])
        let changed = ["drawn_change", "exposed_change"].contains(profile)
        if profile.hasPrefix("anchor") {
            let restored = try #require(made["mixer_scroll_restored"] as? Bool)
            #expect(profile == "anchor" ? restored : !restored)
            #expect(profile == "anchor_change" ? made["mixer_origin_after"] != nil : made["mixer_origin_after"] == nil)
        }
        let visits = f.pressed.filter { ["Audio", "Outputs"].contains($0) }
        #expect(visits == (changed ? ["Audio", "Outputs"] : ["Audio", "Outputs", "Audio", "Outputs"]))
        #expect(made["state"] as? String == (changed ? "B" : "A"))
        #expect(f.selection == [24])
        if changed {
            #expect(made["receipt"] == nil)
            #expect(!f.strips.contains(where: { $0.name == "Session Room" }))
        } else {
            #expect(f.strips.contains(where: { $0.name == "Session Room" }))
            #expect(made["send_level_db"] as? String == "-6.0")
            if profile == "unread" {
                #expect(made["unread_peers"] as? [Int] == Array(0..<5))
                f.strips[3].output = "버스 7"
            }
            let removed = try await remove(f, journal, made)
            if profile.hasPrefix("unread") {
                #expect(removed["unread_peers"] as? [Int] == Array(0..<5))
                #expect(removed["state"] as? String == (profile == "unread" ? "C" : "B"))
                #expect(f.routingSelections.count == (profile == "unread" ? 1 : 2))
                #expect(!f.pressed.contains("삭제"))
                #expect(f.strips.count == 34)
            } else {
                #expect(removed["state"] as? String == "A")
                #expect(f.strips.count == 33)
            }
            #expect(f.selection == [24])
        }
    }

    @Test func approvedAllocationDistinguishesStockSkipsFromMissingSideChainEvidence() {
        let stock = ["Channel EQ", "Gain", "ChromaVerb"]
        let clear = AccessibilityChannel.approvedBusHasNoSideChainConsumer
        let stockOnly = clear((nil, stock, false, 3))
        let consumer = clear(("Compressor", stock, false, 3))
        let unknown = clear((nil, stock + ["Compressor unread"], false, 3))
        let interrupted = clear((nil, stock, true, 3))
        #expect(stockOnly)
        #expect(!consumer)
        #expect(!unknown)
        #expect(!interrupted)
    }

    @Test func removalDoesNotOpenNinetySixGainEditors() async throws {
        let names = (1...12).map { "오디오 \($0)" }
        let rows = names.map { FakeMixer.Strip(name: $0, input: "입력 1", output: "스테레오 출력",
                                               plugins: Array(repeating: "Gain", count: 8)) }
        let f = FakeMixer(tracks: names, strips: rows + [.init(name: "Stereo Out", input: nil, output: nil, slots: false)])
        let journal = SagaJournal()
        let made = try await ensure(f, journal, ["bus": "7", "via": "output"])
        let result = try await remove(f, journal, made)
        #expect(result["state"] as? String == "A")
        #expect(f.insertPresses == 0)
        let unread = try #require(result["side_chain_unread"] as? [String])
        #expect(unread.count == 96)
    }

    @Test func removalSkipsStockEditorsWithoutSideChainsButFindsLaterConsumer() async throws {
        let f = FakeMixer(), journal = SagaJournal()
        f.strips[0].plugins = ["Gain", "Channel EQ", "ChromaVerb", "Compressor"]
        let made = try await ensure(f, journal, ["bus": "7", "via": "output"])
        f.sideChain = "Bus 7  (버스 7)"
        let result = try await remove(f, journal, made)
        #expect(f.insertPresses == 1)
        #expect(result["side_chain_consumer"] as? String == "strip 0 slot 3 Compressor")
        let unread = try #require(result["side_chain_unread"] as? [String])
        #expect(unread.count == 3)
    }

    @Test func scanUsesTheRemainingRequestBeyondTwelveSeconds() {
        let start = ContinuousClock.now
        let end = AccessibilityChannel.sideChainScanDeadline(start + .seconds(90))
        #expect(end == start + .seconds(78))
    }

    @Test(arguments: ["Compressor", "Gain"])
    func removalReservesTimeForUnlinkAndReportsUninspectedSlots(plugin: String) async throws {
        let f = FakeMixer(), journal = SagaJournal()
        f.strips[0].plugins = [plugin]
        let made = try await ensure(f, journal, ["bus": "7", "via": "output"])
        let id = try #require(made["receipt"] as? String)
        f.sideChain = "Bus 7  (버스 7)"
        let pressed = f.pressed
        let result = try await request(f, journal, ["receipt": .string(id), "confirmed": .bool(true)],
                                       removing: true, deadline: ContinuousClock.now.advanced(by: .seconds(4)))
        #expect(f.insertPresses == 0)
        let unread = try #require(result["side_chain_unread"] as? [String])
        if plugin == "Compressor" {
            #expect(result["state"] as? String == "C")
            #expect(unread.contains(where: { $0.contains("budget") }))
            #expect(f.pressed == pressed)
            #expect(f.strips[0].output == "버스 7")
            #expect(f.strips.count == 4)
        } else {
            #expect(result["state"] as? String == "A")
            #expect(unread.contains(where: { $0.contains("Gain") }))
            #expect(f.strips.count == 3)
        }
    }

    @Test func detachedRemovalStopsBeforeRetryAndNextEditorOnCancellation() async throws {
        let f = FakeMixer(), journal = SagaJournal()
        f.strips[1].plugins = ["Compressor"]
        let made = try await ensure(f, journal, ["bus": "7", "via": "output"])
        let id = try #require(made["receipt"] as? String)
        let pressed = f.pressed
        f.firstOpenDoesNothing = true
        let result = try await request(f, journal, ["receipt": .string(id), "confirmed": .bool(true)],
                                       removing: true, cancelled: { f.insertPresses > 0 })
        #expect(f.insertPresses == 1)
        #expect(f.pressed == pressed)
        #expect(result["state"] as? String == "C")
        #expect(!f.editorIsOpen)
    }

    @Test func unreadInsertDoesNotMaskALaterConsumer() async throws {
        let f = FakeMixer(), journal = SagaJournal()
        f.strips[0].plugins = ["Channel EQ", "Compressor"]
        f.noSideChainPlugin = "Channel EQ"
        let made = try await ensure(f, journal, ["bus": "7", "via": "output"])
        f.sideChain = "Bus 7  (버스 7)"
        let pressed = f.pressed
        let result = try await remove(f, journal, made)
        let unread = try #require(result["side_chain_unread"] as? [String])
        #expect(unread.contains(where: { $0.contains("Channel EQ") }))
        #expect(result["changed_since"] as? [String] == ["side_chain_consumer"])
        #expect(f.pressed == pressed)
    }

    @Test func aRenameRedrawWithoutReceiverIdentityCannotIssueAReceipt() async throws {
        let f = FakeMixer()
        f.identifyNewAux = false
        let result = try await ensure(f, SagaJournal(), ["name": "Hall"])
        #expect(f.strips[2].name == "Hall")
        #expect(result["state"] as? String == "B")
        #expect(result["outcome"] as? String == "configuration_partial")
        #expect(result["receipt"] == nil)
    }

    /// #2048: Logic 13 draws an Aux anew when another strip is made, and no strip has an identifier. An Aux
    /// whose name, input, output and controls read as in the receipt, and that no other strip could be, is
    /// the one that was made.
    @Test func ordinaryRemovalTakesARedrawnReceiverThatNothingElseCouldBe() async throws {
        let f = FakeMixer(), journal = SagaJournal()
        f.identifyNewAux = false
        let made = try await ensure(f, journal, ["bus": "7", "via": "output"])
        f.redrawPeer(2)
        let result = try await remove(f, journal, made)
        #expect(result["state"] as? String == "A")
        let removed = try #require(result["aux_removed"] as? Bool)
        #expect(removed)
        #expect(f.strips.count == 3)
        #expect(f.strips[0].output == "스테레오 출력")
    }

    @Test func theFirstAuxGoesAfterASecondWasMadeAndTakenBack() async throws {
        let f = FakeMixer(), journal = SagaJournal()
        f.identifyNewAux = false
        let first = try await ensure(f, journal, ["bus": "7", "via": "output"])
        let second = try await ensure(f, journal, ["track": "1", "bus": "8", "via": "output"])
        #expect(f.strips.map(\.name) == ["오디오 1", "오디오 2", "Aux 1", "Aux 2", "Stereo Out"])
        // While the second stands the strips differ from the first's receipt: refused, nothing touched.
        let pressed = f.pressed
        let early = try await remove(f, journal, first)
        #expect(early["state"] as? String == "C")
        #expect(f.pressed == pressed)
        #expect(try await remove(f, journal, second)["state"] as? String == "A")
        let last = try await remove(f, journal, first)
        #expect(last["state"] as? String == "A")
        #expect(f.strips.map(\.name) == ["오디오 1", "오디오 2", "Stereo Out"])
        #expect(f.strips[0].output == "스테레오 출력" && f.strips[1].output == "스테레오 출력")
    }

    @Test func ordinaryRemovalRefusesAnUnidentifiedReceiverBeforeUnlink() async throws {
        let f = mixerWithANamesake(), journal = SagaJournal()
        f.identifyNewAux = false
        let made = try await ensure(f, journal, ["bus": "7", "via": "output"])
        f.redrawPeer(3)
        let pressed = f.pressed
        let result = try await remove(f, journal, made)
        #expect(result["state"] as? String == "C")
        #expect(result["changed_since"] as? [String] == ["aux_identity"])
        let attempted = try #require(result["write_attempted"] as? Bool)
        #expect(!attempted)
        #expect(f.pressed == pressed)
        #expect(f.strips[0].output == "버스 7")
    }

    @Test func ordinaryRemovalLeavesAnUnidentifiedReceiverAfterUnlink() async throws {
        let f = mixerWithANamesake(), journal = SagaJournal()
        f.identifyNewAux = false
        let made = try await ensure(f, journal, ["bus": "7", "via": "output"])
        let result = try await remove(f, journal, made)
        #expect(result["state"] as? String == "B")
        #expect(result["landing_failure"] as? String == "aux_identity")
        #expect(f.strips[0].output == "스테레오 출력")
        #expect(f.strips.count == 5)
        #expect(f.strips[3].input == "버스 7")
    }

    @Test func ordinaryRemovalFollowsAReceiverTheUnlinkRedrew() async throws {
        let f = FakeMixer(), journal = SagaJournal()
        f.identifyNewAux = false
        let made = try await ensure(f, journal, ["bus": "7", "via": "output"])
        let result = try await remove(f, journal, made)
        #expect(result["state"] as? String == "A")
        #expect(f.strips.count == 3)
        #expect(f.strips[0].output == "스테레오 출력")
    }

    @Test func cancellationBeforeChoiceRevokesParentEvenWhenChildIsLive() async {
        let journal = SagaJournal()
        guard case .started = await journal.begin(SagaPlan(steps: [], idempotencyKey: "parent")),
              case .started(let child) = await journal.begin(SagaPlan(steps: [], idempotencyKey: "child")) else {
            Issue.record("Missing journal claims"); return
        }
        #expect(await ApprovedSessionRepair.parentAllowsChoice(journal, key: "parent"))
        _ = await journal.cancel(idempotencyKey: "parent")
        #expect(await journal.owns(child))
        let allowed = await ApprovedSessionRepair.parentAllowsChoice(journal, key: "parent")
        #expect(!allowed)
    }

    @Test func allocationProtectsScalarsInsertsAndOrderedParallelKnobs() throws {
        let f = FakeMixer()
        f.strips[1].sends = [.init(label: "버스 1", level: 1), .init(label: "버스 2", level: 2)]
        func sample() throws -> ChannelStripState {
            let peer = f.runtime.ax.children(f.area)[1]
            let evidence = try #require(AccessibilityChannel.sendEvidence(of: peer, runtime: f.runtime.ax))
            var row = ChannelStripState(trackIndex: 1)
            row.volumeReadback = .observed(raw: 173, minimum: 0, maximum: 233)
            row.panReadback = .noControl
            row.pluginsFullyObserved = true
            row.sendEvidence = evidence
            return row
        }
        let row = try sample()
        #expect(row.sendEvidence?.clusters.count == 1)
        #expect(ApprovedSessionRepair.preservedAllocationRow(row, row))
        f.strips[1].sends[0].level = 2
        let changed = try sample()
        #expect(!ApprovedSessionRepair.preservedAllocationRow(row, changed))
        var moved = row
        moved.volumeReadback = .observed(raw: 42, minimum: 0, maximum: 233)
        #expect(!ApprovedSessionRepair.preservedAllocationRow(row, moved))
        var inserted = row
        inserted.plugins.append(.init(index: 0, name: "Compressor", isBypassed: false))
        #expect(!ApprovedSessionRepair.preservedAllocationRow(row, inserted))
    }

    @Test func unexpectedAuxBusOutputStopsBeforeConfigurationAndReplays() async throws {
        let f = FakeMixer(), journal = SagaJournal()
        f.newAuxOutput = "버스 8"
        let args: [String: Value] = ["track": .string("0"), "name": .string("Hall")]
        let preview = try await request(f, journal, args)
        let approved = try approve(preview, args)
        let result = try await request(f, journal, approved)
        #expect(result["state"] as? String == "B")
        #expect(result["outcome"] as? String == "configuration_partial")
        let safeToRetry = try #require(result["safe_to_retry"] as? Bool)
        #expect(!safeToRetry)
        #expect(result["initial_aux"] != nil && result["receipt"] == nil)
        let replay = try await request(f, journal, approved)
        #expect(replay["outcome"] as? String == "configuration_partial")
        #expect(f.strips[2].name == "Aux 1" && f.strips[2].output == "버스 8")
        #expect(f.pressed.count == 1)
    }

    @Test func unexpectedArrangeTrackStopsConfigurationAndRetainsEvidence() async throws {
        let f = FakeMixer(), journal = SagaJournal()
        f.addTrackOnCreation = true
        let result = try await ensure(f, journal, ["name": "Hall"])
        #expect(result["state"] as? String == "B")
        #expect(result["created_aux"] != nil)
        #expect((result["added_tracks"] as? [[String: Any]])?.count == 1)
        #expect(result["receipt"] == nil)
        #expect(f.strips[2].name == "Aux 1")
    }

    @Test(arguments: [false, true])
    func changedArrangeDuringDeleteLeavesTheAuxAndReplaysTheResidual(compensating: Bool) async throws {
        let f = FakeMixer(), journal = SagaJournal()
        let made = try await ensure(f, journal)
        f.hidden = true
        f.narrow = true
        f.mode = "트랙"
        f.editWhileDeleting = true
        let id = try #require(made["receipt"] as? String)
        let result = try await request(f, journal, ["receipt": .string(id), "confirmed": .bool(true)],
            removing: true, compensatingRepair: compensating)
        if compensating {
            let marked = try #require(result["repair_compensation"] as? Bool)
            #expect(marked)
        } else {
            #expect(result["repair_compensation"] == nil)
        }
        #expect(result["state"] as? String == "B")
        let connectionRemoved = try #require(result["connection_removed"] as? Bool)
        #expect(connectionRemoved)
        let mixerViewRestored = try #require(result["mixer_view_restored"] as? Bool)
        #expect(mixerViewRestored)
        #expect(f.hidden && f.mode == "트랙")
        let selected = f.b.attributeValue(f.area, kAXSelectedChildrenAttribute as String) as? [AXUIElement]
        let selectionIsEmpty = try #require(selected?.isEmpty)
        #expect(selectionIsEmpty)
        #expect(f.strips.count == 4)
        let pressed = f.pressed
        #expect(try await remove(f, journal, made)["state"] as? String == "B")
        #expect(f.pressed == pressed)
    }

    @Test func aSendGetsAFreeBusItsAuxANameAndALevelAndIsTakenBack() async throws {
        let f = FakeMixer(), kept = SagaJournal()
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
        #expect(f.strips[1].sends.map(\.level) == [2, 1])   // its own knob, not the one of the older send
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
        #expect(try await remove(f, kept, r)["state"] as? String == "A")
    }

    @Test(arguments: [true, false])
    func orderedRebindingRestoresSelectionAndTracksAcrossCreationAndDelete(_ rebuild: Bool) async throws {
        let f = FakeMixer(), journal = SagaJournal()
        f.rebuildOnWrite = rebuild
        f.narrow = true
        f.mode = "트랙"
        f.offFilters = ["Aux"]
        f.select(2) // Stereo Out shifts one position when the new Aux appears.
        let made = try await ensure(f, journal, ["track": "1", "name": "Hall", "level_db": "-6.0"])
        #expect(made["state"] as? String == "A", "\(made)")
        let restoredAfterCreation = try #require(made["mixer_view_restored"] as? Bool)
        #expect(restoredAfterCreation)
        #expect(f.selection == [3])
        #expect(f.offFilters == ["Aux"])
        if rebuild { f.redraw(); f.select(3) }
        let removed = try await remove(f, journal, made)
        #expect(removed["state"] as? String == "A", "\(removed)")
        let restoredAfterRemoval = try #require(removed["mixer_view_restored"] as? Bool)
        #expect(restoredAfterRemoval)
        #expect(f.selection == [2])
        #expect(f.mode == "트랙")
        #expect(f.offFilters == ["Aux"])
    }

    @Test(arguments: [0, 2])
    func anotherOwnerWithIdenticalFieldsCannotRideAFullRedraw(_ index: Int) async throws {
        let f = FakeMixer(), journal = SagaJournal()
        f.exposeOwnerIDs = true
        f.redraw()
        let made = try await ensure(f, journal)
        f.strips[index].identity = UUID()
        f.redraw()
        let gone = try await remove(f, journal, made)
        #expect(gone["state"] as? String == "C")
        let writeAttempted = try #require(gone["write_attempted"] as? Bool)
        #expect(!writeAttempted)
        #expect(f.strips.count == 4)
        #expect(f.strips[0].sends.count == 1)
    }

    @Test(arguments: [false, true])
    func aRedrawDoesNotHideAPeerEditDuringDeletion(shared: Bool) async throws {
        let f = FakeMixer(), journal = SagaJournal()
        let made = try await ensure(f, journal)
        if shared { f.select([0, 1]) }
        f.changePeerOnDelete = true
        let gone = try await remove(f, journal, made)
        if shared { #expect(gone["changed_peers"] as? [String] == [f.tracks[1]]) }
        #expect(gone["landing_failure"] as? String == "source_or_peer_mismatch")
        let landingStable = try #require(gone["landing_stable"] as? Bool)
        #expect(landingStable)
        let rows = try #require(gone["observed_changes"] as? [[String: Any]])
        let peer = try #require(rows.first { $0["strip_index"] as? Int == 1 })
        let outputChanged = try #require((peer["changed_fields"] as? [String])?.contains("output"))
        #expect(outputChanged)
        #expect(gone["state"] as? String == "B")
        let connectionRemoved = try #require(gone["connection_removed"] as? Bool)
        #expect(connectionRemoved)
        let auxRemoved = gone["aux_removed"] as? Bool
        if let auxRemoved { #expect(!auxRemoved) }
    }

    @Test func outputConfigurationRebindsAfterRenameAndAgainAfterTheOutputPress() async throws {
        let f = FakeMixer(), journal = SagaJournal()
        f.strips[1].input = "버스 8"
        let made = try await ensure(f, journal, ["name": "Hall", "output": "bus:8"])
        #expect(made["state"] as? String == "A", "\(made)")
        #expect(f.strips[2].output == "버스 8")
        let gone = try await remove(f, journal, made)
        #expect(gone["state"] as? String == "A", "\(gone)")
        #expect(f.strips[1].input == "버스 8")
    }

    @Test func unchangedNamesCannotAuthorizeReplacementArrangeHeaders() async throws {
        let f = FakeMixer(), journal = SagaJournal()
        let made = try await ensure(f, journal)
        let sameNames = f.tracks
        f.tracks = sameNames
        f.redraw()
        let gone = try await remove(f, journal, made)
        #expect(gone["state"] as? String == "C")
        let writeAttempted = try #require(gone["write_attempted"] as? Bool)
        #expect(!writeAttempted)
        #expect(f.strips[0].sends.count == 1)
    }

    @Test func aSurvivingElementCannotMoveEvenWhenItsOldPositionWasRedrawn() {
        let b = FakeAXRuntimeBuilder()
        let routes = ["Source", "Aux", "Master"].map {
            AuxBus.Strip(name: $0, input: .noSlot, output: .noSlot, sends: [])
        }
        let old = AuxBus.Drawing(elements: [b.element(1), b.element(2), b.element(3)], routes: routes)
        let moved = AuxBus.Drawing(elements: [b.element(4), b.element(1), b.element(5)], routes: routes)
        #expect(!moved.follows(old))
    }

    @Test func outputReceiptSurvivesSourceStereoOutAndMasterRedrawing() async throws {
        let f = FakeMixer(), journal = SagaJournal()
        f.strips.append(.init(name: "Master", input: nil, output: nil, slots: false))
        f.renameWorks = false
        let made = try await ensure(f, journal, ["track": "1", "via": "output", "bus": "20", "name": "Gruppe"])
        #expect(made["state"] as? String == "B")
        #expect(f.strips[1].output == "버스 20")
        f.strips[0].output = "버스 20"
        f.strips[0].output = "스테레오 출력"
        f.redrawRestoredOutput = true
        f.redrawPeer(0) // Same owner, only this peer has a new AX element.
        let result = try await remove(f, journal, made)
        #expect(result["state"] as? String == "A", "\(result)")
        #expect(f.strips[1].output == "스테레오 출력")
        #expect(f.strips.count == 4)
    }

    @Test func removalReportsWhichPeerFieldChanged() async throws {
        let f = FakeMixer(), journal = SagaJournal()
        let made = try await ensure(f, journal, ["via": "output", "bus": "20"])
        f.strips[1].output = "버스 20"
        let result = try await remove(f, journal, made)
        #expect(result["state"] as? String == "C")
        #expect(result["strip_index"] as? Int == 1)
        #expect(result["changed_since"] as? [String] == ["output"])
        let writeAttempted = try #require(result["write_attempted"] as? Bool)
        #expect(!writeAttempted)
    }

    @Test(arguments: [false, true])
    func clusteredLevelStepsStayLocalAndStopOnKnobReplacement(_ replace: Bool) async throws {
        let f = FakeMixer(), journal = SagaJournal()
        f.levelTexts = SliderModel.send
        f.replaceKnobAfterFirstMove = replace
        let first = try #require(f.levelTexts.firstIndex(of: "-6.0"))
        let target = try #require(f.levelTexts.firstIndex(of: "-12.0"))
        f.strips[1].sends = [.init(label: "버스 1", level: first)]
        let result = try await ensure(f, journal, ["track": "1", "bus": "2", "level_db": "-12.0"])
        if replace {
            #expect(result["state"] as? String == "B")
            #expect(result["level_stop"] as? String == "knob_replaced_or_moved")
            #expect(f.readsAtMoves.count == 1)
        } else {
            #expect(result["state"] as? String == "A", "\(result)")
            #expect(f.strips[1].sends.map(\.level) == [target, first])
            #expect(f.readsAtMoves.count == target)
            #expect((f.readsAtMoves.first ?? 0) > 0)
            #expect(Set(f.readsAtMoves).count == 1)
        }
    }

    @Test func secondSendMovesAnOccupiedPeerAndRemovalUsesFreshOrdinals() async throws {
        let f = FakeMixer(), journal = SagaJournal()
        f.strips[0].sends = [.init(label: "버스 2", level: 1)]
        f.strips[1].sends = [.init(label: "버스 1", level: 2)]
        let args: [String: Value] = ["track": .string("1"), "bus": .string("3"), "level_db": .string("-12.0")]
        f.extraPadding = 1
        let preview = try await request(f, journal, args)
        f.extraPadding = 0
        let made = try await request(f, journal, approve(preview, args))
        #expect(made["state"] as? String == "A", "\(made)")
        #expect(f.strips[1].sends.map(\.label) == ["버스 3", "버스 1"])
        #expect(f.strips[1].sends.map(\.level) == [1, 2])
        #expect(made["send_ordinal"] as? Int == 1)
        f.extraPadding = 1
        let gone = try await remove(f, journal, made)
        #expect(gone["state"] as? String == "A", "\(gone)")
        #expect(f.strips[1].sends.map(\.label) == ["버스 1"])
        #expect(f.strips[0].sends.map(\.level) == [1])
    }

    @Test(arguments: ["none", "manual", "repair"])
    func repairReplaysCreationEvidenceWithoutRefreshingThePlan(removal: String) async throws {
        let journal = SagaJournal()
        let digest = String(repeating: "1", count: 64)
        let key = ApprovedSessionRepair.auxKey(id: "plan_test", digest: digest, key: "repair")
        let child = SagaPlan(steps: [], idempotencyKey: key, canonicalPlanID: "ensure_aux_bus_verified",
            canonicalDigest: digest)
        guard case .started(let claim) = await journal.begin(child) else {
            Issue.record("Missing child claim"); return
        }
        let failure = HonestContract.encodeStateB(reason: .readbackUnavailable,
            extras: ["operation": "mixer.ensure_aux_bus_verified", "idempotency_key": key,
                "write_attempted": true, "outcome": "configuration_partial", "bus": 5,
                "added_tracks": [["index": 4]]])
        let creation = removal == "none" ? failure : HonestContract.encodeStateA(extras: [
            "operation": "mixer.ensure_aux_bus_verified", "idempotency_key": key, "receipt": key,
            "write_attempted": true, "changed": true, "bus": 5])
        _ = await journal.finalizeReturningWinner(claim, proposed: .init(body: creation, isError: false))
        if removal != "none" {
            let inverse = SagaPlan(steps: [], idempotencyKey: "remove_" + key,
                canonicalPlanID: "remove_aux_bus_verified", canonicalDigest: digest)
            guard case .started(let undo) = await journal.begin(inverse) else {
                Issue.record("Missing inverse claim"); return
            }
            var fields: [String: Any] = ["operation": "mixer.remove_aux_bus_verified", "receipt": key,
                "idempotency_key": "remove_" + key, "write_attempted": true,
                "connection_removed": true, "aux_removed": false]
            if removal == "repair" { fields["repair_compensation"] = true }
            let partial = HonestContract.encodeStateB(reason: .readbackMismatch, extras: fields)
            _ = await journal.finalizeReturningWinner(undo, proposed: .init(body: partial, isError: false))
        }
        let parent = SagaPlan(steps: [], idempotencyKey: "repair", canonicalPlanID: "plan_test",
            canonicalDigest: digest)
        guard case .started(let parentClaim) = await journal.begin(parent) else {
            Issue.record("Missing parent claim"); return
        }
        let residual = HonestContract.encodeStateC(error: .staleSnapshot, hint: "Residual", extras: [:])
        let proposed = await ApprovedSessionRepair.withAuxEvidence(.init(body: residual, isError: true),
            journal: journal, key: key)
        _ = await journal.finalizeReturningWinner(parentClaim, proposed: proposed)
        guard case .completed(let stored)? = await journal.record(for: "repair") else {
            Issue.record("Missing parent outcome"); return
        }
        let status = try #require(sharedJSONObject(stored.body))
        #expect(status["aux_lifecycle"] != nil)
        if removal == "repair" { #expect(status["aux_compensation"] != nil) }
        else { #expect(status["aux_compensation"] == nil) }
        let cache = StateCache()
        let dependencies = HandlerDependencies(router: ChannelRouter(), cache: cache, targetRegistry: TargetRegistry(),
            poller: StatePoller(axChannel: AccessibilityChannel(), cache: cache, runtime: .init(hasVisibleWindow: { false })),
            dialogPresent: { false }, supportBundleExporter: nil, sagaJournal: journal, sagaLiveReadback: .unavailable)
        let request = try #require(ApprovedSessionRepair.ApplyRequest.parse(["plan_id": .string("plan_test"),
            "digest": .string(digest), "confirmed": .bool(true), "idempotency_key": .string("repair")]))
        let replay = await ApprovedSessionRepair.apply(request: request, dependencies: dependencies)
        let isReplayError = try #require(replay.isError)
        #expect(isReplayError)
        guard case .text(let text, _, _) = replay.content.first else { Issue.record("Missing receipt"); return }
        let body = try #require(sharedJSONObject(text))
        #expect(body["state"] as? String == "C")
        let isDuplicate = try #require(body["duplicate"] as? Bool)
        #expect(isDuplicate)
        let evidence = try #require(body["aux_lifecycle"] as? [String: Any])
        if removal == "none" {
            #expect(evidence["outcome"] as? String == "configuration_partial")
            #expect((evidence["added_tracks"] as? [[String: Int]])?.first?["index"] == 4)
        } else {
            #expect(evidence["receipt"] as? String == key)
        }
        if removal == "repair" {
            let inverse = try #require(body["aux_compensation"] as? [String: Any])
            let unlinked = try #require(inverse["connection_removed"] as? Bool)
            #expect(unlinked)
            let deletedAux = try #require(inverse["aux_removed"] as? Bool)
            #expect(!deletedAux)
        } else {
            #expect(body["aux_compensation"] == nil)
        }
        #expect(ApprovedSessionRepair.auxKey(id: "plan_test", digest: digest, key: "other") != key)
    }

    @Test func repairRejectsUnknownRegionSelection() {
        let base = ["selection_restored": true, "mixer_view_restored": true]
        #expect(AuxBus.restored(base))
        #expect(!AuxBus.restored(base.merging(["region_selection_before_unreadable": true]) { _, new in new }))
        #expect(!AuxBus.restored(base.merging(["region_selection_restored": false]) { _, new in new }))
    }

    @Test(arguments: [false, true])
    func repairReceiptRequiresFreshOutputAndAnUnchangedReturn(foreignConsumer: Bool) async throws {
        let f = FakeMixer(), journal = SagaJournal()
        let params: [String: Value] = ["track": .string("0"), "via": .string("output"), "bus": .string("5")]
        let preview = try await request(f, journal, params)
        let raw = try JSONSerialization.data(withJSONObject: preview)
        let channel = ChannelResult.success(String(decoding: raw, as: UTF8.self))
        #expect(AuxBus.creationHash(channel, bus: 5, before: .stereoOutput) != nil)
        #expect(AuxBus.creationHash(channel, bus: 6, before: .stereoOutput) == nil)
        #expect(AuxBus.creationHash(channel, bus: 5, before: .physical(3, 4)) == nil)
        let approved = try approve(preview, params)
        let made = try await request(f, journal, approved)
        let key = try #require(made["receipt"] as? String)
        guard case .completed(let outcome)? = await journal.record(for: key) else {
            Issue.record("Missing creation outcome"); return
        }
        let receipt = try #require(outcome.auxReceipt)
        let presses = f.pressed.count
        #expect(try await request(f, journal, approved)["receipt"] as? String == key)
        #expect(f.pressed.count == presses)
        let gate = LogicMutationGate()
        let claim = try #require(gate.tryAcquire(operation: "967-repair"))
        defer { gate.release(claim) }
        let context = OperationTraceContext(mutationGateAcquired: true, ownsGate: { gate.stillOwns(claim) })
        func verified(_ removed: Bool) async -> Bool {
            await OperationTraceContext.$current.withValue(context) {
                await AccessibilityChannel.verifyAuxOutput(receipt, removed: removed, runtime: f.runtime)
            }
        }
        #expect(await verified(false))
        f.hideCheck = true
        #expect(!(await verified(false)))
        f.hideCheck = false
        if foreignConsumer {
            f.strips[1].sends = [.init(label: "버스 5")]
            #expect(!(await verified(false)))
            #expect(try await remove(f, journal, made)["state"] as? String == "C")
            #expect(f.pressed.count == presses)
        } else {
            #expect(try await remove(f, journal, made)["state"] as? String == "A")
            #expect(await verified(true))
        }
    }

    @Test func anOutputMakesASubgroupAndGoesBackToWhereItWas() async throws {
        let f = FakeMixer(), kept = SagaJournal()
        let r = try await ensure(f, kept, ["via": "output", "bus": "5"])
        #expect(r["state"] as? String == "A", "\(r)")
        #expect(f.strips[0].output == "버스 5")
        #expect((r["created_aux"] as? [String: Any])?["strip_index"] as? Int == 2)
        #expect(try await remove(f, kept, r)["state"] as? String == "A")
        #expect(f.strips.count == 3)
        #expect(f.strips[0].output == "스테레오 출력")
    }

    @Test(arguments: ["volume", "name", "send", "plugin", "source", "track", "renamedTrack", "replacement"])
    func whatTheUserChangedStays(_ change: String) async throws {
        let f = FakeMixer(), kept = SagaJournal()
        f.exposeOwnerIDs = change == "replacement"
        if f.exposeOwnerIDs { f.redraw() }
        let r = try await ensure(f, kept)
        #expect(r["state"] as? String == "A")
        switch change {
        case "volume": f.strips[2].volume = 100
        case "name": f.strips[2].name = "Mein Hall"
        case "send": f.strips[2].sends = [.init(label: "버스 8")]
        case "plugin": f.strips[2].plugins = ["ChromaVerb"]
        case "source": f.strips[0].sends[0].level = 2
        case "replacement": f.strips[2].identity = UUID()
        case "renamedTrack": f.tracks.append("Different name")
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

    @Test(arguments: [(false, false), (true, false), (false, true), (true, true)])
    func theMixersViewIsWidenedAndPutBack(_ narrow: Bool, _ hidden: Bool) async throws {
        let f = FakeMixer(), kept = SagaJournal()
        f.mode = "트랙"; f.offFilters = ["Aux"]; f.narrow = narrow; f.hidden = hidden
        let r = try await ensure(f, kept)
        #expect(r["state"] as? String == "A", "\(r)")
        let restoredAfterEnsure = try #require(r["mixer_view_restored"] as? Bool)
        #expect(restoredAfterEnsure)
        if hidden { #expect(f.hidden) } else { #expect(!f.hidden) }
        #expect(f.mode == "트랙")
        #expect(f.offFilters == ["Aux"])
        f.strips[2].volume += 1
        let refused = try await remove(f, kept, r)
        #expect(refused["state"] as? String == "C")
        let restoredAfterRefusal = try #require(refused["mixer_view_restored"] as? Bool)
        #expect(restoredAfterRefusal)
        if hidden { #expect(f.hidden) } else { #expect(!f.hidden) }
        f.strips[2].volume -= 1
        let gone = try await remove(f, kept, r)
        #expect(gone["state"] as? String == "A")
        let restoredAfterRemoval = try #require(gone["mixer_view_restored"] as? Bool)
        #expect(restoredAfterRemoval)
        if hidden { #expect(f.hidden) } else { #expect(!f.hidden) }
        #expect(f.mode == "트랙")
        #expect(f.offFilters == ["Aux"])
    }

    @Test func levelChangedDuringRenameCannotBecomeAnOwnedReceipt() async throws {
        let f = FakeMixer()
        f.moveSendDuringRename = true
        let result = try await ensure(f, SagaJournal(), ["name": "Hall", "level_db": "-6.0"])
        #expect(result["state"] as? String == "B")
        #expect(result["receipt"] == nil)
        let mixerViewRestored = try #require(result["mixer_view_restored"] as? Bool)
        #expect(mixerViewRestored)
    }

    @Test(arguments: ["모두", "트랙"])
    func visibleModesAndFoldedFiltersRoundTripOnAuxCreationAndRemoval(mode: String) async throws {
        let f = FakeMixer(), journal = SagaJournal()
        f.mode = mode
        f.foldedFiltersOnly = true
        let off: Set<String> = mode == "트랙" ? ["Aux"] : []
        f.offFilters = off
        let made = try await ensure(f, journal, ["name": "Session Room", "level_db": "-12.0"])
        #expect(made["state"] as? String == "A", "\(made)")
        #expect(f.mode == mode && f.offFilters == off && f.openMenus == 0)
        let removed = try await remove(f, journal, made)
        #expect(removed["state"] as? String == "A", "\(removed)")
        #expect(f.mode == mode && f.offFilters == off && f.openMenus == 0)
    }

    @Test(arguments: ["missing", "unread"])
    func visibleModesRequireCompleteFoldedFilterEvidence(fault: String) async throws {
        let f = FakeMixer()
        f.foldedFiltersOnly = true
        f.omitFoldedMIDI = fault == "missing"
        f.unreadableFilterMark = fault == "unread"
        let result = try await ensure(f, SagaJournal())
        #expect(result["state"] as? String == "C")
        #expect(f.pressed.isEmpty && f.openMenus == 0 && f.strips.count == 3)
    }

    @Test func unreadableFoldedFilterIsNeverToggledAsIfOff() async throws {
        let f = FakeMixer()
        f.hidden = true
        f.narrow = true
        f.unreadableFilterMark = true
        let result = try await ensure(f, SagaJournal())
        #expect(result["state"] as? String == "C")
        let mixerViewRestored = try #require(result["mixer_view_restored"] as? Bool)
        #expect(!mixerViewRestored)
        #expect(f.hidden && f.offFilters.isEmpty)
        #expect(f.pressed.isEmpty)
    }

    @Test func failedViewSetupRestoresTheModeAndHidesTheMixer() async throws {
        let f = FakeMixer()
        f.mode = "트랙"
        f.offFilters = ["Aux"]
        f.hidden = true
        f.refuseFilter = true
        let result = try await ensure(f, SagaJournal())
        #expect(result["state"] as? String == "C")
        let mixerViewRestored = try #require(result["mixer_view_restored"] as? Bool)
        #expect(mixerViewRestored)
        #expect(f.hidden && f.mode == "트랙")
        #expect(f.offFilters == ["Aux"])
        #expect(f.pressed.isEmpty)
    }

    @Test func previewCannotSignAReplacementSourceAfterMenuCancel() async throws {
        let f = FakeMixer()
        f.narrow = true
        f.hidden = true
        f.replaceOnCancel = true
        let result = try await request(f, SagaJournal(), ["track": .string("0")])
        #expect(result["state"] as? String == "C")
        #expect(result["confirmed_plan_hash"] == nil)
        let writeAttempted = try #require(result["write_attempted"] as? Bool)
        #expect(!writeAttempted)
        let mixerViewRestored = try #require(result["mixer_view_restored"] as? Bool)
        #expect(mixerViewRestored)
        #expect(f.hidden && f.openMenus == 0)
    }

    @Test func reuseNeedsACheckmarkAndUnlinkAllowsSourceRedraw() async throws {
        let f = FakeMixer(), journal = SagaJournal()
        _ = try await ensure(f, journal, ["name": "Hall"])
        f.hideCheck = true
        let reused = try await ensure(f, journal, ["name": "Hall"])
        #expect(reused["state"] as? String == "C")
        let reuseWriteAttempted = try #require(reused["write_attempted"] as? Bool)
        #expect(!reuseWriteAttempted)
        f.hideCheck = false
        let other = try await ensure(f, journal, ["track": "1", "name": "Hall"])
        f.replaceOnUnlink = true
        let result = try await remove(f, journal, other)
        #expect(result["state"] as? String == "A")
        let mixerViewRestored = try #require(result["mixer_view_restored"] as? Bool)
        #expect(mixerViewRestored)
        #expect(f.strips.count == 4)
    }

    @Test(arguments: ["output", "send"])
    func previewReportsUnreadPeerBesideTheReceiverCheck(field: String) async throws {
        let f = FakeMixer()
        if field == "output" { f.strips[1].output = "output" }
        else { f.strips[1].sends = [.init(label: "Vocal Verb")] }
        let reply = try await request(f, SagaJournal(), ["track": .string("0"), "bus": .string("7")])
        #expect(reply["outcome"] as? String == "preview")
        #expect(reply["unverified_strips"] as? [String] == ["오디오 2"])
        #expect(f.routingSelections.isEmpty)
    }

    @Test func aPressThatChangesNothingIsNotCalledDone() async throws {
        let f = FakeMixer(), kept = SagaJournal()
        f.deaf = true
        let r = try await ensure(f, kept)
        #expect(r["state"] as? String == "B")
        #expect(r["receipt"] == nil)
        let changes = try #require(r["observed_changes"] as? [[String: Any]])
        #expect(changes.count == 1)
        #expect(changes.first?["kind"] as? String == "source")
        let routeMatches = try #require(changes.first?["route_matches"] as? Bool)
        #expect(!routeMatches)
    }

    @Test func missedNameFocusRetriesOnceAndReturnsToTheOriginalRegion() async throws {
        let f = FakeMixer(), region = f.b.element(87_000)
        f.b.setRole(region, kAXLayoutItemRole as String)
        f.b.setAttribute(region, kAXParentAttribute as String, f.window)
        f.b.setAttribute(f.app, kAXFocusedUIElementAttribute as String, region)
        f.ignoreFirstNameFocus = true
        let r = try await ensure(f, SagaJournal(), ["name": "Hall"])
        #expect(r["state"] as? String == "A")
        #expect(f.nameFocusAttempts == 2)
        #expect(f.tracksFocusWrites == 0)
        #expect(!f.lostEditor)
        let focused: AXUIElement? = AXHelpers.getAttribute(f.app, kAXFocusedUIElementAttribute as String, runtime: f.runtime.ax)
        let regionFocused = try #require(focused.map { CFEqual($0, region) })
        #expect(regionFocused)
    }

    @Test(arguments: [false, true])
    func regionFocusIsUsedDirectlyOrRecoveredAfterTheMenu(_ menuTookFocus: Bool) async throws {
        let f = FakeMixer(), region = f.b.element(87_002)
        f.b.setRole(region, kAXLayoutItemRole as String)
        f.b.setAttribute(region, kAXParentAttribute as String, f.window)
        f.b.setAttribute(f.app, kAXFocusedUIElementAttribute as String, region)
        f.popupLeavesMixerFocused = menuTookFocus
        let result = try await ensure(f, SagaJournal(), ["name": "Hall"])
        #expect(result["state"] as? String == "A")
        #expect(f.tracksFocusWrites == 0)
        #expect(f.nameFocusAttempts == 1)
        #expect(!f.lostEditor)
        #expect(f.strips[2].name == "Hall")
    }

    @Test func anAlreadyFocusedEditorIsLeftAlone() async throws {
        let f = FakeMixer(), editor = f.b.element(87_001)
        f.b.setRole(editor, kAXTextFieldRole as String)
        f.b.setAttribute(editor, kAXValueAttribute as String, "Aux 1")
        f.b.setAttribute(f.app, kAXFocusedUIElementAttribute as String, editor)
        _ = try await ensure(f, SagaJournal(), ["name": "Hall"])
        #expect(f.nameFocusAttempts == 0)
        #expect(f.b.attributeValue(editor, kAXValueAttribute as String) as? String == "Aux 1")
        let focused: AXUIElement? = AXHelpers.getAttribute(f.app, kAXFocusedUIElementAttribute as String, runtime: f.runtime.ax)
        let editorFocused = try #require(focused.map { CFEqual($0, editor) })
        #expect(editorFocused)
    }

    @Test func aNameThatDoesNotTakeIsSaidAndTheReceiptStillWorks() async throws {
        let f = FakeMixer(), kept = SagaJournal()
        f.renameWorks = false
        let r = try await ensure(f, kept, ["name": "Reverb"])
        #expect(r["state"] as? String == "B")
        #expect(r["not_done"] as? [String] == ["name", "value_refused"])
        #expect(try await remove(f, kept, r)["state"] as? String == "A")
    }

    @Test func anAcknowledgedButIgnoredNameFailsAtReadback() async throws {
        let f = FakeMixer(), kept = SagaJournal()
        f.renameWorks = false
        f.acknowledgeIgnoredName = true
        let r = try await ensure(f, kept, ["name": "Reverb"])
        #expect(r["state"] as? String == "B")
        #expect(r["not_done"] as? [String] == ["name", "not_read_back"])
    }

    /// Measured on 12-31 with 32 tracks: the selection stood, but the first reading after the view's return did not name it yet.
    @Test func previewWaitsForTheSelectionAfterTheViewReturns() async throws {
        let f = FakeMixer(), journal = SagaJournal()
        f.mode = "트랙"
        f.select([0])
        f.lateSelectionReads = 2
        let preview = try await request(f, journal, ["track": .string("0")])
        #expect(preview["outcome"] as? String == "preview", "\(preview)")
        #expect(f.lateSelectionReads == 0 && f.mode == "트랙")
        let restored = try #require(preview["mixer_selection_restored"] as? Bool)
        #expect(restored)
        #expect(f.selectionWrites.isEmpty)
    }

    @Test func previewKnowsTheSelectedStripAlsoWhenItsInputWasDrawnLate() async throws {
        let f = FakeMixer(), journal = SagaJournal()
        f.strips[0].input = nil
        f.mode = "트랙"
        f.select([0])
        f.inputDrawnLate = "입력 1"
        let preview = try await request(f, journal, ["track": .string("0")])
        #expect(preview["outcome"] as? String == "preview", "\(preview)")
        #expect(f.inputDrawnLate == nil)
        let restored = try #require(preview["mixer_selection_restored"] as? Bool, "\(preview)")
        #expect(restored)
    }

    @Test(arguments: ["output", "send"])
    func wrongSlotMenuClosesWithoutAChoice(_ via: String) async throws {
        let f = FakeMixer(), journal = SagaJournal()
        let args = ["track": Value.string("0"), "via": Value.string(via)]
        let preview = try await request(f, journal, args)
        try #require(preview["outcome"] as? String == "preview")
        f.swappedMenu = true
        let denied = try await request(f, journal, approve(preview, args))
        let attempted = try #require(denied["write_attempted"] as? Bool), closed = try #require(denied["menu_closed"] as? Bool)
        #expect(!attempted)
        #expect(closed)
        #expect(f.routingSelections.isEmpty)
    }

    @Test func slotMenuCannotSupplyTransportChromeOrConcealPlayback() async throws {
        let f = FakeMixer(), kept = SagaJournal()
        f.menuChromeDecoy = true
        #expect(try await ensure(f, kept)["state"] as? String == "A")
        let other = FakeMixer(), journal = SagaJournal()
        let args = ["track": Value.string("0")]
        let preview = try await request(other, journal, args)
        other.playOnMenuOpen = true
        let denied = try await request(other, journal, approve(preview, args))
        do {
            let held = denied["write_attempted"] as? Bool == false
            #expect(held)
        }
        #expect(other.openMenus == 0)
    }

    @Test(arguments: [true, false])
    func removalChecksActualTransportWithTheRestorationMenuOpen(playing: Bool) async throws {
        let f = FakeMixer(), journal = SagaJournal()
        let made = try await ensure(f, journal, ["via": "send"])
        #expect(made["state"] as? String == "A")
        f.menuChromeDecoy = true
        f.playOnMenuOpen = playing
        let result = try await remove(f, journal, made)
        #expect(result["state"] as? String == (playing ? "C" : "A"))
        do {
            let held = result["write_attempted"] as? Bool == !playing
            #expect(held)
        }
        if playing { #expect(result["restoration_check"] as? String == "transport") }
        #expect(f.openMenus == 0)
    }

    @Test func nothingHappensWhileLogicPlays() async throws {
        let f = FakeMixer(), kept = SagaJournal()
        f.b.setAttribute(f.play, kAXValueAttribute as String, 1)
        #expect(try await ensure(f, kept)["state"] as? String == "C")
        #expect(f.pressed.isEmpty)
    }

    @Test func firstSendPadsEmptyPeersAndInsertsBeforeStereoOut() throws {
        let empty = SendSlotObservation(ordinal: 0, state: .observedEmpty)
        let padded = [empty, SendSlotObservation(ordinal: 1, state: .observedEmpty)]
        let send = SendSlotObservation(ordinal: 1, state: .occupiedUnknownDestination, levelRaw: 0,
                                       levelDescription: "-∞", bypassed: false, destinationDisplay: "버스 1")
        func channel(_ name: String, _ sends: [SendSlotObservation]) -> AuxBus.Strip {
            let input: AXLogicProElements.InputSlotReading
            switch name {
            case "오디오 1", "오디오 2": input = .source("입력 1")
            case "Preview": input = .source("입력")
            default: input = .noSlot
            }
            return .init(name: name, input: input, output: .destination("스테레오 출력"), sends: sends)
        }
        let peers = ["오디오 1", "오디오 2", "Preview", "Deluxe Classic", "Studio Grand", "Click"]
        let tail = ["Stereo Out", "Master"].map { AuxBus.Strip(name: $0, input: .noSlot, output: .noSlot, sends: []) }
        let before = peers.map { channel($0, [empty]) } + tail
        let aux = AuxBus.Strip(name: "Aux 1", input: .source("버스 1"), output: .destination("스테레오 출력"), sends: padded)
        var now = peers.map { channel($0, padded) } + [aux] + tail
        now[1] = channel(peers[1], [empty, send])
        func landed() -> AuxBus.Landed? {
            AuxBus.landed(before: before, now: now, source: 1, via: .send, bus: 1, mayCreate: true)
        }
        #expect(landed() == AuxBus.Landed(source: 1, created: 6))
        var decorated = send
        decorated.destinationDisplay = "버스 1 → Aux 27"
        now[1] = channel(peers[1], [empty, decorated])
        #expect(landed()?.created == 6)
        #expect(AuxBus.sendNumber("Aux 1 → 버스 1") == nil)
        #expect(AuxBus.sendNumber("버스 12 → Aux 1") == 12)
        decorated.levelRaw = nil
        now[1] = channel(peers[1], [empty, decorated])
        #expect(landed() == nil)
        now[1] = channel(peers[1], [empty, send])
        now[0] = channel(peers[0], padded + [.init(ordinal: 2, state: .observedEmpty)])
        #expect(landed() == nil)
        now[0] = channel(peers[0], [empty, send])
        #expect(landed() == nil)
        now[0] = .init(name: peers[0], input: .source("입력 1"), output: .destination("버스 3"), sends: padded)
        #expect(landed() == nil)
        now[6] = .init(name: nil, input: .unreadable, output: .unreadable, sends: nil)
        let changes = AuxBus.observedChanges(before: before, now: now, source: 1, via: .send, bus: 1)
        #expect(JSONSerialization.isValidJSONObject(changes))
        let changed = try #require(changes.first { $0["strip_index"] as? Int == 0 })
        #expect((changed["before"] as? [String: Any])?["output"] as? String == "스테레오 출력")
        #expect((changed["after"] as? [String: Any])?["output"] as? String == "버스 3")
        let added = try #require(changes.first { $0["kind"] as? String == "added" })
        #expect(added["strip_index"] as? Int == 6)
        #expect(Set(added["unread"] as? [String] ?? []) == Set(["name", "input", "output", "sends"]))
        #expect(changes.compactMap { $0["strip_index"] as? Int } == [0, 1, 6])
    }

    @Test func paddingPreservesOrderedSendsIncludingTheirModesAndClusterLevels() {
        func channel(_ padding: Int, mode: String = "pre_fader", levels: [Double?] = [0, 1070043136]) -> AuxBus.Strip {
            let empty = (0..<padding).map { SendSlotObservation(ordinal: $0, state: .observedEmpty) }
            var first = SendSlotObservation(ordinal: padding, state: .occupiedUnknownDestination,
                                            bypassed: false, destinationDisplay: "버스 3")
            first.mode = mode
            let second = SendSlotObservation(ordinal: padding + 1, state: .occupiedUnknownDestination,
                                             bypassed: true, destinationDisplay: "버스 1")
            return .init(name: "오디오 2", input: .source("입력 1"), output: .destination("스테레오 출력"),
                         sends: empty + [first, second],
                         knobs: [.init(ordinals: [padding, padding + 1], knobLevels: levels)])
        }
        #expect(channel(1) == channel(2))
        #expect(channel(1) != channel(2, mode: "post_pan"))
        #expect(channel(1) != channel(2, levels: [1070043136, 0]))
    }

    @Test func matchingBusCountsCannotHideAPeerSendEdit() {
        func source(_ sends: [SendSlotObservation]) -> AuxBus.Strip {
            AuxBus.Strip(name: "Source", input: .noSlot, output: .destination("Stereo Output"), sends: sends)
        }
        let old = SendSlotObservation(ordinal: 0, state: .occupiedUnknownDestination, levelRaw: 1,
                                      levelDescription: nil, bypassed: false, destinationDisplay: "Bus 1")
        var changed = old
        changed.bypassed = true
        let added = SendSlotObservation(ordinal: 1, state: .occupiedUnknownDestination, levelRaw: 0,
                                        levelDescription: nil, bypassed: false, destinationDisplay: "Bus 2")
        let aux = AuxBus.Strip(name: "Return", input: .source("Bus 2"), output: .destination("Stereo Output"), sends: [])
        #expect(AuxBus.landed(before: [source([old])], now: [source([changed, added]), aux],
                              source: 0, via: .send, bus: 2, mayCreate: true) == nil)
        #expect(AuxBus.landed(before: [source([old])], now: [source([old, added])],
                              source: 0, via: .send, bus: 2, mayCreate: true) == nil)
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

    /// #2048: a bus a strip feeds is listed as `Bus 1 ← Keys`. It is chosen, read back and put back, and `offered`
    /// keeps Logic's own text.
    @Test(arguments: ["Bus 1 ← Keys", "Bus 1 ← Keys  (버스 1)", "Bus 1  (버스 1) ← Keys"])
    func aBusWithASourceIsChosenReadAndPutBack(_ title: String) async throws {
        let f = FakeMixer()
        f.sideChainEntries = [("버스", [title, "Bus 2"])]
        let r = try await run(f, ["source": "bus:1", "expected_current": "none"])
        #expect(r["state"] as? String == "A", "\(r)")
        #expect((r["after"] as? [String: Any])?["number"] as? Int == 1)
        #expect(f.sideChain == title)
        let read = try await run(f, writing: false)
        #expect((read["source"] as? [String: Any])?["number"] as? Int == 1)
        #expect(read["title"] as? String == title)
        let offered = try #require(read["offered"] as? [String])
        #expect(offered == [title, "Bus 2"])
        #expect(try await run(f, ["source": "none", "expected_current": "bus:1"])["state"] as? String == "A")
        #expect(f.sideChain == "내부")
    }

    @Test func physicalTargetDoesNotBorrowAnIdenticallyNamedEditor() async throws {
        let f = FakeMixer()
        f.strips[1].name = f.strips[0].name
        f.strips[1].plugins = ["Compressor"]
        f.openEditor("Compressor", on: f.strips[1].name)
        let strip = try #require(f.b.makeAXRuntime().children(f.area).first)
        let owner = AXMixerStripBinding.Binding(window: f.window, mixer: f.area, strip: strip,
                                                document: "file:///tmp/Aux.logicx")
        let result = try await AXMixerStripBinding.$current.withValue(owner) {
            try await run(f, ["source": "bus:7"])
        }
        #expect(result["state"] as? String == "C")
        let resultAttempted = try #require(result["write_attempted"] as? Bool)
        #expect(!resultAttempted)
        #expect(f.editorIsOpen)
        #expect(f.sideChain == "내부")
    }

    @Test(arguments: ["same", "reordered", "source", "receiver", "title", "document", "insert"])
    func replayRequiresOriginalSideChainBindings(_ fault: String) async throws {
        let f = FakeMixer()
        f.strips[1].plugins = ["Compressor"]
        f.sideChain = "오디오 2 (Audio 2)  (오디오 2)"
        let result = try await run(f, ["source": "bus:7"])
        let inverse = try #require(result["inverse"] as? [String: Any])
        let params = try #require(inverse["params"] as? [String: Any])
        let token = try #require(params["inverse_id"] as? String)
        switch fault {
        case "reordered": f.tracks.reverse()
        case "source": f.replaceHeader(1)
        case "receiver": f.replaceHeader(0)
        case "document": f.b.setAttribute(f.window, kAXDocumentAttribute as String, "file:///tmp/Other.logicx")
        case "title": f.sideChainEntries[0].1[1] = "오디오 2 (Audio 9)"
        case "insert": f.redrawPeer(0)
        default: break
        }
        let replay = try await run(f, ["source": "track:오디오 2", "expected_current": "bus:7", "inverse_id": token])
        #expect(replay["state"] as? String == (fault == "same" ? "A" : "C"))
        #expect(f.sideChain == (fault == "same" ? "오디오 2 (Audio 2)  (오디오 2)" : "Bus 7  (버스 7)"))
    }

    @Test func offeredSourceWithoutAnActualTrackCannotBeSelected() async throws {
        let f = FakeMixer()
        f.sideChainEntries[0].1.append("Absent (Audio 9)")
        let result = try await run(f, ["source": "track:Absent"])
        #expect(result["state"] as? String == "C")
        let attempted = try #require(result["write_attempted"] as? Bool)
        #expect(!attempted)
        #expect(f.sideChain == "내부")
    }

    @Test func unknownCheckedSourceIsReadableOnly() async throws {
        let f = FakeMixer()
        f.sideChain = "External CV"
        f.sideChainEntries.append(("Other", [f.sideChain]))
        let read = try await run(f, writing: false)
        #expect(read["title"] as? String == f.sideChain)
        let offered = try #require(read["offered"] as? [String])
        #expect(offered.contains(f.sideChain))
        let write = try await run(f, ["source": "bus:7"])
        let writeAttempted = try #require(write["write_attempted"] as? Bool)
        #expect(!writeAttempted)
        #expect(f.sideChain == "External CV")
    }

    @Test func lostRestoreChoiceWithholdsInverse() async throws {
        let f = FakeMixer()
        f.sideChain = "Bus 7  (버스 7)"
        f.loseOriginalAfterSelection = true
        let result = try await run(f, ["source": "none", "expected_current": "bus:7"])
        #expect(f.sideChain == "내부")
        #expect(result["state"] as? String == "B")
        #expect(result["inverse"] == nil)
        #expect(!f.editorIsOpen)
    }

    @Test func sideChainHonorsCancellationBeforeChoice() async throws {
        let f = FakeMixer()
        let context = OperationTraceContext(cancellationRequested: { true })
        let result = try await OperationTraceContext.$current.withValue(context) {
            try await run(f, ["source": "bus:7"])
        }
        #expect(result["state"] as? String == "C")
        #expect(f.sideChain == "내부")
        #expect(!f.editorIsOpen)
    }

    @Test(arguments: [false, true])
    func sideChainReacquiresOpenAfterAConsumedPressAndReadsPastSeparators(writing: Bool) async throws {
        let f = FakeMixer()
        f.redrawOpenButton = true
        f.untitledSeparator = true
        let result = try await run(f, writing ? ["source": "input:1", "expected_current": "none"] : [:],
                                   writing: writing)
        #expect(result["state"] as? String == "A")
        let source = try #require(result[writing ? "after" : "source"] as? [String: Any])
        #expect(source["kind"] as? String == (writing ? "input" : "none"))
        #expect(!f.editorIsOpen)
    }

    @Test func sideChainReopensTheRedrawnSelectorOnTheSameInsert() async throws {
        let f = FakeMixer()
        f.redrawSideSelector = true
        let result = try await run(f, ["source": "input:1", "expected_current": "none"])
        #expect(result["state"] as? String == "A")
        #expect((result["after"] as? [String: Any])?["kind"] as? String == "input")
        #expect(!f.editorIsOpen)
    }

    @Test func aConsumedOpenDoesNotAuthorizeARetryOnAReplacementStrip() async throws {
        let f = FakeMixer()
        f.replaceInsertOnOpen = true
        let result = try await run(f, ["source": "input:1", "expected_current": "none"])
        #expect(result["state"] as? String == "C")
        #expect(f.insertPresses == 1)
        #expect(f.sideChain == "내부")
        #expect(!f.editorIsOpen)
    }

    @Test func ambiguousOriginalCannotAuthorizeChangeOrNoOp() async throws {
        let f = FakeMixer()
        f.sideChain = "Drums (Audio 1)"
        f.sideChainEntries = [("Audio", [f.sideChain, "Drums (Audio 2)"])]
        for target in ["none", "track:Drums"] {
            let result = try await run(f, ["source": target])
            #expect(result["state"] as? String == "C")
            #expect(f.sideChain == "Drums (Audio 1)")
        }
    }

    @Test func inverseCarriesTargetAndRefusesForeignEdit() async throws {
        let f = FakeMixer()
        let result = try await run(f, ["source": "bus:7"])
        let inverse = try #require(result["inverse"] as? [String: Any])
        let params = try #require(inverse["params"] as? [String: Any])
        #expect(params["track"] as? Int == 0)
        #expect((params["expected_current"] as? [String: Any])?["number"] as? Int == 7)
        f.sideChain = "Input 1  (입력 1)"
        let refused = try await run(f, ["source": "none", "expected_current": "bus:7"])
        #expect(refused["error"] as? String == "stale_snapshot")
        #expect(f.sideChain == "Input 1  (입력 1)")
    }

    @Test func aHiddenMixerIsShownForItAndHiddenAgain() async throws {
        let f = FakeMixer()
        f.hidden = true
        #expect(try await run(f, ["source": "bus:7"])["state"] as? String == "A")
        #expect(f.hidden)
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

    /// #291, 13.0.1, 2026-12-28: after a named track was chosen the pop-up said "Internal" for a while, then its new source.
    @Test func aCaptionThatCameLateNamesTheCheckedEntry() {
        let title = "오디오 1 (Audio 1)  (오디오 1)"
        for caption in [title, "오디오 1", "Audio 1", "오디오 1 (Audio 1)", "오디오…"] {
            #expect(SideChainSource.caption(caption, names: title), "\(caption)")
        }
        for caption in ["", "Internal", "오디오", "오디오 10", "Audio", "…", "(Audio 1"] {
            #expect(!SideChainSource.caption(caption, names: title), "\(caption)")
        }
        #expect(!SideChainSource.caption("Vox 1", names: "Vox 10 (Audio 10)"))
        #expect(SideChainSource.caption("Vox (dry)", names: "Vox (dry) (Audio 3)"))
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
