@preconcurrency import ApplicationServices
import Foundation
import Testing
@testable import LogicProMCP

/// Models what was measured on Logic Pro 13.0 (7801), ko-KR: the track-header rail's
/// AXSelectedChildren setter returns success and the selection does not move; writing the main
/// Mixer's AXSelectedChildren with a strip selects that strip's track and makes the strip the
/// Mixer's selected child. A strip that belongs to no track (an output) becomes the selected child
/// and leaves the track selection where it was. Header names, strip descriptions and strip order
/// are set independently, because on Logic they are independent: a strip is described by its
/// channel name, which a track rename leaves stale. Its name field reads its track's name. The
/// Mixer sits beside its own toolbar under one owner, as on Logic 13.0: a mode radio group
/// (Single, Tracks, All) and eight type-filter checkboxes.
final class Logic13SelectFixture: @unchecked Sendable {
    struct Strip {
        let description: String
        /// The header row this strip selects, or nil for a strip that belongs to no track.
        let owner: Int?
        init(_ description: String, _ owner: Int?) { self.description = description; self.owner = owner }
    }

    static let modeTitles = ["Single", "Tracks", "All"]

    let b = FakeAXRuntimeBuilder()
    let app: AXUIElement
    let window: AXUIElement
    let rail: AXUIElement
    let mixer: AXUIElement?
    let editor: AXUIElement
    private(set) var rows: [AXUIElement] = []
    private(set) var strips: [AXUIElement] = []
    private let owners: [Int?]
    private var fields: [AXUIElement] = []
    private(set) var events: [String] = []
    private(set) var helpReads = 0
    private(set) var activations = 0
    private(set) var revoked = false
    /// Withdraw the caller's permission as soon as a Mixer strip's own attributes are read: the
    /// reads a fallback makes to decide which strip to write.
    var revokeOnStripRead = false
    /// Replace this row's header element with a new one when a write selects it.
    var recycleRowOnSelect: Int?
    var renamePeers: [Int]?
    /// Refuse every Mixer write after this many, without moving anything.
    var mixerWritesAccepted: Int?
    var restoresMultiple = false
    var sharedChannelPeer: Int?
    private var mixerWrites = 0
    /// Called for every attribute read of every element, before the value is answered.
    var onAttributeRead: ((AXUIElement, String) -> Void)?
    private(set) var selectedRow = 0
    // LB-181: undoing a region split can focus a different track without
    // changing either selection. A Select on that focus moves only the Mixer.
    var focusedTrack: Int?
    private func focus(_ index: Int) {
        if focusedTrack != index { selectRow(index) }
        if focusedTrack != nil { focusedTrack = index }
    }
    func pressSelect(_ index: Int) {
        focus(index)
        if let mixer { b.setAttribute(mixer, kAXSelectedChildrenAttribute as String, [strips[index]]) }
    }
    /// The Mixer write sends the selection to this row instead of the requested one, and the
    /// selection returns to where it was after this many reads of any row's AXSelected.
    var wanderRowOnMixerWrite: Int?
    var wanderReadsBeforeReturn = 0
    private var wanderReturnRow: Int?
    private var wanderCountdown = 0
    /// The rail's AXSelectedChildren write moves the selection, as on Logic 12.
    var railWriteMoves = false
    /// Logic's process id as the runtime answers it.
    var pid: pid_t = 1_600_900
    /// An empty element in the window that every tree walk visits: its child reads count the walks.
    let walkProbe: AXUIElement?
    private(set) var probeReads = 0
    /// Shared by every `sharedRuntime`: what these runtimes learned about the rungs.
    let rungMemory = TrackRungMemory()

    init(headers: [String], strips stripSpecs: [Strip], selected: Int,
         withMixer: Bool = true, editorOpen: Bool = false, mode: Int = 1, filtersOff: Set<Int> = [],
         withWalkProbe: Bool = false) {
        walkProbe = withWalkProbe ? b.element(1_600_050) : nil
        owners = stripSpecs.map(\.owner)
        app = b.element(1_600_000)
        window = b.element(1_600_001)
        rail = b.element(1_600_002)
        mixer = withMixer ? b.element(1_600_003) : nil
        editor = b.element(1_600_004)
        b.setAttribute(window, kAXRoleAttribute as String, kAXWindowRole as String)
        b.setAttribute(window, kAXTitleAttribute as String, "Fix1600 - Tracks")
        b.setAttribute(window, kAXDocumentAttribute as String, "file:///tmp/Fix1600.logicx")
        b.setAttribute(rail, kAXRoleAttribute as String, kAXGroupRole as String)
        b.setAttribute(rail, kAXDescriptionAttribute as String, "Track Headers")
        b.setAttribute(editor, kAXRoleAttribute as String, kAXTextFieldRole as String)
        for (i, name) in headers.enumerated() {
            let row = b.element(1_600_100 + i)
            let field = b.element(1_600_200 + i)
            b.setAttribute(row, kAXRoleAttribute as String, kAXLayoutItemRole as String)
            b.setAttribute(field, kAXRoleAttribute as String, kAXTextFieldRole as String)
            b.setAttribute(field, kAXDescriptionAttribute as String, name)
            b.setChildren(field, [])
            b.setChildren(row, [field])
            rows.append(row)
            fields.append(field)
        }
        b.setChildren(rail, rows)
        var windowChildren: [AXUIElement] = [rail]
        if let mixer {
            b.setAttribute(mixer, kAXRoleAttribute as String, kAXGroupRole as String)
            b.setAttribute(mixer, kAXIdentifierAttribute as String, "Mixer")
            for (i, spec) in stripSpecs.enumerated() {
                let strip = b.element(1_600_300 + i)
                let name = b.element(1_600_400 + i)
                b.setAttribute(strip, kAXRoleAttribute as String, kAXLayoutItemRole as String)
                b.setAttribute(strip, kAXDescriptionAttribute as String, spec.description)
                b.setAttribute(strip, kAXParentAttribute as String, mixer)
                b.setAttribute(name, kAXRoleAttribute as String, kAXTextFieldRole as String)
                b.setAttribute(name, kAXDescriptionAttribute as String, AXLocalePolicy.mixerStripNameField.canonical)
                b.setAttribute(name, kAXValueAttribute as String, spec.owner.map { headers[$0] } ?? spec.description)
                b.setChildren(name, [])
                b.setChildren(strip, [name])
                strips.append(strip)
            }
            b.setChildren(mixer, strips)
            b.setAttributeSettable(mixer, kAXSelectedChildrenAttribute as String, true)
            let owner = b.element(1_600_005)
            let toolbar = b.element(1_600_006)
            let modeGroup = b.element(1_600_007)
            let filterGroup = b.element(1_600_008)
            for element in [owner, toolbar, filterGroup] {
                b.setAttribute(element, kAXRoleAttribute as String, kAXGroupRole as String)
            }
            b.setAttribute(modeGroup, kAXRoleAttribute as String, kAXRadioGroupRole as String)
            let radios = Self.modeTitles.enumerated().map { i, title -> AXUIElement in
                let radio = b.element(1_600_010 + i)
                b.setAttribute(radio, kAXRoleAttribute as String, kAXRadioButtonRole as String)
                b.setAttribute(radio, kAXDescriptionAttribute as String, title)
                b.setAttribute(radio, kAXValueAttribute as String, NSNumber(value: i == mode ? 1 : 0))
                b.setChildren(radio, [])
                return radio
            }
            let checkboxes = (0..<8).map { i -> AXUIElement in
                let box = b.element(1_600_020 + i)
                b.setAttribute(box, kAXRoleAttribute as String, kAXCheckBoxRole as String)
                b.setAttribute(box, kAXValueAttribute as String, NSNumber(value: filtersOff.contains(i) ? 0 : 1))
                b.setChildren(box, [])
                return box
            }
            b.setChildren(modeGroup, radios)
            b.setChildren(filterGroup, checkboxes)
            b.setChildren(toolbar, [modeGroup, filterGroup])
            b.setChildren(owner, [toolbar, mixer])
            b.setAttribute(mixer, kAXParentAttribute as String, owner)
            mixerPane = [owner]
            windowChildren.append(owner)
        }
        if let walkProbe {
            b.setAttribute(walkProbe, kAXRoleAttribute as String, kAXGroupRole as String)
            b.setChildren(walkProbe, [])
            windowChildren.append(walkProbe)
        }
        b.setChildren(window, windowChildren)
        b.setChildren(app, [window])
        b.setAttribute(app, kAXWindowsAttribute as String, [window])
        b.setAttribute(app, kAXMainWindowAttribute as String, window)
        b.setAttribute(app, kAXFocusedUIElementAttribute as String, editorOpen ? editor : rail)
        selectRow(selected)
    }

    // LB-182. These fixtures expose at most one region per track.
    var regionsByTrack: [Int: AXUIElement] = [:]
    var regionWrites = 0
    var ignoreRegionWrites = false
    var selectionHistory: [Int] = []

    var selectedRegions: [Int] {
        regionsByTrack.compactMap { track, item in
            b.attributeValue(item, kAXSelectedAttribute) as? Bool == true ? track : nil
        }.sorted()
    }

    /// Select one row exclusively and give the Mixer that row's strip as its selected child.
    private func selectRow(_ target: Int) {
        if !regionsByTrack.isEmpty {
            selectionHistory.append(target)
            let before = selectedRegions
            for (track, region) in regionsByTrack {
                b.setAttribute(region, kAXSelectedAttribute, track == target && (before.isEmpty || before.contains(track)))
            }
        }
        selectedRow = target
        if recycleRowOnSelect == target {
            let replacement = b.element(1_600_150 + target)
            b.setAttribute(replacement, kAXRoleAttribute as String, kAXLayoutItemRole as String)
            b.setChildren(replacement, [fields[target]])
            rows[target] = replacement
            b.setChildren(rail, rows)
        }
        for (i, row) in rows.enumerated() {
            b.setAttribute(row, kAXSelectedAttribute as String, NSNumber(value: i == target ? 1 : 0))
        }
        b.setAttribute(rail, kAXSelectedChildrenAttribute as String, [rows[target]])
        if let mixer, let strip = owners.firstIndex(where: { $0 == target }) {
            b.setAttribute(mixer, kAXSelectedChildrenAttribute as String, [strips[strip]])
        }
    }

    func redrawStrips() {
        guard let mixer, let selection = ControlSelection.Mixer.read(runtime)?.selected else { return }
        strips = strips.enumerated().map { i, old in
            let strip = b.element(1_609_000 + i)
            b.setAttribute(strip, kAXRoleAttribute, kAXLayoutItemRole)
            b.setAttribute(strip, kAXParentAttribute, mixer)
            b.setAttribute(strip, kAXDescriptionAttribute, AXHelpers.getDescription(old, runtime: runtime.ax) ?? "")
            b.setChildren(strip, AXHelpers.getChildren(old, runtime: runtime.ax))
            b.setChildren(old, [])
            return strip
        }
        b.setChildren(mixer, strips)
        b.setAttribute(mixer, kAXSelectedChildrenAttribute, selection.map { strips[$0] })
    }

    /// Add a second selected row without changing the Mixer.
    func alsoSelect(_ row: Int) {
        b.setAttribute(rows[row], kAXSelectedAttribute as String, NSNumber(value: 1))
    }

    /// Several rows selected, as Command-clicks leave them: the Mixer holds the strips of all of them.
    func selectTogether(_ targets: [Int]) {
        for (i, row) in rows.enumerated() {
            b.setAttribute(row, kAXSelectedAttribute as String, NSNumber(value: targets.contains(i) ? 1 : 0))
        }
        if let mixer {
            b.setAttribute(mixer, kAXSelectedChildrenAttribute as String,
                           targets.compactMap { target in owners.firstIndex { $0 == target }.map { strips[$0] } })
        }
    }

    var mixerSelectedStrip: Int? {
        guard let mixer, let selected = b.attributeValue(mixer, kAXSelectedChildrenAttribute as String) as? [AXUIElement],
              selected.count == 1 else { return nil }
        return strips.firstIndex { CFEqual($0, selected[0]) }
    }

    /// One runtime for every call that uses it, so what it learns about the rungs carries over, as
    /// the production runtime's does.
    var sharedRuntime: AXLogicProElements.Runtime {
        let base = runtime
        return AXLogicProElements.Runtime(
            logicProPID: { [self] in pid }, ax: base.ax, executeAppleScript: base.executeAppleScript,
            rungMemory: rungMemory)
    }

    private var mixerButton: AXUIElement?
    private var mixerPane: [AXUIElement] = []
    var mixerIsShown: Bool { b.makeAXRuntime().children(window).contains { child in mixerPane.contains { CFEqual($0, child) } } }

    /// Hides the Mixer behind the control bar's button, with a region in focus as after a click on one.
    func hideMixerWithRegionInFocus() {
        let bar = b.element(1_600_060), button = b.element(1_600_061), region = b.element(1_600_062)
        let play = b.element(1_600_063)
        b.setAttribute(bar, kAXRoleAttribute as String, kAXGroupRole as String)
        b.setAttribute(bar, kAXDescriptionAttribute as String, "Control Bar")
        for (box, name) in [(button, "Mixer"), (play, "Play")] {
            b.setAttribute(box, kAXRoleAttribute as String, kAXCheckBoxRole as String)
            b.setAttribute(box, kAXDescriptionAttribute as String, name)
            b.setAttribute(box, kAXValueAttribute as String, NSNumber(value: 0))
        }
        b.setChildren(bar, [play, button])
        b.setAttribute(region, kAXRoleAttribute as String, kAXLayoutItemRole as String)
        b.setAttribute(app, kAXFocusedUIElementAttribute as String, region)
        mixerButton = button
        b.setChildren(window, [rail, bar])
    }

    var mixerCanOpen = true
    private func pressMixerButton() {
        guard mixerCanOpen else { events.append("show_blocked"); return }
        let shows = !mixerIsShown
        b.setAttribute(mixerButton!, kAXValueAttribute as String, NSNumber(value: shows ? 1 : 0))
        let retained = b.makeAXRuntime().children(window).filter { child in !mixerPane.contains { CFEqual(child, $0) } }
        b.setChildren(window, retained + (shows ? mixerPane : []))
        events.append(shows ? "mixer_shown" : "mixer_hidden")
    }

    func toggleRuntime(plainSucceeds: Bool = false, guarded: Bool = false,
                       onToggle: (@Sendable ([String: String]) -> ChannelResult)? = nil) -> AccessibilityChannel.Runtime {
        AccessibilityChannel.Runtime(
            isTrusted: { true }, isLogicProRunning: { true }, appRoot: { [self] in app },
            transportState: { .error("unused") }, toggleTransportButton: { _ in .error("unused") },
            setTempo: { _ in .error("unused") }, setCycleRange: { _ in .error("unused") },
            tracks: { .error("unused") }, selectedTrack: { .error("unused") }, selectTrack: { [self] params in
                guard version != nil, let index = params["index"].flatMap(Int.init) else { return .error("unused") }
                return await publicSelect(index)
            },
            setTrackToggle: { [self] params, _ in
                events.append(mixerIsShown ? "toggle_visible" : "toggle_hidden")
                if let onToggle { return onToggle(params) }
                if plainSucceeds || mixerIsShown { return .success(HonestContract.encodeStateA(extras: ["observed": true])) }
                return .error(Self.firstRefusal)
            }, renameTrack: { _ in .error("unused") }, mixerState: { .error("unused") },
            channelStrip: { _ in .error("unused") }, setMixerValue: { _, _ in .error("unused") },
            projectInfo: { .error("unused") }, canPostEvents: { false }, logicRuntime: runtime, observesWriteEffects: guarded)
    }

    static let firstRefusal = HonestContract.encodeStateC(error: .unsupportedState, hint: "first toggle",
        extras: ["selection_error": "selection_not_exclusive", "write_attempted": false])

    var menuPressed = false
    var refuseCancel = false
    var unreadMenuRole = false
    var cancelAttempted = false
    var menuDelay = 0.0
    private var delayedUntil: Double?

    func foldMixerToolbar(showMode: Bool = false, showFilters: Bool = false, menu: Bool = true, otherRows: [String] = []) {
        let more = b.element(1_600_070)
        b.setAttribute(more, kAXRoleAttribute as String, kAXMenuButtonRole as String)
        b.setChildren(more, [])
        b.setAttribute(b.element(1_600_006), kAXDescriptionAttribute as String, "mixer")
        let menuRoot = b.element(1_602_000)
        b.setRole(menuRoot, kAXMenuRole as String)
        let titles = ["Single", "Tracks", "All", "Audio", "Inst", "Aux", "Bus", "Input", "Output", "Master/VCA", "MIDI"]
        let items = titles.enumerated().map { index, title -> AXUIElement in
            let item = b.element(1_602_001 + index)
            b.setRole(item, kAXMenuItemRole as String)
            b.setAttribute(item, kAXTitleAttribute as String, title)
            b.setAttribute(item, "AXMenuItemMarkChar", index == 1 || index >= 3 ? "✓" : "")
            return item
        }
        let others = otherRows.enumerated().map { index, title -> AXUIElement in
            let item = b.element(1_602_030 + index)
            b.setRole(item, kAXMenuItemRole as String)
            b.setAttribute(item, kAXTitleAttribute as String, title)
            return item
        }
        b.setChildren(menuRoot, (showMode ? Array(items.dropFirst(3)) : items) + others)
        var controls: [AXUIElement] = []
        if showMode { controls.append(b.element(1_600_007)) }
        if showFilters { controls.append(b.element(1_600_008)) }
        if menu { controls.append(more) }
        let width = b.element(1_600_080)
        b.setRole(width, kAXRadioGroupRole as String)
        let widths = [1, 0].map { value -> AXUIElement in
            let button = b.element(1_600_081 + value)
            b.setRole(button, kAXRadioButtonRole as String)
            b.setAttribute(button, kAXValueAttribute, value)
            return button
        }
        b.setChildren(width, widths)
        controls.append(width)
        b.setChildren(b.element(1_600_006), controls)
    }

    func setDocument(_ document: String) { b.setAttribute(window, kAXDocumentAttribute as String, document) }

    /// Show the Mixer in All view: the Mixer route refuses it.
    func showMixerInAllView() {
        for i in 0..<3 { b.setAttribute(b.element(1_600_010 + i), kAXValueAttribute as String, NSNumber(value: i == 2 ? 1 : 0)) }
    }

    func showMixerInTracksView() {
        for i in 0..<3 { b.setAttribute(b.element(1_600_010 + i), kAXValueAttribute as String, NSNumber(value: i == 1 ? 1 : 0)) }
    }

    private func countProbe(_ element: AXUIElement) {
        axCalls += 1
        if let walkProbe, CFEqual(element, walkProbe) { probeReads += 1 }
    }

    private(set) var axCalls = 0
    var lagStrip = false
    private var pendingStrip: Int?
    var redraw = false
    var shiftAfter: Int?
    var version: String?
    /// Another application's pid: Logic is behind it.
    var frontPID: pid_t?
    var focusErrors: [AXError] = []
    var missingFocusReads = 0
    var missingFocusReadTakes: TimeInterval = 0
    /// The Tracks area above the regions. A focus write on it lands unless `tracksGroupTakesFocus` is off.
    var tracksGroup: AXUIElement?
    var tracksGroupTakesFocus = true
    var runtime: AXLogicProElements.Runtime {
        let base = b.makeLogicRuntime(
            pid: pid, appElement: app,
            attributeValueHandler: { [self] element, attribute in
                axCalls += 1
                if cancelAttempted && unreadMenuRole, CFEqual(element, b.element(1_602_000)),
                   attribute == kAXRoleAttribute as String { return .some(nil) }
                if CFEqual(element, app), attribute == kAXFocusedUIElementAttribute as String, missingFocusReads > 0 {
                    missingFocusReads -= 1
                    if missingFocusReadTakes > 0 { Thread.sleep(forTimeInterval: missingFocusReadTakes) }
                    return .some(nil)
                }
                if CFEqual(element, app), attribute == kAXFocusedUIElementAttribute as String, !focusErrors.isEmpty { return .some(nil) }
                if let mixer, CFEqual(element, mixer), attribute == kAXSelectedChildrenAttribute as String,
                   let next = pendingStrip {
                    pendingStrip = nil
                    b.setAttribute(mixer, attribute, [strips[next]])
                    return .some([strips[0]] as NSArray)
                }
                onAttributeRead?(element, attribute)
                if wanderCountdown > 0, attribute == kAXSelectedAttribute as String {
                    wanderCountdown -= 1
                    if wanderCountdown == 0, let back = wanderReturnRow { wanderReturnRow = nil; selectRow(back) }
                }
                if attribute == kAXHelpAttribute as String { helpReads += 1 }
                if revokeOnStripRead, strips.contains(where: { CFEqual($0, element) }),
                   ![kAXRoleAttribute as String, kAXIdentifierAttribute as String,
                     kAXChildrenAttribute as String].contains(attribute) {
                    revoked = true
                }
                return nil
            },
            attributeValueResultHandler: { [self] element, key in
                guard CFEqual(element, app), key == kAXFocusedUIElementAttribute as String,
                      !focusErrors.isEmpty else { return nil }
                return .failure(.init(raw: focusErrors.removeFirst().rawValue))
            },
            childrenHandler: { [self] element in
                countProbe(element)
                if CFEqual(element, b.element(1_600_070)) {
                    if cancelAttempted && refuseCancel && !unreadMenuRole { return [] }
                    if let delayedUntil, menuPressed, ReadbackPoll.timing.now() < delayedUntil { return [] }
                }
                return nil
            },
            childrenResultHandler: { [self] element in
                countProbe(element)
                if CFEqual(element, b.element(1_600_070)) {
                    if cancelAttempted && refuseCancel && !unreadMenuRole {
                        return .failure(.init(raw: AXError.cannotComplete.rawValue))
                    }
                    if let delayedUntil, menuPressed, ReadbackPoll.timing.now() < delayedUntil { return .success([]) }
                }
                return nil
            },
            setAttributeHandler: { [self] element, attribute, value in
                axCalls += 1
                if let tracksGroup, CFEqual(element, tracksGroup), attribute == kAXFocusedAttribute as String {
                    events.append("focus_tracks_area")
                    guard tracksGroupTakesFocus else { return true }
                    focusErrors = []
                    b.setAttribute(app, kAXFocusedUIElementAttribute, tracksGroup)
                    return true
                }
                if attribute == kAXSelectedAttribute as String,
                   let track = regionsByTrack.first(where: { CFEqual($0.value, element) })?.key {
                    guard (value as? NSNumber)?.boolValue == true else { return false }
                    regionWrites += 1
                    if !ignoreRegionWrites { b.setAttribute(element, attribute, !selectedRegions.contains(track)) }
                    return true
                }
                if let renamePeers, let index = fields.firstIndex(where: { CFEqual($0, element) }),
                   attribute == kAXValueAttribute as String, let name = value as? String {
                    events.append("rename:\(index)")
                    guard mixerSelectedStrip == index else { return false }
                    for i in [index] + renamePeers {
                        b.setAttribute(fields[i], kAXDescriptionAttribute, name)
                        b.setAttribute(b.element(1_600_400 + i), kAXValueAttribute, name)
                    }
                    return true
                }
                if CFEqual(element, rail), attribute == kAXSelectedChildrenAttribute as String {
                    events.append("rail_write")
                    if railWriteMoves, let row = (value as? [AXUIElement])?.first,
                       let target = rows.firstIndex(where: { CFEqual($0, row) }) {
                        selectRow(target)
                    }
                    return true // acknowledged, selection does not move on Logic 13
                }
                if let mixer, CFEqual(element, mixer), attribute == kAXSelectedChildrenAttribute as String,
                   let strip = (value as? [AXUIElement])?.first,
                   let i = strips.firstIndex(where: { CFEqual($0, strip) }) {
                    events.append("mixer_write:\(i)")
                    mixerWrites += 1
                    if let accepted = mixerWritesAccepted, mixerWrites > accepted { return false }
                    if restoresMultiple, let targets = value as? [AXUIElement], targets.count > 1 {
                        selectTogether(targets.compactMap { item in strips.firstIndex { CFEqual($0, item) } })
                        return true
                    }
                    if let wander = wanderRowOnMixerWrite {
                        wanderReturnRow = selectedRow
                        wanderCountdown = wanderReadsBeforeReturn
                        selectRow(wander)
                        return true
                    }
                    if let owner = owners[i] {
                        focus(owner)
                        if let sharedChannelPeer { alsoSelect(sharedChannelPeer) }
                    }
                    b.setAttribute(mixer, kAXSelectedChildrenAttribute as String, [strips[i]])
                    if lagStrip { pendingStrip = i }
                    if redraw { redraw = false; redrawStrips() }
                    return true
                }
                events.append("other_write:\(attribute)")
                return false
            },
            performActionHandler: { [self] element, action in
                if CFEqual(element, b.element(1_600_070)), action == kAXPressAction as String {
                    menuPressed = true
                    if menuDelay > 0 { delayedUntil = ReadbackPoll.timing.now() + menuDelay }
                    b.setChildren(element, [b.element(1_602_000)])
                    return true
                }
                if CFEqual(element, b.element(1_602_000)), action == kAXCancelAction as String {
                    cancelAttempted = true
                    if refuseCancel { return false }
                    b.setChildren(b.element(1_600_070), [])
                    return true
                }
                if let mixerButton, CFEqual(element, mixerButton) { pressMixerButton(); return true }
                events.append("action:\(action)")
                return false
            }
        )
        guard let version else { return base }
        var live = AXLogicProElements.Runtime(logicProPID: { [self] in pid }, ax: base.ax,
            executeAppleScript: base.executeAppleScript, onScreenWindowList: { nil },
            focusedApplicationPID: { [self] in frontPID }, observeHost: { _ in .init(logicVersion: version) })
        live.modifiersDown = { [self] in shiftAfter == mixerWrites ? .maskShift : [] }
        return live
    }

    var processRuntime: ProcessUtils.Runtime {
        ProcessUtils.Runtime(
            logicProPID: { 1_600_900 }, fallbackLogicProPID: { 1_600_900 }, logicProRunning: { true },
            activateLogicPro: { [self] in activations += 1; if !activationFails { frontmost = true }; return true },
            logicIsFrontmost: { [self] in
                if !frontmostScript.isEmpty { return frontmostScript.removeFirst() }
                return frontmost
            },
            logicProBundleURL: { nil }
        )
    }

    /// What `logicIsFrontmost` answers. An activation makes it true unless `activationFails`.
    var frontmost = true
    var activationFails = false
    /// The first reads answer from this script, one per read; later reads answer `frontmost`.
    var frontmostScript: [Bool] = []

    func select(_ index: Int) -> Bool {
        AXLogicProElements.selectTrackViaAX(at: index, runtime: runtime)
    }

    func outcome(_ index: Int) -> AXLogicProElements.TrackSelectionOutcome {
        AXLogicProElements.selectTrackOutcome(at: index, runtime: runtime)
    }

    func publicSelect(_ index: Int) async -> ChannelResult {
        await AccessibilityChannel.defaultSelectTrack(
            params: ["index": "\(index)"], runtime: runtime, processRuntime: processRuntime)
    }

    func verify(_ index: Int) async -> AccessibilityChannel.TrackSelectionVerification {
        await AccessibilityChannel.verifyTrackSelection(index: index, runtime: runtime)
    }
}

func inOrder(_ names: [String]) -> [Logic13SelectFixture.Strip] {
    names.enumerated().map { .init($1, $0) }
}

@Suite("Issue 1600: tracks.select on Logic 13")
struct Issue1600TrackSelectLogic13Tests {
    private let names = ["Audio 1", "Audio 2", "Deluxe Classic", "Studio Grand"]

    @Test(arguments: ["13.0", "13.0.1", "14.1", "12.3.1", "unknown", "13.x"])
    func versionChoosesFirstWrite(_ version: String) async {
        let f = Logic13SelectFixture(headers: names, strips: inOrder(names), selected: 2)
        f.version = version
        f.railWriteMoves = true
        f.hideMixerWithRegionInFocus()
        let result = await f.publicSelect(1)
        #expect(channelResultIsVerified(result))
        if ["13.0", "13.0.1", "14.1"].contains(version) {
            #expect(f.events == ["mixer_shown", "mixer_write:1", "mixer_hidden"])
        } else {
            #expect(f.events == ["rail_write"])
        }
    }

    @Test(arguments: [false, true])
    func explicitNoFocusCannotBeRetriedPastAChangedAnswer(_ changes: Bool) async {
        let f = Logic13SelectFixture(headers: names, strips: inOrder(names), selected: 2)
        f.b.setAttribute(f.app, kAXFocusedWindowAttribute, f.window)
        f.focusErrors = Array(repeating: .noValue, count: changes ? 1 : 100)
        if changes { f.b.setAttribute(f.app, kAXFocusedUIElementAttribute, f.editor) }
        let runtime = AXLogicProElements.Runtime(logicProPID: { [f] in f.pid }, ax: f.runtime.ax, onScreenWindowList: { [] })
        let result = await AccessibilityChannel.defaultSelectTrack(
            params: ["index": "0"], runtime: runtime, processRuntime: f.processRuntime)
        if changes {
            #expect(result.message.contains("focus_unreadable"))
            #expect(f.events.isEmpty)
        } else {
            #expect(channelResultIsVerified(result))
            #expect(await f.verify(0) == .verified)
        }
    }

    @Test func selectionClassifiesTheSecondFocusReading() async {
        let f = Logic13SelectFixture(headers: names, strips: inOrder(names), selected: 2)
        f.missingFocusReads = 1
        let result = await f.publicSelect(0)
        #expect(channelResultIsVerified(result), "\(result.message)")
        #expect(await f.verify(0) == .verified)
    }

    /// The second reading came only within 100 ms of the first (a CI runner on 12-31 missed that three times in a row, and
    /// a busy Mac refused the selection for it).
    @Test func aSlowFirstFocusReadingStillGetsItsSecond() async {
        let f = Logic13SelectFixture(headers: names, strips: inOrder(names), selected: 2)
        f.missingFocusReads = 1
        f.missingFocusReadTakes = 0.15
        let result = await f.publicSelect(0)
        #expect(channelResultIsVerified(result), "\(result.message)")
        #expect(f.missingFocusReads == 0)
    }

    @Test func stoppedFocusSearchDoesNotRetry() async {
        let f = Logic13SelectFixture(headers: names, strips: inOrder(names), selected: 2)
        f.missingFocusReads = 2
        let context = OperationTraceContext(mutationGateAcquired: true,
            cancellationRequested: { f.missingFocusReads < 2 })
        let result = await OperationTraceContext.$current.withValue(context) { await f.publicSelect(0) }
        #expect(!channelResultIsVerified(result))
        #expect(f.missingFocusReads == 1)
        #expect(f.events.isEmpty)
    }

    @Test(arguments: [0, 8, 60])
    func unreadableFocusExplainsOnlyACoveredRail(_ height: Int) async {
        let f = Logic13SelectFixture(headers: names, strips: inOrder(names), selected: 2)
        let viewport = f.b.element(1_600_999)
        f.b.setRole(viewport, kAXScrollAreaRole as String)
        f.b.setAttribute(f.rail, kAXParentAttribute as String, viewport)
        f.b.setAttribute(viewport, kAXPositionAttribute as String, axPoint(10, 100))
        f.b.setAttribute(viewport, kAXSizeAttribute as String, axSize(200, CGFloat(height)))
        for (i, row) in f.rows.enumerated() {
            f.b.setAttribute(row, kAXPositionAttribute as String, axPoint(10, 110 + CGFloat(i) * 40))
            f.b.setAttribute(row, kAXSizeAttribute as String, axSize(200, 40))
        }
        f.missingFocusReads = 100
        let result = await f.publicSelect(0)
        #expect(result.message.contains("focus_unreadable"))
        if height < 10 {
            #expect(result.message.contains("covers the track list"))
        } else {
            #expect(!result.message.contains("covers the track list"))
        }
        #expect(f.events.isEmpty)
    }

    @Test func selectionRefusesPersistentlyUnreadableFocus() async {
        let f = Logic13SelectFixture(headers: names, strips: inOrder(names), selected: 2)
        f.missingFocusReads = 100
        let result = await f.publicSelect(0)
        #expect(result.message.contains("focus_unreadable"))
        #expect(f.missingFocusReads < 99)
        #expect(f.events.isEmpty)
        #expect(f.activations == 0)
        #expect(await f.verify(2) == .verified)
    }

    @Test(arguments: ["clear", "error", "secondError", "window", "sheet", "menu", "popup", "missingMenuState"])
    func emptyProjectFocus(_ scenario: String) async {
        let f = Logic13SelectFixture(headers: names, strips: inOrder(names), selected: 2)
        f.version = "13.0.1"
        let bar = f.b.element(1_608_000), item = f.b.element(1_608_001)
        f.b.setAttribute(f.app, kAXFocusedWindowAttribute, scenario == "window" ? f.editor : f.window)
        f.b.setAttribute(f.app, kAXMenuBarAttribute, bar)
        f.b.setChildren(bar, [item])
        if scenario != "missingMenuState" { f.b.setAttribute(item, kAXSelectedAttribute, scenario == "menu") }
        if scenario == "sheet" || scenario == "popup" {
            f.b.setAttribute(f.editor, kAXRoleAttribute, scenario == "sheet" ? kAXSheetRole : kAXMenuRole)
            f.b.setChildren(f.window, [f.rail, f.editor])
        }
        f.focusErrors = [scenario == "error" ? .cannotComplete : .noValue,
                         scenario == "secondError" ? .cannotComplete : .noValue]
        let result = await f.publicSelect(1)
        if scenario == "clear" {
            #expect(f.focusErrors.isEmpty)
            #expect(channelResultIsVerified(result))
            #expect(f.events == ["mixer_write:1"])
            f.focusErrors = [.noValue, .noValue]
            #expect(AccessibilityChannel.toggleFocusRefusal(runtime: f.runtime) != nil)
        } else {
            #expect(decodedJSONObject(result.message)?["focus_guard"] as? String == "focus_unreadable")
            #expect(f.events.isEmpty)
        }
    }

    @Test(arguments: ["filters", "wide", "partial", "named"])
    func stripWidthRadiosCannotBeMistakenForTheModeGroup(layout: String) {
        let f = Logic13SelectFixture(headers: names, strips: inOrder(names), selected: 1)
        f.foldMixerToolbar(showMode: layout != "partial", showFilters: layout == "wide")
        let toolbar = f.b.element(1_600_006), widths = f.b.element(1_600_071)
        f.b.setRole(widths, kAXRadioGroupRole as String)
        let buttons = [1, 0].map { value -> AXUIElement in
            let button = f.b.element(1_600_072 + value)
            f.b.setRole(button, kAXRadioButtonRole as String)
            f.b.setAttribute(button, kAXValueAttribute as String, value)
            return button
        }
        if layout == "named" { f.b.setAttribute(buttons[0], kAXDescriptionAttribute as String, "Tracks") }
        f.b.setChildren(widths, buttons)
        f.b.setChildren(toolbar, f.b.makeAXRuntime().children(toolbar) + [widths])
        if layout == "partial" || layout == "named" {
            let result = AXLogicProElements.selectTrackOutcome(at: 3, runtime: f.runtime, requireMixer: true)
            #expect(result == .mixerRefused("mixer_view_unread"))
            #expect(f.events.isEmpty)
        } else {
            #expect(f.outcome(3) == .selected)
            #expect(f.mixerSelectedStrip == 3)
        }
    }

    @Test(arguments: [true, false])
    func foldedFilterOffWithAlignedNamesRefuses(showMode: Bool) {
        let f = Logic13SelectFixture(headers: names, strips: inOrder(names), selected: 2)
        f.foldMixerToolbar(showMode: showMode)
        f.b.setAttribute(f.b.element(1_602_011), "AXMenuItemMarkChar", "")
        let result = AXLogicProElements.selectTrackOutcome(at: 3, runtime: f.runtime, requireMixer: true)
        #expect(result == .mixerRefused("mixer_type_filter_off"))
        #expect(f.events.isEmpty)
        #expect(f.b.makeAXRuntime().children(f.b.element(1_600_070)).isEmpty)
    }

    /// The narrower the toolbar, the more it folds in. A second row for one type is still no proof.
    @Test(arguments: [false, true])
    func rowsThatAreNeitherModeNorTypeAreSkipped(twice: Bool) {
        let f = Logic13SelectFixture(headers: names, strips: inOrder(names), selected: 2)
        f.foldMixerToolbar(otherRows: ["Narrow Strips", twice ? "Audio" : "Wide Strips"])
        let outcome = f.outcome(3)
        if twice { #expect(outcome != .selected) } else { #expect(outcome == .selected) }
        #expect(f.b.makeAXRuntime().children(f.b.element(1_600_070)).isEmpty)
    }

    @Test(arguments: ["deadline", "late", "unread", "role"])
    func foldedMenuCleanup(fault: String) {
        let f = Logic13SelectFixture(headers: names, strips: inOrder(names), selected: 2)
        f.foldMixerToolbar()
        f.unreadMenuRole = fault == "role"
        f.refuseCancel = fault == "unread" || f.unreadMenuRole
        let clock = TestReadbackClock()
        // Past the 800 ms acquisition bound, inside the cleanup wait.
        if fault == "late" { f.menuDelay = 0.95 }
        let context = OperationTraceContext(
            cancellationRequested: { fault == "deadline" && f.menuPressed },
            admitPhysicalEffect: { fault != "deadline" || !f.menuPressed })
        let result = ReadbackPoll.$timing.withValue(clock.timing) {
            OperationTraceContext.$current.withValue(context) {
                AXLogicProElements.selectTrackOutcome(at: 3, runtime: f.runtime, requireMixer: true)
            }
        }
        #expect(f.cancelAttempted)
        if !f.refuseCancel { #expect(f.b.makeAXRuntime().children(f.b.element(1_600_070)).isEmpty) }
        #expect(result != .selected)
        #expect(f.events.isEmpty)
    }

    /// #1906, 13.0.1, 2026-12-28: opening the folded menu brought Logic to the front while the user typed elsewhere.
    @Test(arguments: ["selected", "behind", "behind_names", "front"])
    func theFoldedMenuStaysClosedWhereTheSelectionIsTheProof(_ state: String) {
        let f = Logic13SelectFixture(headers: names, strips: state == "behind_names" ? Array(inOrder(names).reversed()) : inOrder(names),
                                     selected: state == "selected" ? 3 : 2)
        f.version = "13.0.1"
        f.frontPID = state == "front" || state == "selected" ? nil : 1
        f.foldMixerToolbar()
        let outcome = f.outcome(3)
        if state != "behind_names" { #expect(outcome == .selected) }
        #expect(["front", "behind_names"].contains(state) ? f.menuPressed : !f.menuPressed)
        let written = f.events.contains("mixer_write:3")
        #expect(["behind", "front"].contains(state) ? written : !written)
    }

    @Test func missingFoldedFilterCannotBeInferredFromAlignedNames() {
        let f = Logic13SelectFixture(headers: names, strips: inOrder(names), selected: 2)
        f.foldMixerToolbar()
        let menu = f.b.element(1_602_000)
        f.b.setChildren(menu, Array(f.b.makeAXRuntime().children(menu).dropLast()))
        let result = AXLogicProElements.selectTrackOutcome(at: 3, runtime: f.runtime, requireMixer: true)
        #expect(result == .mixerRefused("mixer_type_filters_unread"))
        #expect(f.events.isEmpty)
        #expect(f.b.makeAXRuntime().children(f.b.element(1_600_070)).isEmpty)
    }

    private func filterRail(_ f: Logic13SelectFixture) {
        let b = f.b
        let scroll = b.element(1_609_010), headers = b.element(1_609_011), split = b.element(1_609_012)
        let tools = b.element(1_609_013), group = b.element(1_609_014), hide = b.element(1_609_015)
        for node in [headers, split, tools] { b.setRole(node, kAXSplitGroupRole as String) }
        b.setRole(scroll, kAXScrollAreaRole as String)
        b.setRole(group, kAXGroupRole as String)
        b.setRole(hide, kAXCheckBoxRole as String)
        b.setAttribute(hide, kAXDescriptionAttribute, AXLocalePolicy.trackHiddenViewControl.canonical)
        b.setAttribute(hide, kAXValueAttribute, 0)
        b.setAttribute(hide, kAXWindowAttribute, f.window)
        b.setChildren(group, [hide])
        b.setChildren(tools, [group])
        b.setChildren(split, [headers, tools])
        b.setChildren(headers, [scroll])
        b.setChildren(scroll, [f.rail])
        b.setChildren(f.window, b.makeAXRuntime().children(f.window).map { CFEqual($0, f.rail) ? split : $0 })
        for (child, parent) in [(scroll, headers), (headers, split), (split, f.window), (f.rail, scroll)] {
            b.setAttribute(child, kAXParentAttribute, parent)
        }
        for row in f.rows { b.setAttribute(row, kAXParentAttribute, f.rail) }
    }

    @Test(arguments: [1, 2])
    func hiddenStripDoesNotOwnTheVisibleTwin(_ mode: Int) async {
        let f = Logic13SelectFixture(headers: ["Lead", "Keys", "Bass"],
            strips: [.init("Lead", 0), .init("Keys", nil), .init("Keys", 1), .init("Bass", 2)],
            selected: 0, mode: mode)
        filterRail(f)
        f.version = "13.0.1"
        let result = await f.publicSelect(1)
        #expect(channelResultIsVerified(result))
        #expect(f.selectedRow == 1)
        #expect(f.mixerSelectedStrip == 2)
    }

    @Test(arguments: ["lands", "ignored", "foreign", "snapshot", "snapshot_ignored"])
    func restoreSecondaryHeader(_ outcome: String) async throws {
        let f = Logic13SelectFixture(headers: ["Lead", "Keys", "Keys", "Bass"],
            strips: [.init("Lead", 0), .init("Keys", 1), .init("Bass", 3)], selected: 1)
        f.version = "13.0.1"
        f.railWriteMoves = true
        let selected = await f.publicSelect(2)
        #expect(channelResultIsVerified(selected))
        var pair = try #require(ControlSelection.Pairing(f.runtime, 0))
        f.pressSelect(0)
        pair.expected = .init(rows: [0], strips: [0])
        f.railWriteMoves = !outcome.hasSuffix("ignored")
        if outcome == "foreign" { f.wanderRowOnMixerWrite = 3 }
        let snapshot = ControlSelection.Snapshot(runtime: f.runtime, rail: pair.rail, mixer: pair.mixer, index: 0, field: .volume)
        let restored = outcome.hasPrefix("snapshot") ? snapshot.restore(probed: false) : pair.restore()
        if outcome == "lands" || outcome == "snapshot" {
            #expect(restored)
            #expect(f.selectedRow == 2)
            #expect(f.mixerSelectedStrip == 1)
        } else {
            #expect(!restored)
            #expect(f.selectedRow == (outcome == "foreign" ? 3 : 1))
            let body = try #require(decodedJSONObject(pair.changed(true, restoring: true).message))
            #expect(body["reason"] as? String == "selection_changed")
            let reported = try #require(body["selection_restored"] as? Bool)
            #expect(!reported)
        }
    }

    /// Measured on 13.0 (7801): after a project was opened the focused element answers -25212 until
    /// something takes the focus. The Tracks area takes it and names itself.
    @Test("mute, solo and arm give the Tracks area the focus right after a project was opened",
          arguments: ["clear", "sheet", "menu", "ignored", "error", "12.4"])
    func toggleAfterProjectOpen(_ scenario: String) {
        let f = Logic13SelectFixture(headers: names, strips: inOrder(names), selected: 2)
        f.version = scenario == "12.4" ? "12.4" : "13.0"
        let bar = f.b.element(1_608_000), item = f.b.element(1_608_001)
        let group = f.b.element(1_608_002), content = f.b.element(1_608_003), scroll = f.b.element(1_608_004)
        f.b.setAttribute(group, kAXRoleAttribute, kAXGroupRole)
        f.b.setAttribute(scroll, kAXRoleAttribute, kAXScrollAreaRole)
        f.b.setAttribute(content, kAXRoleAttribute, kAXGroupRole)
        f.b.setAttribute(content, kAXDescriptionAttribute, "Tracks contents")
        f.b.setAttribute(content, kAXParentAttribute, scroll)
        f.b.setAttribute(scroll, kAXParentAttribute, group)
        f.b.setChildren(group, [scroll])
        f.b.setChildren(scroll, [content])
        f.b.setChildren(content, [])
        f.b.setAttribute(f.app, kAXFocusedWindowAttribute, f.window)
        f.b.setAttribute(f.app, kAXMenuBarAttribute, bar)
        f.b.setChildren(bar, [item])
        f.b.setAttribute(item, kAXSelectedAttribute, scenario == "menu")
        if scenario == "sheet" { f.b.setAttribute(f.editor, kAXRoleAttribute, kAXSheetRole) }
        f.b.setChildren(f.window, AXHelpers.getChildren(f.window, runtime: f.runtime.ax) + [group]
            + (scenario == "sheet" ? [f.editor] : []))
        f.tracksGroup = group
        f.tracksGroupTakesFocus = scenario != "ignored"
        f.focusErrors = Array(repeating: scenario == "error" ? .cannotComplete : .noValue, count: 60)
        let refusal = AccessibilityChannel.toggleFocusRefusal(runtime: f.runtime)
        if scenario == "clear" {
            #expect(refusal == nil)
        } else {
            #expect(refusal?.extras["focus_guard"] as? String == "focus_unreadable")
        }
        #expect(f.events == (["clear", "ignored"].contains(scenario) ? ["focus_tracks_area"] : []))
    }

    @Test(arguments: ["Keys", "Shared"])
    func sharedChannelTriesTheHeaderAndRestoresOnRefusal(_ second: String) async {
        let tracks = ["Lead", "Keys", second, "Bass"]
        let f = Logic13SelectFixture(headers: tracks, strips: [.init("Lead", 0), .init("Keys", 1), .init("Bass", 3)],
                                     selected: 0)
        f.version = "13.0.1"
        f.b.setAttribute(f.b.element(1_600_401), kAXValueAttribute, second)
        let first = await f.publicSelect(3)
        #expect(channelResultIsVerified(first))
        let body = decodedJSONObject((await f.publicSelect(2)).message)
        #expect(body?["mixer_refusal"] as? String == "shared_channel_header_ignored")
        #expect((body?["strip_probes"] as? [[String: Int]])?.first?["selected"] == 1)
        #expect(f.selectedRow == 3)
        #expect(f.events == ["mixer_write:2", "mixer_write:1", "action:AXPress", "rail_write", "mixer_write:2"])
        f.railWriteMoves = true
        let retry = await f.publicSelect(2)
        #expect(channelResultIsVerified(retry))
        #expect(f.selectedRow == 2)
    }

    @Test(arguments: [1, 2])
    func reversedTwinsAreProvedByTheHeader(_ mode: Int) async {
        let f = Logic13SelectFixture(headers: ["Lead", "Keys", "Keys", "Bass"],
            strips: [.init("Lead", 0), .init("Keys", 2), .init("Keys", 1), .init("Bass", 3)],
            selected: 0, mode: mode)
        f.version = "13.0.1"
        f.redraw = true
        let router = ChannelRouter(), mcu = MockChannel(id: .mcu)
        await router.register(mcu)
        await router.register(AccessibilityChannel(runtime: f.toggleRuntime(guarded: true)))
        for _ in 0..<2 { // A new command must prove even an apparently aligned namesake.
            let answer = await router.route(operation: "track.select", params: ["index": "1"], debugRestriction: .unrestricted)
            #expect(channelResultIsVerified(answer))
        }
        #expect(await mcu.executedOps.isEmpty)
        #expect(f.events == ["mixer_write:1", "mixer_write:2",
                             "mixer_write:0", "mixer_write:1", "mixer_write:2"])
        #expect(f.selectedRow == 1)
        #expect(f.mixerSelectedStrip == 2)
    }

    @Test func undoLeavesTheOtherTwinHighlighted() async throws {
        let f = Logic13SelectFixture(headers: ["A", "B", "B"], strips: [.init("A", 0), .init("B", 2), .init("B", 1)], selected: 1)
        f.version = "13.0.1"
        let mixer = try #require(f.mixer)
        f.b.setAttribute(mixer, kAXSelectedChildrenAttribute, [f.strips[1]])
        let result = await f.publicSelect(1)
        #expect(channelResultIsVerified(result))
        #expect(f.selectedRow == 1)
        #expect(f.mixerSelectedStrip == 2)
        #expect(f.events == ["mixer_write:0", "mixer_write:1", "mixer_write:2"])
    }

    @Test func publicSelectChecksFoldedFilters() async {
        let f = Logic13SelectFixture(headers: names, strips: inOrder(names), selected: 0)
        f.version = "13.0.1"
        f.foldMixerToolbar(showMode: true)
        f.b.setAttribute(f.b.element(1_602_011), "AXMenuItemMarkChar", "")
        let result = await f.publicSelect(1)
        #expect(!channelResultIsVerified(result))
        #expect(f.events.isEmpty)
        #expect(f.selectedRow == 0)
        #expect(f.cancelAttempted)
    }

    @Test func absentArmControlOnOrdinaryTrackStaysUnknown() throws {
        let f = Logic13SelectFixture(headers: names, strips: inOrder(names), selected: 0)
        f.version = "13.0.1"
        let inventory = TrackRailSession.$selection.withValue(TrackRailSession()) {
            AXLogicProElements.liveArmInventory(runtime: f.runtime)
        }
        let rows = try #require(inventory)
        #expect(rows.count == names.count)
        #expect(rows.allSatisfy({ $0.isArmed == nil }))
    }

    @Test func toggleReportsBorrowedMixerCloseFailure() async throws {
        let f = Logic13SelectFixture(headers: names, strips: inOrder(names), selected: 0)
        f.version = "13.0.1"
        for field in [ControlSelection.Field.mute, .solo, .arm] {
            let result = await ControlSelection.protect(field, params: ["index": "1"], runtime: f.runtime) {
                await ControlSelection.selectionLoan?.retain { false }
                return .success(HonestContract.encodeStateA(extras: ["write_attempted": true]))
            }
            let body = try #require(decodedJSONObject(result.message))
            #expect(body["state"] as? String == "B")
            #expect(body["mixer_restoration"] as? String == "not_restored")
            #expect(!(try #require(body["success"] as? Bool)))
            #expect(!channelResultIsVerified(result))
        }
    }

    @Test func sharedRenameRefusesBeforeChangingTheSingleton() async {
        let f = Logic13SelectFixture(headers: ["Lead", "Keys", "Keys"], strips: [.init("Lead", 0), .init("Keys", 1)], selected: 0)
        f.version = "13.0.1"
        let router = ChannelRouter()
        await router.register(AccessibilityChannel(runtime: f.toggleRuntime(guarded: true)))
        let result = await TrackDispatcher.handle(command: "rename", params: ["index": .int(1), "name": .string("Piano")],
                                                  router: router, cache: StateCache())
        guard case .text(let raw, _, _) = result.content.first else { Issue.record("Missing rename refusal"); return }
        #expect(decodedJSONObject(raw)?["reason"] as? String == "shared_channel")
        #expect(f.events.isEmpty)
        #expect(f.selectedRow == 0)
        #expect(f.mixerSelectedStrip == 0)
    }

    @Test(arguments: [2, 5])
    func missedTwinsReturnEveryObservationAndRestoreTheOriginal(_ count: Int) async throws {
        let f = Logic13SelectFixture(headers: ["Lead", "Keys", "Keys", "Bass"],
            strips: [.init("Lead", 0)] + Array(repeating: Logic13SelectFixture.Strip("Keys", 2), count: count) + [.init("Bass", 3)],
            selected: 3, mode: 2)
        f.version = "13.0.1"
        let result = await f.publicSelect(1)
        let body = decodedJSONObject(result.message)
        #expect(try #require(body?["selection_restored"] as? Bool))
        let probes = (1...count).map { ["strip": $0, "selected": 2] }
        #expect(body?["strip_probes"] as? [[String: Int]] == probes)
        #expect(f.events.count == count + 1)
        #expect(f.selectedRow == 3)
    }

    @Test(arguments: [false, true])
    func delayedMixerAndFocusedTarget(_ grouped: Bool) async {
        let f = Logic13SelectFixture(headers: names, strips: inOrder(names), selected: 0)
        f.version = "13.0.1"
        if grouped {
            f.selectTogether([0, 2])
            f.focusedTrack = 2
        } else { f.lagStrip = true }
        let answer = await f.publicSelect(2)
        #expect(channelResultIsVerified(answer))
        #expect(f.events == (grouped ? ["mixer_write:2", "mixer_write:0", "mixer_write:2"] : ["mixer_write:2"]))
    }

    @Test func changedModifiersStopBothProbingAndRestoration() async {
        let f = Logic13SelectFixture(headers: ["A", "B", "B"], strips: [.init("A", 0), .init("B", 2), .init("B", 1)], selected: 0)
        f.version = "13.0.1"
        f.shiftAfter = 1
        let answer = await f.publicSelect(1)
        #expect(decodedJSONObject(answer.message)?["reason"] as? String == "selection_changed")
        #expect(f.events == ["mixer_write:1"])
        #expect(f.selectedRow == 2)
    }

    @Test(arguments: ["peer200", "peer3000", "peerForever", "missingBefore", "target200", "strip200", "stripForever"])
    func redrawDoesNotImplyASelectionChange(_ scenario: String) async throws {
        let f = Logic13SelectFixture(headers: names, strips: inOrder(names), selected: 0)
        f.version = "13.0.1"
        let box = f.b.element(1_608_600)
        f.b.setRole(box, kAXCheckBoxRole as String)
        f.b.setAttribute(box, kAXDescriptionAttribute, AXLocalePolicy.trackMuteButton.canonical)
        f.b.setAttribute(box, kAXValueAttribute, 0)
        f.b.setChildren(box, [])
        f.b.setChildren(f.rows[2], [f.b.element(1_600_202), box])
        let strip = scenario.hasPrefix("strip")
        let target = scenario == "target200"
        let missing = scenario == "missingBefore"
        let until = MutableBox<Double?>(nil)
        if missing { f.b.setChildren(f.rows[1], []) }
        if target { f.b.setChildren(f.rows[2], [box]) }
        f.onAttributeRead = { [weak f] _, _ in
            guard let f, !missing else { return }
            let now = ProcessInfo.processInfo.systemUptime
            if until.value == nil {
                if strip {
                    guard let mixer = f.mixer, f.events.contains("mixer_write:2") else { return }
                    f.b.setChildren(mixer, f.strips.filter { !CFEqual($0, f.strips[2]) })
                } else if !target {
                    guard f.events.contains(where: { $0.hasPrefix("toggle_") }) else { return }
                    f.b.setChildren(f.rows[1], [])
                }
                until.value = now + (scenario == "peer3000" ? 3 : 0.2)
            }
            guard !scenario.hasSuffix("Forever"), let end = until.value, now >= end else { return }
            f.onAttributeRead = nil
            if strip, let mixer = f.mixer { f.b.setChildren(mixer, f.strips) }
            else if target { f.b.setChildren(f.rows[2], [f.b.element(1_600_202), box]) }
            else { f.b.setChildren(f.rows[1], [f.b.element(1_600_201)]) }
        }
        if strip || target {
            let router = ChannelRouter()
            await router.register(AccessibilityChannel(runtime: f.toggleRuntime(guarded: true)))
            let result = await router.route(operation: "track.select", params: ["index": "2"], debugRestriction: .unrestricted)
            if scenario == "stripForever" {
                #expect(decodedJSONObject(result.message)?["reason"] as? String == "readback_unavailable")
                let blocked = await router.route(operation: "edit.paste", debugRestriction: .only(.mcu))
                #expect(decodedJSONObject(blocked.message)?["reason"] as? String == "readback_unavailable")
            } else { #expect(channelResultIsVerified(result)) }
            #expect(f.events == ["mixer_write:2"])
            return
        }
        let router = ChannelRouter()
        await router.register(AccessibilityChannel(runtime: f.toggleRuntime(guarded: true) { params in
            f.b.setAttribute(f.b.element(1_608_600), kAXValueAttribute, params["enabled"] == "true" ? 1 : 0)
            return .success(HonestContract.encodeStateA())
        }))
        let result = await router.route(operation: "track.set_mute", params: ["index": "2", "enabled": "true"],
                                        debugRestriction: .unrestricted)
        let body = try #require(decodedJSONObject(result.message))
        if missing || scenario == "peer200" {
            #expect(channelResultIsVerified(result))
            if missing { #expect(body["name_not_read"] as? [Int] == [1]) }
        } else {
            #expect(body["state"] as? String == "B")
            #expect(body["reason"] as? String == "peers_not_read")
            do {
                let held = body["success"] as? Bool == false
                #expect(held)
            }
            #expect(body["unreadable_peers"] as? [Int] == [1])
        }
        #expect(f.events.filter { $0.hasPrefix("toggle_") }.count == 1)
        #expect((AXHelpers.getValue(box, runtime: f.runtime.ax) as? NSNumber)?.intValue == 1)
    }

    // LB-200. After an Undo a track can be selected while no strip is. That is a start like any other.
    @Test(arguments: ["track.select", "track.set_mute"], [true, false])
    func anEmptyMixerSelectionIsAStart(operation: String, twins: Bool) async throws {
        let tracks = twins ? ["Bass", "Keys", "Bass"] : names
        let f = Logic13SelectFixture(headers: tracks, strips: inOrder(tracks), selected: 0)
        f.version = "13.0.1"
        let mixer = try #require(f.mixer)
        f.b.setAttribute(mixer, kAXSelectedChildrenAttribute as String, [AXUIElement]())
        let box = f.b.element(1_608_600)
        f.b.setRole(box, kAXCheckBoxRole as String)
        f.b.setAttribute(box, kAXDescriptionAttribute, AXLocalePolicy.trackMuteButton.canonical)
        f.b.setAttribute(box, kAXValueAttribute, 0)
        f.b.setChildren(box, [])
        f.b.setChildren(f.rows[1], [f.b.element(1_600_201), box])
        let router = ChannelRouter()
        await router.register(AccessibilityChannel(runtime: f.toggleRuntime(guarded: true) { params in
            f.b.setAttribute(f.b.element(1_608_600), kAXValueAttribute, params["enabled"] == "true" ? 1 : 0)
            return .success(HonestContract.encodeStateA())
        }))
        let result = await router.route(operation: operation, params: ["index": "1", "enabled": "true"],
                                        debugRestriction: .unrestricted)
        #expect(channelResultIsVerified(result))
        if operation == "track.select" {
            #expect(f.selectedRow == 1)
        } else {
            // One of the twins was selected: which strip was its own cannot be told, so the target stays selected.
            let restored = decodedJSONObject(result.message)?["selection_restored"] as? Bool
            do {
                let held = restored == !twins
                #expect(held)
            }
            #expect(f.selectedRow == (twins ? 1 : 0))
        }
    }

    // An empty selection is an answer. No answer is not: nothing is written then.
    @Test(arguments: ["track.select", "track.set_mute"])
    func aMixerSelectionThatDoesNotReadIsNotEmpty(operation: String) async throws {
        let f = Logic13SelectFixture(headers: names, strips: inOrder(names), selected: 0)
        f.version = "13.0.1"
        let mixer = try #require(f.mixer)
        f.b.removeAttribute(mixer, kAXSelectedChildrenAttribute as String)
        let router = ChannelRouter()
        await router.register(AccessibilityChannel(runtime: f.toggleRuntime(guarded: true) { _ in
            .success(HonestContract.encodeStateA())
        }))
        let result = await router.route(operation: operation, params: ["index": "1", "enabled": "true"],
                                        debugRestriction: .unrestricted)
        #expect(!channelResultIsVerified(result))
        #expect(f.events.isEmpty)
    }

    @Test func toggleDoesNotRecreateAMixerGroupLeftByUndo() async throws {
        let f = Logic13SelectFixture(headers: names, strips: inOrder(names), selected: 2)
        f.version = "13.0.1"
        f.restoresMultiple = true
        let mixer = try #require(f.mixer)
        f.b.setAttribute(mixer, kAXSelectedChildrenAttribute, [f.strips[0], f.strips[2]])
        let box = f.b.element(1_608_600)
        f.b.setRole(box, kAXCheckBoxRole as String)
        f.b.setAttribute(box, kAXDescriptionAttribute, AXLocalePolicy.trackMuteButton.canonical)
        f.b.setAttribute(box, kAXValueAttribute, 0)
        f.b.setChildren(box, [])
        f.b.setChildren(f.rows[2], [f.b.element(1_600_202), box])
        let router = ChannelRouter()
        await router.register(AccessibilityChannel(runtime: f.toggleRuntime(guarded: true) { _ in
            f.b.setAttribute(f.b.element(1_608_600), kAXValueAttribute, 1)
            return .success(HonestContract.encodeStateA())
        }))
        let result = await router.route(operation: "track.set_mute", params: ["index": "2", "enabled": "true"],
                                        debugRestriction: .unrestricted)
        #expect(channelResultIsVerified(result))
        #expect(f.events == ["mixer_write:2", "toggle_visible"])
        #expect(f.mixerSelectedStrip == 2)
        #expect(ControlSelection.Snapshot.Rail(runtime: f.runtime)?.selected == [false, false, true, false])
    }

    // LB-198/199. A redraw lists a control twice, a member of a muted stack blinks without any solo.
    @Test(arguments: [[0, 0], [0, -1], [-1], [0, 1]])
    func aPeerThatIsDrawnAgainOrBlinks(_ peer: [Int]) async throws {
        let f = Logic13SelectFixture(headers: names, strips: inOrder(names), selected: 0)
        f.version = "13.0.1"
        func mute(_ id: Int, _ value: Int) -> AXUIElement {
            let box = f.b.element(id)
            f.b.setRole(box, kAXCheckBoxRole as String)
            f.b.setAttribute(box, kAXDescriptionAttribute, AXLocalePolicy.trackMuteButton.canonical)
            f.b.setAttribute(box, kAXValueAttribute, value)
            f.b.setChildren(box, [])
            return box
        }
        f.b.setChildren(f.rows[2], [f.b.element(1_600_202), mute(1_608_600, 0)])
        f.b.setChildren(f.rows[1], [f.b.element(1_600_201)] + peer.enumerated().map { mute(1_608_610 + $0.offset, $0.element) })
        let agrees = peer != [0, 1]
        let router = ChannelRouter()
        await router.register(AccessibilityChannel(runtime: f.toggleRuntime(guarded: true) { params in
            f.b.setAttribute(f.b.element(1_608_600), kAXValueAttribute, params["enabled"] == "true" ? 1 : 0)
            return .success(HonestContract.encodeStateA())
        }))
        let result = await router.route(operation: "track.set_mute", params: ["index": "2", "enabled": "true"],
                                        debugRestriction: .unrestricted)
        do {
            let held = channelResultIsVerified(result) == agrees
            #expect(held)
        }
        #expect(f.events.filter { $0.hasPrefix("toggle_") }.count == (agrees ? 1 : 0))
    }

    @Test(arguments: ["same", "other", "missing", "unreadable", "restored", "failed", "sweep", "neutral", "generic"])
    func armInputOwnership(_ scenario: String) async throws {
        let tracks = ["A", "B", "C"]
        let f = Logic13SelectFixture(headers: tracks, strips: inOrder(tracks), selected: 0)
        f.version = "13.0.1"
        let sweep = scenario == "sweep"
        let displaced = scenario == "restored" || scenario == "failed"
        for i in tracks.indices {
            let box = f.b.element(1_608_500 + i)
            f.b.setRole(box, kAXCheckBoxRole as String)
            f.b.setAttribute(box, kAXDescriptionAttribute, AXLocalePolicy.trackRecordEnableCheckbox.canonical)
            f.b.setAttribute(box, kAXValueAttribute, i == 0 || (sweep && i == 1) ? 1 : 0)
            f.b.setChildren(box, [])
            f.b.setChildren(f.rows[i], f.b.makeAXRuntime().children(f.rows[i]) + [box])
            if i == 2 && scenario == "missing" { continue }
            let slot = f.b.element(1_608_510 + i)
            f.b.setRole(slot, kAXButtonRole as String)
            f.b.setAttribute(slot, kAXHelpAttribute, "Input slot. Choose the source.")
            if i != 2 || (scenario != "unreadable" && !displaced) {
                let caption = scenario == "neutral" ? "Kein Eingang" : scenario == "generic" ? "Eingang" :
                    (i == 1 || (i == 2 && scenario == "other") ? "Input 2" : "Input 1")
                f.b.setAttribute(slot, kAXDescriptionAttribute, caption)
            }
            f.b.setChildren(slot, [])
            f.b.setChildren(f.strips[i], f.b.makeAXRuntime().children(f.strips[i]) + [slot])
        }
        let input = AXLogicProElements.inputSlotReading(in: f.strips[2], runtime: f.runtime.ax)
        if scenario == "missing" { #expect(input == .noSlot) }
        if scenario == "unreadable" || displaced { #expect(input == .unreadable) }
        if scenario == "other" { #expect(input == .source("Input 2")) }
        if scenario == "neutral" { #expect(input == .source("Kein Eingang")) }
        if scenario == "generic" { #expect(input == .source("Eingang")) }
        let router = ChannelRouter()
        let runtime = f.toggleRuntime(guarded: true) { params in
            guard let i = params["index"].flatMap(Int.init), i == f.selectedRow else { return .error("wrong selection") }
            let enable = params["enabled"] == "true"
            if displaced && i == 2 && enable { f.b.setAttribute(f.b.element(1_608_500), kAXValueAttribute, 0) }
            if scenario != "failed" || i != 0 {
                f.b.setAttribute(f.b.element(1_608_500 + i), kAXValueAttribute, enable ? 1 : 0)
            }
            return .success(HonestContract.encodeStateA())
        }
        await router.register(AccessibilityChannel(runtime: runtime))
        let live: @Sendable () -> [AXLogicProElements.LiveArmRow] = {
            tracks.indices.map { i in
                let value = AXHelpers.getValue(f.b.element(1_608_500 + i), runtime: f.runtime.ax)
                return .init(name: tracks[i], isArmed: (value as? NSNumber)?.boolValue)
            }
        }
        if sweep {
            let answer = await TrackDispatcher.handle(command: "arm_only", params: ["index": .int(2)],
                router: router, cache: StateCache(), liveTrackArms: { live() })
            let failed = answer.isError ?? false
            #expect(!failed)
            #expect(live().map(\.isArmed) == [false, false, true])
            return
        }
        let result = await router.route(operation: "track.set_arm", params: ["index": "2", "enabled": "true"],
                                        debugRestriction: .unrestricted)
        let body = try #require(decodedJSONObject(result.message))
        if scenario == "same" {
            #expect(body["state"] as? String == "C")
            #expect(body["reason"] as? String == "input_already_armed")
            #expect(body["peers"] as? [Int] == [0])
            #expect(body["peer_names"] as? [String] == ["A"])
            #expect(f.events.isEmpty)
        } else if displaced {
            #expect(body["state"] as? String == "B")
            #expect(!(try #require(body["success"] as? Bool)))
            #expect(body["reason"] as? String == "input_already_armed")
            #expect(body["changed_peers"] as? [Int] == [0])
            let restored = try #require(body["state_restored"] as? Bool)
            if scenario == "restored" { #expect(restored) } else { #expect(!restored) }
            #expect(live().map(\.isArmed) == [scenario == "restored", false, false])
            #expect(f.events.filter { $0 == "toggle_visible" }.count == 3)
        } else {
            #expect(channelResultIsVerified(result))
            #expect(live().map(\.isArmed) == [true, false, true])
        }
    }

    @Test func sweepRejectsSharedTargetBeforeDisarming() async throws {
        let f = Logic13SelectFixture(headers: ["A", "B", "B"], strips: [.init("A", 0), .init("B", 1)], selected: 0)
        f.version = "13.0.1"
        let router = ChannelRouter()
        await router.register(AccessibilityChannel(runtime: f.toggleRuntime(guarded: true)))
        let result = await TrackDispatcher.handle(command: "arm_only", params: ["index": .int(1)], router: router,
            cache: StateCache(), liveTrackArms: { [.init(name: "A", isArmed: true), .init(name: "B", isArmed: false),
                                                  .init(name: "B", isArmed: false)] })
        #expect(try #require(result.isError))
        #expect(f.events.isEmpty)
    }

    @Test(arguments: ["track.set_mute", "track.set_solo", "track.set_arm"], [true, false])
    func auditAndRestoreHiddenGroup(operation: String, coupled: Bool) async throws {
        let f = Logic13SelectFixture(headers: names, strips: inOrder(names), selected: 0)
        f.version = "13.0.1"
        f.restoresMultiple = true
        f.selectTogether([0, 1])
        f.foldMixerToolbar(showMode: true)
        f.hideMixerWithRegionInFocus()
        let labels = [AXLocalePolicy.trackMuteButton, AXLocalePolicy.trackSoloButton, AXLocalePolicy.trackRecordEnableCheckbox]
        for (i, row) in f.rows.enumerated() {
            let boxes = labels.enumerated().map { j, label in
                let box = f.b.element(1_608_100 + 10 * i + j)
                f.b.setAttribute(box, kAXRoleAttribute, kAXCheckBoxRole)
                f.b.setAttribute(box, kAXDescriptionAttribute, label.canonical)
                f.b.setAttribute(box, kAXValueAttribute, 0)
                f.b.setChildren(box, [])
                return box
            }
            f.b.setChildren(row, f.b.makeAXRuntime().children(row) + boxes)
        }
        // A folder without controls, a blinking peer and a witnessed solo owner.
        f.b.setChildren(f.rows[0], [f.b.element(1_600_200)])
        f.b.setAttribute(f.b.element(1_608_110), kAXValueAttribute, -1)
        f.b.setAttribute(f.b.element(1_608_111), kAXValueAttribute, 1)
        f.b.setAttribute(f.b.element(1_608_122), kAXDescriptionAttribute, "녹음 중 녹음 활성화")
        let slot = operation == "track.set_arm" ? 2 : operation == "track.set_solo" ? 1 : 0
        let router = ChannelRouter()
        if coupled { await router.register(MockChannel(id: .mcu)) }
        let runtime = f.toggleRuntime(guarded: true) { params in
            f.b.setAttribute(f.b.element(1_608_110), kAXValueAttribute, 0)
            for i in coupled ? [2, 3] : [2] {
                f.b.setAttribute(f.b.element(1_608_100 + 10 * i + slot), kAXValueAttribute, params["enabled"] == "true" ? 1 : 0)
            }
            return .success(HonestContract.encodeStateA())
        }
        await router.register(AccessibilityChannel(runtime: runtime))
        let answer = await router.route(operation: operation, params: ["index": "2", "enabled": "true"], debugRestriction: .unrestricted)
        #expect(channelResultIsVerified(answer) == !coupled)
        if coupled {
            let body = decodedJSONObject(answer.message)
            #expect(body?["reason"] as? String == "shared_channel")
            #expect(try #require(body?["state_restored"] as? Bool))
        }
        #expect(ControlSelection.Snapshot.Rail(runtime: f.runtime)?.selected == [true, true, false, false])
        #expect(!f.mixerIsShown)
        if !coupled {
            let events = f.events
            f.frontmost = false
            let noop = await router.route(operation: operation, params: ["index": "2", "enabled": "true"], debugRestriction: .unrestricted)
            #expect(!(try #require(decodedJSONObject(noop.message)?["write_attempted"] as? Bool)))
            #expect(f.events == events && !f.frontmost)
        }
    }

    @Test func failedRestoreBlocksPasteUntilCallerIdentityIsProved() async {
        let labels = ["A", "B", "B", "C"]
        let f = Logic13SelectFixture(headers: labels, strips: [.init("A", 0), .init("B", 2), .init("B", 2), .init("C", 3)], selected: 0)
        f.version = "13.0.1"
        f.mixerWritesAccepted = 2
        let router = ChannelRouter()
        await router.register(AccessibilityChannel(runtime: f.toggleRuntime(guarded: true)))
        let failed = await router.route(operation: "track.select", params: ["index": "1"], debugRestriction: .unrestricted)
        #expect(decodedJSONObject(failed.message)?["selected"] as? Int == 2)
        f.mixerWritesAccepted = nil
        f.pid += 1
        let restarted = await router.route(operation: "edit.paste", debugRestriction: .only(.mcu))
        #expect(decodedJSONObject(restarted.message)?["reason"] as? String != "selection_changed")
        let reads = MutableBox(0)
        _ = await TrackDispatcher.handle(command: "select", params: ["name": .string("C")], router: router, cache: StateCache(),
            liveTrackNames: { reads.value += 1; return [3: reads.value == 1 ? "C" : "Moved"] })
        for op in ChannelRouter.bypassReadinessOps.union(["edit.paste"]) {
            let blocked = await router.route(operation: op, debugRestriction: .only(.mcu))
            #expect(decodedJSONObject(blocked.message)?["reason"] as? String == "selection_changed")
        }
        _ = await TrackDispatcher.handle(command: "select", params: ["index": .int(3)], router: router, cache: StateCache())
        let allowed = await router.route(operation: "edit.paste", debugRestriction: .only(.mcu))
        #expect(decodedJSONObject(allowed.message)?["reason"] as? String != "selection_changed")
    }

    @Test func knownSharedRenameStopsBeforeTheEditor() async {
        let f = Logic13SelectFixture(headers: ["Lead", "Keys", "Keys"], strips: [.init("Lead", 0), .init("Keys", 1)], selected: 1)
        f.version = "13.0.1"
        await TrackRailSession.$selection.withValue(TrackRailSession()) {
            let selection = await f.publicSelect(1)
            #expect(channelResultIsVerified(selection))
            let result = AccessibilityChannel.defaultRenameTrack(params: ["index": "1", "name": "Piano"],
                                                                runtime: f.runtime, processRuntime: f.processRuntime)
            let body = decodedJSONObject(result.message)
            #expect(body?["reason"] as? String == "shared_channel")
            #expect(body?["peers"] as? [Int] == [2])
            #expect(f.events.isEmpty)
        }
    }

    @Test(arguments: [false, true])
    func renameRequiresEveryPeerNameToStayPut(_ coupled: Bool) async {
        let f = Logic13SelectFixture(headers: names, strips: inOrder(names), selected: 0)
        f.version = "13.0.1"
        f.renamePeers = coupled ? [3] : []
        f.foldMixerToolbar(showMode: true)
        f.hideMixerWithRegionInFocus()
        let router = ChannelRouter()
        await router.register(AccessibilityChannel(runtime: .axBacked(
            isTrusted: { true }, isLogicProRunning: { true }, hasVisibleWindow: { true },
            logicRuntime: f.runtime, trackRenameMouseRuntime: .init(postMouseEvent: { _, _, _ in false },
                postKeyEvent: { _ in false }, postUnicodeScalar: { _ in false }, sleepMicros: { _ in }, canPost: { false }),
            processRuntime: f.processRuntime, canPostEvents: { false })))
        let result = await TrackDispatcher.handle(command: "rename", params: ["index": .int(2), "name": .string("Piano")],
                                                  router: router, cache: StateCache())
        let failed = result.isError ?? false
        if coupled { #expect(failed) } else { #expect(!failed) }
        #expect(f.events == ["mixer_shown", "mixer_write:2", "action:AXPress", "rename:2",
                             "action:AXConfirm", "mixer_hidden"])
    }

    @Test func selectionWalksEachOwnerOnceOn32Tracks() async {
        let labels = (0..<32).map { "Track \($0)" }
        let f = Logic13SelectFixture(headers: labels, strips: inOrder(labels), selected: 0, withWalkProbe: true)
        f.version = "13.0.1"
        f.hideMixerWithRegionInFocus()
        let children = f.b.makeAXRuntime().children(f.window)
        f.b.setChildren(f.window, children + [f.walkProbe!])
        let result = await f.publicSelect(31)
        #expect(channelResultIsVerified(result))
        #expect(f.events == ["mixer_shown", "mixer_write:31", "mixer_hidden"])
        #expect(f.probeReads <= 12)
        #expect(f.axCalls < 12000)
    }

    @Test(arguments: [false, true], [false, true])
    func undoSplitRequiresOneFocusChange(surface: Bool, ignoreReturn: Bool) async throws {
        let f = Logic13SelectFixture(headers: names, strips: inOrder(names), selected: 2)
        f.focusedTrack = 3
        let answer: ChannelResult
        if surface {
            let transport = MockMCUTransport()
            let seen = MutableBox(0), sleeps = MutableBox(0)
            // #862 requires matching strip names and LCD feedback before LB-181's detour.
            let channel = await singleBankMCU(transport: transport, cache: StateCache(),
                axReadback: .init(readSelectedTrack: {
                    let packets = await transport.sentBytes
                    while seen.value < packets.count {
                        let packet = packets[seen.value]
                        seen.value += 1
                        if ignoreReturn && seen.value > 4 { continue }
                        if let row = f.rows.indices.first(where: {
                            MCUProtocol.encodeButton(.select, strip: $0, on: true) == packet
                        }) { f.pressSelect(row) }
                    }
                    return f.selectedRow
                }), sleep: { _ in sleeps.value += 1 })
            answer = await channel.execute(operation: "track.select", params: ["index": "3"])
            let expected = [3, 2, 3].flatMap { row in
                [MCUProtocol.encodeButton(.select, strip: row, on: true),
                 MCUProtocol.encodeButton(.select, strip: row, on: false)]
            }
            #expect(await transport.sentBytes == expected)
            #expect(sleeps.value < MCUChannel.stripButtonReadbackPollBudget)
        } else {
            if ignoreReturn { f.mixerWritesAccepted = 2 }
            answer = await f.publicSelect(3)
            #expect(f.events.filter { $0.hasPrefix("mixer_write:") } ==
                ["mixer_write:3", "mixer_write:2", "mixer_write:3"])
        }
        let body = try #require(decodedJSONObject(answer.message))
        do {
            let held = body["focus_was_on_target"] as? Bool == true
            #expect(held)
        }
        #expect(channelResultIsVerified(answer) == !ignoreReturn)
        #expect(f.selectedRow == (ignoreReturn ? 2 : 3))
        #expect(f.mixerSelectedStrip == f.selectedRow)
        #expect(f.focusedTrack == f.selectedRow)
    }

    @Test func focusedMemberOfAGroupUsesItsNeighbourOnce() async throws {
        let f = Logic13SelectFixture(headers: names, strips: inOrder(names), selected: 2)
        f.selectTogether([2, 3])
        f.focusedTrack = 2
        let answer = await f.publicSelect(2)
        #expect(channelResultIsVerified(answer))
        #expect(f.events.filter { $0.hasPrefix("mixer_write:") } ==
            ["mixer_write:2", "mixer_write:3", "mixer_write:2"])
        #expect(f.selectedRow == 2)
        #expect(f.mixerSelectedStrip == 2)
    }

    @Test(arguments: [false, true])
    func afterUndoUniqueRowsSelectDespiteAStaleMixerChild(hidden: Bool) async throws {
        let f = Logic13SelectFixture(headers: names, strips: inOrder(names) + [.init("Stereo Out", nil)], selected: 3)
        if hidden { f.hideMixerWithRegionInFocus() }
        let mixer = try #require(f.mixer)
        f.b.setAttribute(mixer, kAXSelectedChildrenAttribute as String, [f.strips[1]])
        // Even after the write only the track list catches up.
        f.onAttributeRead = { [weak f] element, key in
            guard let f, f.events.contains("mixer_write:2"), CFEqual(element, mixer),
                  key == kAXSelectedChildrenAttribute as String else { return }
            f.b.setAttribute(mixer, key, [f.strips[1]])
        }
        let answer = await f.publicSelect(2)
        #expect(channelResultIsVerified(answer))
        #expect(await f.verify(2) == .verified)
        #expect(f.events.filter { $0.hasPrefix("mixer_write:") } == ["mixer_write:2"])
        if hidden { #expect(!f.mixerIsShown) }
    }

    @Test func staleMixerChildCannotBindDuplicateNamesOrIncompleteLists() throws {
        let repeated = ["Keys", "Keys", "Bass", "Drums"]
        for f in [
            Logic13SelectFixture(headers: repeated, strips: inOrder(repeated), selected: 3),
            Logic13SelectFixture(headers: names, strips: inOrder(Array(names.prefix(3))), selected: 1),
            Logic13SelectFixture(headers: names, strips: inOrder(names) + [.init("Extra", nil)], selected: 3)
        ] {
            let mixer = try #require(f.mixer)
            f.b.setAttribute(mixer, kAXSelectedChildrenAttribute as String, [f.strips[0]])
            guard case .mixerRefused = f.outcome(2) else { Issue.record("expected refusal"); continue }
            #expect(f.events == ["rail_write"])
        }
    }

    @Test func alignedMixerStillUsesTheSelectedChildWithDuplicateNames() {
        let repeated = ["Keys", "Keys", "Bass", "Drums"]
        let f = Logic13SelectFixture(headers: repeated, strips: inOrder(repeated), selected: 3)
        #expect(f.outcome(2) == .selected)
        #expect(f.events == ["rail_write", "mixer_write:2"])
    }

    @Test func staleMixerChildWithAnIgnoredSetterNeverProvesSelection() throws {
        let f = Logic13SelectFixture(headers: names, strips: inOrder(names), selected: 3)
        let mixer = try #require(f.mixer)
        f.b.setAttribute(mixer, kAXSelectedChildrenAttribute as String, [f.strips[1]])
        f.mixerWritesAccepted = 0
        #expect(f.outcome(2) == .mixerUnsettled)
        #expect(f.events == ["rail_write", "mixer_write:2"])
        #expect(f.selectedRow == 3)
    }

    @Test func selectMovesSelectionThroughTheMixerRelationshipWhenRailWriteIsAckedWithoutEffect() async {
        let f = Logic13SelectFixture(headers: names, strips: inOrder(names) + [.init("Stereo Out", nil)], selected: 2)
        #expect(f.select(0))
        #expect(f.events == ["rail_write", "mixer_write:0"])
        #expect(await f.verify(0) == .verified)
        #expect(f.mixerSelectedStrip == 0)
    }

    /// TRACK-1600-TEST-ACTIVATION: activation is injected, so this never reaches a real Logic.
    @Test func defaultSelectTrackReportsStateAWithInjectedActivation() async {
        let f = Logic13SelectFixture(headers: names, strips: inOrder(names), selected: 2)
        let result = await AccessibilityChannel.defaultSelectTrack(
            params: ["index": "3"], runtime: f.runtime, processRuntime: f.processRuntime)
        guard case .success(let text) = result else { Issue.record("expected success, got \(result)"); return }
        #expect(text.contains("\"state\":\"A\"") || text.contains("\"state\" : \"A\""))
        #expect(f.events == ["rail_write", "mixer_write:3"])
        // Logic already owns the keyboard: nothing to activate.
        #expect(f.activations == 0)
    }

    /// Logic renames every selected track, so a target selected beside another one is selected alone first.
    @Test func aTargetSelectedBesideAnotherTrackIsNotSelectedAlone() {
        let f = Logic13SelectFixture(headers: names, strips: inOrder(names), selected: 3)
        #expect(!AccessibilityChannel.isNotSelectedAlone(f.rows[3], runtime: f.runtime))
        #expect(AccessibilityChannel.isNotSelectedAlone(f.rows[1], runtime: f.runtime))
        f.alsoSelect(1)
        #expect(AccessibilityChannel.isNotSelectedAlone(f.rows[3], runtime: f.runtime))
    }

    /// Beside an open Browser the Mixer is narrow and folds its view switch and type filters into a menu button.
    @Test func aNarrowMixerSelectsByItsNamesWhenEachIsUnique() async {
        let f = Logic13SelectFixture(headers: names, strips: inOrder(names) + [.init("Stereo Out", nil)], selected: 2)
        f.foldMixerToolbar()
        #expect(f.outcome(3) == .selected)
        #expect(await f.verify(3) == .verified)

        let shared = Logic13SelectFixture(headers: ["Keys", "Keys", "Bass"], strips: inOrder(["Keys", "Keys", "Bass"]), selected: 2)
        shared.foldMixerToolbar()
        #expect(shared.outcome(0) == .mixerRefused("mixer_view_folded_and_names_not_unique"))
        #expect(shared.events == ["rail_write"])
    }

    /// The View menu's way refuses while a region has the focus, which is where a click on one leaves it.
    @Test func aHiddenMixerIsShownForTheSelectionWhileARegionHasTheFocus() async throws {
        let f = Logic13SelectFixture(headers: names, strips: inOrder(names) + [.init("Stereo Out", nil)], selected: 3)
        f.hideMixerWithRegionInFocus()
        let body = try #require(decodedJSONObject(await f.publicSelect(2).message))
        #expect(body["state"] as? String == "A", "\(body)")
        #expect(try #require(body["mixer_shown_and_hidden_again"] as? Bool))
        #expect(!f.mixerIsShown)
        #expect(f.events.filter { $0.hasPrefix("mixer_") } == ["mixer_shown", "mixer_write:2", "mixer_hidden"])
    }

    @Test func cancelledAutomationReturnsBorrowedMixer() async throws {
        let f = Logic13SelectFixture(headers: names, strips: inOrder(names), selected: 2)
        f.hideMixerWithRegionInFocus()
        let text = await automationCancellationReceipt(at: "borrowed") { fire in
            await AccessibilityChannel.trackMixerWrite(operation: "track.set_automation", runtime: f.runtime) {
                #expect(f.mixerIsShown)
                fire("borrowed")
                guard let stop = OperationTraceContext.automationInterruption else { return .error("missed cancel") }
                return AutomationRefusal.result(stop, fields: ["mode_before": "read", "observed_mode": "read"])
            }
        }
        let body = try #require(decodedJSONObject(text))
        #expect(body["error"] as? String == "cancelled")
        do {
            let held = body["mixer_shown_and_hidden_again"] as? Bool == true
            #expect(held)
        }
        #expect(!f.mixerIsShown)
    }

    // The stack and automation fixtures lack the inner controls. Even an
    // inner refusal must return the Mixer to its owner.
    @Test(arguments: ["track.set_arm", "track.set_mute", "track.set_solo", "track.stack", "track.set_automation"])
    func hiddenMixerIsBorrowedAndReturnedForTrackWrites(operation: String) async throws {
        let f = Logic13SelectFixture(headers: names, strips: inOrder(names) + [.init("Stereo Out", nil)], selected: 2)
        f.hideMixerWithRegionInFocus()
        let toggle = ["track.set_arm", "track.set_mute", "track.set_solo"].contains(operation)
        let runtime = toggle ? f.toggleRuntime() : AccessibilityChannel.Runtime.axBacked(
            isTrusted: { true }, isLogicProRunning: { true }, hasVisibleWindow: { true },
            logicRuntime: f.runtime, processRuntime: f.processRuntime, canPostEvents: { false })
        let params: [String: String] = switch operation {
        case "track.stack": ["action": "create", "kind": "folder", "indices": "0,1"]
        case "track.set_arm", "track.set_mute", "track.set_solo": ["index": "3", "enabled": "true"]
        default: ["index": "2", "mode": "touch"]
        }
        let channel = AccessibilityChannel(runtime: runtime)
        let result = await channel.execute(operation: operation, params: params)
        if toggle {
            #expect(channelResultIsVerified(result))
            #expect(f.events == ["toggle_hidden", "mixer_shown", "toggle_visible", "mixer_hidden"])
        }
        let body = try #require(decodedJSONObject(result.message))
        do {
            let held = body["mixer_shown_and_hidden_again"] as? Bool == true
            #expect(held)
        }
        #expect(f.events.filter { $0 == "mixer_shown" || $0 == "mixer_hidden" } == ["mixer_shown", "mixer_hidden"])
        #expect(!f.mixerIsShown)
    }

    @Test(arguments: ["track.set_arm", "track.set_mute", "track.set_solo"])
    func plainToggleNeverOpensMixer(operation: String) async {
        let f = Logic13SelectFixture(headers: names, strips: inOrder(names), selected: 2)
        f.hideMixerWithRegionInFocus()
        let result = await AccessibilityChannel.performTrackWrite(operation: operation,
            params: ["index": "3", "enabled": "true"], runtime: f.toggleRuntime(plainSucceeds: true))
        #expect(channelResultIsVerified(result))
        #expect(f.events == ["toggle_hidden"])
    }

    @Test func failedMixerLoanPreservesFirstToggleRefusal() async {
        let f = Logic13SelectFixture(headers: names, strips: inOrder(names), selected: 2)
        f.hideMixerWithRegionInFocus()
        f.mixerCanOpen = false
        let result = await AccessibilityChannel.performTrackWrite(operation: "track.set_arm",
            params: ["index": "3", "enabled": "true"], runtime: f.toggleRuntime())
        #expect(!result.isSuccess)
        #expect(result.message == Logic13SelectFixture.firstRefusal)
        #expect(f.events == ["toggle_hidden", "show_blocked"])
    }

    @Test func freshlyShownMixerWaitsForItsSelectedChildBeforeTheOnlyWrite() async throws {
        let f = Logic13SelectFixture(headers: names, strips: inOrder(names), selected: 2)
        f.hideMixerWithRegionInFocus()
        let mixer = try #require(f.mixer)
        f.b.setAttribute(mixer, kAXSelectedChildrenAttribute as String, [f.strips[0]])
        var reads = 0
        f.onAttributeRead = { [weak f] element, key in
            guard let f, CFEqual(element, mixer), key == kAXSelectedChildrenAttribute as String else { return }
            reads += 1
            if reads == 3 { f.b.setAttribute(mixer, key, [f.strips[2]]) }
        }
        let result = await f.publicSelect(1)
        #expect(channelResultIsVerified(result))
        #expect(f.events.filter { $0.hasPrefix("mixer_write:") } == ["mixer_write:1"])
        #expect(!f.mixerIsShown)
    }

    @Test func defaultSelectTrackActivatesALogicThatIsNotFrontmost() async {
        let f = Logic13SelectFixture(headers: names, strips: inOrder(names), selected: 2)
        f.frontmost = false
        let result = await AccessibilityChannel.defaultSelectTrack(
            params: ["index": "3"], runtime: f.runtime, processRuntime: f.processRuntime)
        guard case .success(let text) = result else { Issue.record("expected success, got \(result)"); return }
        #expect(text.contains("\"state\":\"A\"") || text.contains("\"state\" : \"A\""))
        #expect(f.activations == 1)
    }

    /// TRACK-1600-IDENTITY: headers A, B, C over strips described "Old A", "A", "C". The strip
    /// that carries the name "A" is B's; the request for A must write A's own strip, and its
    /// neighbour B must get B's.
    @Test func anIndependentlyRenamedChannelDoesNotSendTheWriteToTheStripCarryingTheName() async {
        let f = Logic13SelectFixture(headers: ["A", "B", "C"],
                                     strips: [.init("Old A", 0), .init("A", 1), .init("C", 2)], selected: 2)
        #expect(f.select(0))
        #expect(f.events == ["rail_write", "mixer_write:0"])
        #expect(await f.verify(0) == .verified)
        #expect(f.select(1))
        #expect(f.events == ["rail_write", "mixer_write:0", "rail_write", "mixer_write:1"])
        #expect(await f.verify(1) == .verified)
    }

    /// A name carried twice on one side only is not an identity question any more: the strip is
    /// bound through the Mixer's relationship, not through a name.
    @Test func aNameCarriedTwiceOnOneSideDoesNotBlockOrMisdirectTheWrite() async {
        let headerSide = Logic13SelectFixture(headers: ["Audio", "Audio", "Keys"],
                                              strips: [.init("Audio", 0), .init("Bass", 1), .init("Keys", 2)], selected: 2)
        #expect(headerSide.select(1))
        #expect(headerSide.events == ["rail_write", "mixer_write:1"])
        #expect(await headerSide.verify(1) == .verified)

        let stripSide = Logic13SelectFixture(headers: ["Audio 1", "Audio 2", "Keys"],
                                             strips: [.init("Audio", 0), .init("Audio", 1), .init("Keys", 2)], selected: 2)
        #expect(stripSide.select(0))
        #expect(stripSide.events == ["rail_write", "mixer_write:0"])
        #expect(await stripSide.verify(0) == .verified)
    }

    /// A Mixer whose order differs from the headers', seen at the one strip whose header is known
    /// (the selected C's strip is first, C is third): nothing binds the requested header, so no
    /// strip is written and the selection stays.
    @Test func aReorderedMixerRefusesBeforeWritingAndKeepsTheSelection() async {
        let f = Logic13SelectFixture(headers: ["A", "B", "C"],
                                     strips: [.init("C", 2), .init("A", 0), .init("B", 1)], selected: 2)
        #expect(f.select(0))
        #expect(f.events == ["rail_write"])
        #expect(await f.verify(0) == .mismatch(selectedIndex: 2))
        #expect(f.mixerSelectedStrip == 0)
    }

    /// TRACK-1600-IDENTITY: a reordered Mixer that lines up at the selected row (strips B, A, C under
    /// headers A, B, C with C selected). One aligned row is not a mapping for the whole Mixer, so the
    /// request for A is refused before any Mixer write: B is never selected, C stays.
    @Test func aReorderedMixerThatLinesUpAtTheSelectedRowRefusesBeforeAnyMixerWrite() async {
        let f = Logic13SelectFixture(headers: ["A", "B", "C"],
                                     strips: [.init("B", 1), .init("A", 0), .init("C", 2)], selected: 2)
        #expect(f.outcome(0) == .mixerRefused("mixer_strips_differ_from_track_headers"))
        #expect(f.events == ["rail_write"])
        #expect(await f.verify(2) == .verified)
        #expect(f.mixerSelectedStrip == 2)
    }

    /// Different populations: an output strip among the tracks' strips. Refused before writing.
    @Test func aStripThatBelongsToNoTrackAmongTheTracksRefusesBeforeWriting() async {
        let f = Logic13SelectFixture(headers: ["A", "B", "C"],
                                     strips: [.init("A", 0), .init("Stereo Out", nil), .init("B", 1), .init("C", 2)],
                                     selected: 0)
        #expect(f.outcome(1) == .mixerRefused("mixer_strips_differ_from_track_headers"))
        #expect(f.events == ["rail_write"])
        #expect(await f.verify(0) == .verified)
    }

    /// Measured on Logic 13.0, standard fixture: in All view Logic put Preview between the audio and
    /// instrument strips. The legacy ordinal route refuses All even if the names line up.
    /// 65bb559eb: a different selected track is a hard mismatch, blocking further fallback.
    @Test func theMixerInAllViewRefusesBeforeAnyMixerWrite() async throws {
        let f = Logic13SelectFixture(headers: names, strips: inOrder(names), selected: 2, mode: 2)
        let result = await f.publicSelect(0)
        #expect(f.events == ["rail_write"])
        #expect(await f.verify(2) == .verified)
        guard case .error(let text) = result, let body = decodedJSONObject(text) else {
            Issue.record("expected a hard selection mismatch, got \(result)")
            return
        }
        #expect(body["state"] as? String == "C")
        #expect(body["error"] as? String == "readback_mismatch")
        #expect(body["observed"] as? Int == 2)
        #expect(body["selected"] == nil)
        #expect(body["mixer_refusal"] as? String == "mixer_not_in_tracks_view")
        #expect(!(try #require(body["mixer_write_attempted"] as? Bool)))
        #expect(try #require(body["fallback_unsafe"] as? Bool))
        #expect(!channelResultIsVerified(result))
    }

    /// Measured on Logic 13.0: with the Audio type filter off in Tracks view the audio strips left the
    /// Mixer and every later strip moved up. A filter that is off refuses.
    @Test func aTypeFilterThatIsOffRefusesBeforeAnyMixerWrite() async {
        let f = Logic13SelectFixture(headers: names, strips: inOrder(names), selected: 2, filtersOff: [0])
        #expect(f.outcome(0) == .mixerRefused("mixer_type_filter_off"))
        #expect(f.events == ["rail_write"])
        #expect(await f.verify(2) == .verified)
    }

    /// 13.0.1, 12-28: the refusal said only that the selections could not be verified.
    @Test(arguments: [true, false])
    func aRefusalNamesTheSwitchedOffStripType(_ off: Bool) async throws {
        let f = Logic13SelectFixture(headers: names, strips: inOrder(names), selected: 2, filtersOff: off ? [7] : [])
        f.version = "13.0.1"
        let result = await f.publicSelect(0)
        guard off else { #expect(channelResultIsVerified(result)); return }
        let body = try #require(decodedJSONObject(result.message))
        #expect(body["error"] as? String == "selection_not_exclusive")
        #expect(body["mixer_refusal"] as? String == "mixer_type_filter_off")
        let hint = try #require(body["hint"] as? String)
        #expect(hint.contains("Switch every type on"))
        #expect(!(try #require(body["write_attempted"] as? Bool)))
        #expect(f.events.isEmpty)
    }

    /// After the write, only the SAME retained header counts: a new element in its row does not.
    /// The original strip is written back, and the attempt is still a failure.
    @Test func aRecycledTargetRowIsNotTakenForTheRetainedHeader() async {
        let f = Logic13SelectFixture(headers: ["A", "B", "C"], strips: inOrder(["A", "B", "C"]), selected: 2)
        f.recycleRowOnSelect = 0
        #expect(f.outcome(0) == .mixerUnsettled)
        #expect(f.events == ["rail_write", "mixer_write:0", "mixer_write:2"])
        #expect(await f.verify(2) == .verified)
    }

    /// TRACK-1600-OUTCOME: the write selects a replacement header at the requested row and the
    /// restore is refused, so the replacement stays the only selected row. The ordinal read-back
    /// would call that State A; the failure must reach the caller instead, and delete and duplicate,
    /// which act on the selection, must not be sent.
    @Test func aRecycledRowWithARefusedRestoreIsNotStateAAndStopsDeleteAndDuplicate() async throws {
        let f = Logic13SelectFixture(headers: ["A", "B", "C"], strips: inOrder(["A", "B", "C"]), selected: 2)
        f.recycleRowOnSelect = 0
        f.mixerWritesAccepted = 1
        let result = await f.publicSelect(0)
        #expect(f.events == ["rail_write", "mixer_write:0", "mixer_write:2"])
        #expect(await f.verify(0) == .verified)
        guard case .error(let text) = result else { Issue.record("expected State C, got \(result)"); return }
        #expect(text.contains("mixer_write_unsettled"))
        #expect(!channelResultIsVerified(result))

        let select = FixedSelectChannel(result: result)
        let keys = MockChannel(id: .cgEvent)
        let router = ChannelRouter()
        await router.register(select)
        await router.register(keys)
        for command in ["delete", "duplicate"] {
            let answer = await TrackDispatcher.handle(
                command: command, params: ["index": .int(0), "expected_name": .string("A")],
                router: router, cache: StateCache(), liveTrackNames: sharedLiveTrackNames([0: "A"]))
            let refused = try #require(answer.isError)
            #expect(refused)
        }
        #expect(await select.selects == 2)
        #expect(await select.others.isEmpty)
        #expect(await keys.executedOps.isEmpty)
    }

    /// Several selected tracks are ordinary use: the one asked for becomes the only one, whether it was among
    /// them or not (all eight such renames were refused in Logic 13.0, 2026-12-23).
    @Test(arguments: [[1, 2], [0, 1], [0, 1, 2]])
    func aTrackIsSelectedAloneOutOfSeveralSelectedOnes(before: [Int]) {
        let f = Logic13SelectFixture(headers: names, strips: inOrder(names), selected: 2)
        f.selectTogether(before)
        #expect(f.outcome(0) == .selected)
        #expect(f.events == ["rail_write", "mixer_write:0"])
        #expect(f.selectedRow == 0)
        #expect(f.mixerSelectedStrip == 0)
    }

    /// Import undo can restore a single Mixer child alongside multiple selected headers.
    @Test func importUndoUsesTheCompleteMapping() async {
        let f = Logic13SelectFixture(headers: names, strips: inOrder(names), selected: 2)
        f.alsoSelect(1)
        #expect(f.outcome(0) == .selected)
        #expect(f.events == ["rail_write", "mixer_write:0"])
    }

    /// TRACK-1600-CUSTODY: the caller's permission is withdrawn while the fallback reads the strips
    /// it decides by. The check must come after those reads, at the setter: no Mixer write.
    @Test func permissionWithdrawnDuringTheFinalStripReadsStopsTheMixerWrite() async {
        let f = Logic13SelectFixture(headers: names, strips: inOrder(names), selected: 2)
        f.revokeOnStripRead = true
        let selected = AXLogicProElements.selectTrackViaAX(at: 0, runtime: f.runtime,
                                                          permittingWrite: { !f.revoked }, willWrite: {})
        #expect(f.revoked)
        #expect(!f.events.contains { $0.hasPrefix("mixer_write") })
        #expect(!selected)
        #expect(await f.verify(0) == .mismatch(selectedIndex: 2))
    }

    /// TRACK-1600-EDITOR: the Mixer route reads no AXHelp, which ends an inline rename.
    @Test func theMixerRouteReadsNoHelp() {
        let f = Logic13SelectFixture(headers: ["A", "B", "C"],
                                     strips: [.init("Old A", 0), .init("A", 1), .init("C", 2)], selected: 2)
        _ = f.select(0)
        #expect(f.events.contains("mixer_write:0"))
        #expect(f.helpReads == 0)
    }

    /// TRACK-1600-EDITOR: with a text editor focused, track.select refuses before activating,
    /// reading the headers or writing anything, as mute, solo and arm do.
    @Test func anOpenTextEditorRefusesSelectBeforeActivationOrAnyWrite() async {
        let f = Logic13SelectFixture(headers: names, strips: inOrder(names), selected: 2, editorOpen: true)
        let result = await AccessibilityChannel.defaultSelectTrack(
            params: ["index": "0"], runtime: f.runtime, processRuntime: f.processRuntime)
        guard case .error(let text) = result else { Issue.record("expected a refusal, got \(result)"); return }
        #expect(text.contains("unsafe_focus_for_synthetic_key"))
        #expect(text.contains("track selection"))
        #expect(f.events.isEmpty)
        #expect(f.activations == 0)
        #expect(f.helpReads == 0)
        #expect(await f.verify(2) == .verified)
    }

    @Test func withoutAMixerTheNoOpIsReportedAsMismatchNotSelected() async {
        let f = Logic13SelectFixture(headers: names, strips: [], selected: 2, withMixer: false)
        #expect(f.select(1))
        #expect(f.events == ["rail_write"])
        #expect(await f.verify(1) == .mismatch(selectedIndex: 2))
    }
}

/// Answers `track.select` with a result the real Accessibility path produced, and counts the calls.
private actor FixedSelectChannel: Channel {
    nonisolated let id: ChannelID = .accessibility
    let result: ChannelResult
    private(set) var selects = 0
    private(set) var others: [String] = []
    init(result: ChannelResult) { self.result = result }
    func start() async throws {}
    func stop() async {}
    func execute(operation: String, params: [String: String]) async -> ChannelResult {
        if operation == "track.select" { selects += 1; return result }
        others.append(operation)
        return .error("unexpected \(operation)")
    }
    func healthCheck() async -> ChannelHealth { .healthy(detail: "fixed select") }
}

/// Rung order on Logic 13: the rail's AXSelectedChildren write is acknowledged and moves nothing, so
/// once a process and document were seen to behave that way the Mixer's setter goes first.
@Suite("Track selection: rung order follows what this process and document were seen to do")
struct TrackSelectRungOrderTests {
    private let names = ["Audio 1", "Audio 2", "Deluxe Classic", "Studio Grand"]

    private func fixture(selected: Int = 2, probe: Bool = false) -> Logic13SelectFixture {
        Logic13SelectFixture(headers: names, strips: inOrder(names) + [.init("Stereo Out", nil)],
                             selected: selected, withWalkProbe: probe)
    }

    @Test func afterTheRailWriteWasSeenToDoNothingTheNextMoveGoesStraightToTheMixer() async {
        let f = fixture()
        let logic = f.sharedRuntime
        #expect(AXLogicProElements.selectTrackOutcome(at: 0, runtime: logic) == .selected)
        #expect(f.events == ["rail_write", "mixer_write:0"])
        #expect(AXLogicProElements.selectTrackOutcome(at: 1, runtime: logic) == .selected)
        #expect(f.events == ["rail_write", "mixer_write:0", "mixer_write:1"],
                "the rail write was repeated although it was seen to do nothing")
        #expect(await AccessibilityChannel.verifyTrackSelection(index: 1, runtime: logic) == .verified)
        #expect(f.mixerSelectedStrip == 1)
    }

    @Test func aTrackThatIsAlreadyTheOnlySelectedRowIsNotWrittenAtAll() {
        let f = fixture()
        let logic = f.sharedRuntime
        _ = AXLogicProElements.selectTrackOutcome(at: 0, runtime: logic)
        var writes = 0
        #expect(AXLogicProElements.selectTrackOutcome(at: 0, runtime: logic, willWrite: { writes += 1 }) == .selected)
        #expect(writes == 0)
        #expect(f.events == ["rail_write", "mixer_write:0"])
    }

    @Test func aMixerSetterThatDoesNothingFallsBackToARailWriteThatWorks() {
        let f = fixture()
        let logic = f.sharedRuntime
        #expect(AXLogicProElements.selectTrackOutcome(at: 0, runtime: logic) == .selected)
        // The rail write has started to work and the Mixer's setter now refuses without moving anything.
        f.railWriteMoves = true
        f.mixerWritesAccepted = 1
        #expect(AXLogicProElements.selectTrackOutcome(at: 1, runtime: logic) == .selected)
        #expect(f.events == ["rail_write", "mixer_write:0", "mixer_write:1", "rail_write"])
        // The rail write landed: it is not remembered as inert any more.
        f.mixerWritesAccepted = nil
        f.railWriteMoves = false
        #expect(AXLogicProElements.selectTrackOutcome(at: 3, runtime: logic) == .selected)
        #expect(f.events.suffix(2) == ["rail_write", "mixer_write:3"])
    }

    @Test func aMixerSetterThatDoesNothingAndARailThatDoesNothingEndsUnsettled() {
        let f = fixture()
        let logic = f.sharedRuntime
        _ = AXLogicProElements.selectTrackOutcome(at: 0, runtime: logic)
        f.mixerWritesAccepted = 1
        #expect(AXLogicProElements.selectTrackOutcome(at: 1, runtime: logic) == .mixerUnsettled)
        #expect(f.events == ["rail_write", "mixer_write:0", "mixer_write:1", "rail_write"])
    }

    @Test func aSelectionThatWentToAThirdRowAndCameBackIsNotTreatedAsUnchanged() {
        let f = fixture()
        let logic = f.sharedRuntime
        _ = AXLogicProElements.selectTrackOutcome(at: 0, runtime: logic)
        // The Mixer write sends the selection to row 2, and it returns to row 0 a few reads later.
        f.wanderRowOnMixerWrite = 2
        f.wanderReadsBeforeReturn = 9
        let before = f.events.count
        let result = ReadbackPoll.$timing.withValue(TestReadbackClock().timing) {
            AXLogicProElements.selectTrackOutcome(at: 1, runtime: logic)
        }
        #expect(result == .mixerUnsettled)
        #expect(Array(f.events[before...]) == ["mixer_write:1"], "a second write followed a selection that had moved")
    }

    @Test func aMixerWriteThatMovedTheSelectionElsewhereStaysTerminalWithoutARailWrite() {
        let f = fixture()
        let logic = f.sharedRuntime
        _ = AXLogicProElements.selectTrackOutcome(at: 0, runtime: logic)
        f.recycleRowOnSelect = 1
        let before = f.events.count
        #expect(AXLogicProElements.selectTrackOutcome(at: 1, runtime: logic) == .mixerUnsettled)
        #expect(!f.events[before...].contains("rail_write"))
    }

    @Test func publicSelectActivatesALogicThatAnswersTrueOnceAndThenFalse() async {
        let f = fixture()
        f.frontmost = false
        f.frontmostScript = [true]
        let result = await AccessibilityChannel.defaultSelectTrack(
            params: ["index": "3"], runtime: f.runtime, processRuntime: f.processRuntime)
        guard case .success(let text) = result else { Issue.record("expected success, got \(result)"); return }
        #expect(text.contains("\"state\":\"A\"") || text.contains("\"state\" : \"A\""))
        #expect(f.activations == 1)
        #expect(f.events.contains("mixer_write:3"))
    }

    @Test func publicSelectRefusesWithoutWritingWhenTheForegroundCannotBeAcquired() async {
        let f = fixture()
        f.frontmost = false
        f.activationFails = true
        let result = await AccessibilityChannel.defaultSelectTrack(
            params: ["index": "3"], runtime: f.runtime, processRuntime: f.processRuntime)
        guard case .error(let text) = result else { Issue.record("expected a refusal, got \(result)"); return }
        #expect(text.contains("logic_not_frontmost"))
        #expect(f.events.isEmpty)
        #expect(f.activations == 1)
        #expect(await f.verify(2) == .verified)
    }

    @Test func aCallerWhosePermissionIsWithdrawnIsNeverToldSelectedForARowThatNeedsNoWrite() {
        let f = fixture()
        let logic = f.sharedRuntime
        _ = AXLogicProElements.selectTrackOutcome(at: 0, runtime: logic)
        let outcome = AXLogicProElements.selectTrackOutcome(at: 0, runtime: logic, permittingWrite: { false })
        #expect(outcome == .failed)
        #expect(f.events == ["rail_write", "mixer_write:0"])
    }

    @Test func aRowThatIsSelectedTogetherWithAnotherIsStillWritten() {
        let f = fixture()
        let logic = f.sharedRuntime
        _ = AXLogicProElements.selectTrackOutcome(at: 0, runtime: logic)
        f.alsoSelect(1)
        // The Mixer already highlights zero. Writing it still collapses the rail selection.
        let outcome = AXLogicProElements.selectTrackOutcome(at: 0, runtime: logic)
        #expect(outcome == .selected)
        #expect(f.events.last == "mixer_write:0")
    }

    @Test func anotherDocumentProbesTheRailWriteAgain() {
        let f = fixture()
        let logic = f.sharedRuntime
        _ = AXLogicProElements.selectTrackOutcome(at: 0, runtime: logic)
        f.setDocument("file:///tmp/Another.logicx")
        _ = AXLogicProElements.selectTrackOutcome(at: 1, runtime: logic)
        #expect(f.events == ["rail_write", "mixer_write:0", "rail_write", "mixer_write:1"])
    }

    @Test func anotherProcessProbesTheRailWriteAgain() {
        let f = fixture()
        _ = AXLogicProElements.selectTrackOutcome(at: 0, runtime: f.sharedRuntime)
        f.pid = 1_600_901
        _ = AXLogicProElements.selectTrackOutcome(at: 1, runtime: f.sharedRuntime)
        #expect(f.events == ["rail_write", "mixer_write:0", "rail_write", "mixer_write:1"])
    }

    @Test func aMixerThatRefusesTheLayoutFallsBackToTheRailWrite() {
        let f = fixture()
        let logic = f.sharedRuntime
        _ = AXLogicProElements.selectTrackOutcome(at: 0, runtime: logic)
        f.showMixerInAllView()
        let outcome = AXLogicProElements.selectTrackOutcome(at: 1, runtime: logic)
        #expect(outcome == .mixerRefused("mixer_not_in_tracks_view"))
        #expect(f.events == ["rail_write", "mixer_write:0", "rail_write"])
    }

    @Test func aRailWriteThatLandsAfterAllIsForgottenAsInert() {
        let f = fixture()
        let logic = f.sharedRuntime
        _ = AXLogicProElements.selectTrackOutcome(at: 0, runtime: logic)
        // Logic starts moving the selection for the rail's write while the Mixer cannot be used.
        f.showMixerInAllView()
        f.railWriteMoves = true
        #expect(AXLogicProElements.selectTrackOutcome(at: 1, runtime: logic) == .selected)
        #expect(f.events == ["rail_write", "mixer_write:0", "rail_write"])
        // Remembering is over: with the Mixer usable again and the rail inert again, the next move
        // writes the rail first.
        f.showMixerInTracksView()
        f.railWriteMoves = false
        #expect(AXLogicProElements.selectTrackOutcome(at: 3, runtime: logic) == .selected)
        #expect(f.events == ["rail_write", "mixer_write:0", "rail_write", "rail_write", "mixer_write:3"])
    }

    @Test func aMixerWriteThatDoesNotSettleSendsTheNextCallBackThroughTheRailWrite() {
        let f = fixture()
        let logic = f.sharedRuntime
        _ = AXLogicProElements.selectTrackOutcome(at: 0, runtime: logic)
        f.recycleRowOnSelect = 1
        #expect(AXLogicProElements.selectTrackOutcome(at: 1, runtime: logic) == .mixerUnsettled)
        f.recycleRowOnSelect = nil
        let before = f.events.count
        _ = AXLogicProElements.selectTrackOutcome(at: 3, runtime: logic)
        #expect(f.events[before...].first == "rail_write")
    }

    @Test func aRailThatWorksIsNeverRemembered() {
        let f = fixture()
        f.railWriteMoves = true
        let logic = f.sharedRuntime
        #expect(AXLogicProElements.selectTrackOutcome(at: 0, runtime: logic) == .selected)
        #expect(AXLogicProElements.selectTrackOutcome(at: 1, runtime: logic) == .selected)
        #expect(f.events == ["rail_write", "rail_write"])
    }

    @Test func publicSelectStillEndsStateAOnTheSettledReadbackWhenTheRailWriteIsSkipped() async {
        let f = fixture()
        let logic = f.sharedRuntime
        _ = await AccessibilityChannel.defaultSelectTrack(
            params: ["index": "0"], runtime: logic, processRuntime: f.processRuntime)
        let result = await AccessibilityChannel.defaultSelectTrack(
            params: ["index": "3"], runtime: logic, processRuntime: f.processRuntime)
        guard case .success(let text) = result else { Issue.record("expected success, got \(result)"); return }
        #expect(text.contains("\"state\":\"A\"") || text.contains("\"state\" : \"A\""))
        #expect(f.events == ["rail_write", "mixer_write:0", "mixer_write:3"])
        #expect(f.mixerSelectedStrip == 3)
    }
}

/// Inside one track operation the rail is walked for once, and every later lookup proves that the
/// held rail is still the rail of the same window and document before it is used.
@Suite("Track rail session: one walk per operation, proven before every reuse")
struct TrackRailSessionTests {
    private let names = ["Audio 1", "Audio 2", "Deluxe Classic", "Studio Grand"]

    private func fixture() -> Logic13SelectFixture {
        Logic13SelectFixture(headers: names, strips: inOrder(names), selected: 2, withWalkProbe: true)
    }

    /// Child reads of the probe that one uncached lookup of the rail makes.
    private func readsPerWalk(_ f: Logic13SelectFixture) -> Int {
        let before = f.probeReads
        _ = AXLogicProElements.allTrackHeaders(runtime: f.runtime)
        return f.probeReads - before
    }

    @Test func commandDropsAStillAttachedRailWhenItsWindowGainsAPreferredList() throws {
        let f = fixture()
        let runtime = f.runtime
        try TrackRailSession.$selection.withValue(TrackRailSession()) {
            let original = try #require(AXLogicProElements.getTrackHeaders(runtime: runtime))
            #expect(CFEqual(original, f.rail))
            let list = f.b.element(1_600_800)
            f.b.setRole(list, kAXListRole as String)
            f.b.setAttribute(list, kAXIdentifierAttribute as String, "Track Headers")
            f.b.setChildren(f.window, [f.rail, list])
            let fresh = TrackRailSession.fresh { AXLogicProElements.getTrackHeaders(runtime: runtime) }
            let current = try #require(fresh)
            #expect(CFEqual(current, list))
        }
    }

    @Test func nestedPreferredRailSupersedesTheHeldGroup() throws {
        let f = fixture(), sibling = try #require(f.walkProbe)
        let runtime = f.runtime
        try TrackRailSession.$selection.withValue(TrackRailSession()) {
            let original = try #require(AXLogicProElements.getTrackHeaders(runtime: runtime))
            #expect(CFEqual(original, f.rail))
            let list = f.b.element(1_600_800)
            f.b.setRole(list, kAXListRole as String)
            f.b.setAttribute(list, kAXIdentifierAttribute as String, "Track Headers")
            f.b.setChildren(sibling, [list])
            let live = TrackRailSession.fresh { AXLogicProElements.getTrackHeaders(runtime: runtime) }
            let replacement = try #require(live)
            #expect(CFEqual(replacement, list))
        }
    }

    @Test func mixerUnderInspectorLosesItsBinding() throws {
        let f = fixture()
        f.b.controlBatchReadsEnabled = true
        let runtime = f.runtime
        try TrackRailSession.$selection.withValue(TrackRailSession()) {
            let owner = try #require(AXMixerStripBinding.currentMixerLookup(in: f.window, runtime: runtime).mixer)
            let parent = try #require(AXHelpers.getAttribute(owner, kAXParentAttribute as String, runtime: runtime.ax) as AXUIElement?)
            f.b.setAttribute(parent, kAXDescriptionAttribute as String, "Inspector")
            let live = AXMixerStripBinding.currentMixerLookup(in: f.window, runtime: runtime)
            if case .found = live { Issue.record("accepted Inspector as Mixer") }
        }
    }

    @Test func selectionDropsDetachedOwnersEvenWithStaleParents() {
        let f = fixture(), session = TrackRailSession()
        TrackRailSession.$selection.withValue(session) {
            _ = AXLogicProElements.getTrackHeaders(runtime: f.runtime)
            _ = AXMixerStripBinding.currentMixerLookup(in: f.window, runtime: f.runtime)
            f.b.setChildren(f.window, [])
            #expect(session.provenRail(runtime: f.runtime) == nil)
            #expect(session.provenMixer(in: f.window, runtime: f.runtime) == nil)
        }
    }

    @Test func withoutASessionEveryLookupWalks() {
        let f = fixture()
        let perWalk = readsPerWalk(f)
        #expect(perWalk > 0)
        let before = f.probeReads
        let logic = f.runtime
        for _ in 0..<4 { _ = AXLogicProElements.allTrackHeaders(runtime: logic) }
        #expect(f.probeReads - before == 4 * perWalk)
    }

    @Test func insideASessionOnlyTheFirstLookupWalks() {
        let f = fixture()
        let perWalk = readsPerWalk(f)
        let logic = f.runtime
        let before = f.probeReads
        let counts = TrackRailSession.scoped {
            (0..<5).map { _ in AXLogicProElements.allTrackHeaders(runtime: logic).count }
        }
        #expect(counts == [4, 4, 4, 4, 4])
        #expect(f.probeReads - before == perWalk)
    }

    @Test func aSessionEndsWithItsOperation() {
        let f = fixture()
        let perWalk = readsPerWalk(f)
        let logic = f.runtime
        let before = f.probeReads
        TrackRailSession.scoped { _ = AXLogicProElements.allTrackHeaders(runtime: logic) }
        _ = AXLogicProElements.allTrackHeaders(runtime: logic)
        #expect(f.probeReads - before == 2 * perWalk)
    }

    @Test func aWindowThatIsNoLongerTheMainWindowIsNotServedFromTheHeldRail() {
        let f = fixture()
        let logic = f.runtime
        TrackRailSession.scoped {
            #expect(AXLogicProElements.allTrackHeaders(runtime: logic).count == 4)
            let other = f.b.element(1_600_700)
            f.b.setAttribute(other, kAXRoleAttribute as String, kAXWindowRole as String)
            f.b.setAttribute(other, kAXTitleAttribute as String, "Other - Tracks")
            f.b.setChildren(other, [])
            f.b.setAttribute(f.app, kAXWindowsAttribute as String, [other])
            f.b.setAttribute(f.app, kAXMainWindowAttribute as String, other)
            #expect(AXLogicProElements.allTrackHeaders(runtime: logic).isEmpty)
        }
    }

    @Test func aDocumentThatChangedIsNotServedFromTheHeldRail() {
        let f = fixture()
        let logic = f.runtime
        let perWalk = readsPerWalk(f)
        TrackRailSession.scoped {
            _ = AXLogicProElements.allTrackHeaders(runtime: logic)
            let before = f.probeReads
            f.setDocument("file:///tmp/Another.logicx")
            _ = AXLogicProElements.allTrackHeaders(runtime: logic)
            #expect(f.probeReads - before == perWalk)
        }
    }

    @Test func aRailThatLeftTheWindowIsNotServedFromTheHeldRail() {
        let f = fixture()
        let logic = f.runtime
        let perWalk = readsPerWalk(f)
        TrackRailSession.scoped {
            _ = AXLogicProElements.allTrackHeaders(runtime: logic)
            let before = f.probeReads
            // The rail now hangs under an element that is not the window.
            let elsewhere = f.b.element(1_600_701)
            f.b.setAttribute(f.rail, kAXParentAttribute as String, elsewhere)
            _ = AXLogicProElements.allTrackHeaders(runtime: logic)
            #expect(f.probeReads - before == perWalk)
        }
    }

    @Test func aRailThatStoppedBeingATrackHeaderRailIsNotServedFromTheHeldRail() {
        let f = fixture()
        let logic = f.runtime
        TrackRailSession.scoped {
            #expect(AXLogicProElements.allTrackHeaders(runtime: logic).count == 4)
            f.b.setAttribute(f.rail, kAXDescriptionAttribute as String, "Something else")
            f.b.setAttribute(f.rail, kAXSelectedChildrenAttribute as String, [AXUIElement]())
            // The walk may find another group that passes (this fixture's Mixer does); what it must
            // not do is answer with the rail that stopped passing.
            let now = AXLogicProElements.allTrackHeaders(runtime: logic)
            #expect(!now.contains { row in f.rows.contains { CFEqual($0, row) } })
        }
    }

    /// The first poll of a verification reads the rail; before the second, a new Track Headers list
    /// appears in the same window and document (discovery prefers it) and the retired group now
    /// reads the target as the only selected row. Every poll resolves the rail as discovery finds
    /// it, so the verdict comes from the list.
    @Test func aRailReplacedBetweenVerificationPollsDecidesFromTheNewRail() async {
        let f = Logic13SelectFixture(headers: names, strips: inOrder(names), selected: 3, withWalkProbe: true)
        let logic = f.runtime
        let list = f.b.element(1_600_800)
        var listRows: [AXUIElement] = []
        for i in 0..<4 {
            let row = f.b.element(1_600_810 + i)
            f.b.setAttribute(row, kAXRoleAttribute as String, kAXLayoutItemRole as String)
            f.b.setAttribute(row, kAXSelectedAttribute as String, NSNumber(value: i == 0 ? 1 : 0))
            f.b.setChildren(row, [])
            listRows.append(row)
        }
        f.b.setAttribute(list, kAXRoleAttribute as String, kAXListRole as String)
        f.b.setAttribute(list, kAXIdentifierAttribute as String, "Track Headers")
        f.b.setChildren(list, listRows)
        var armed = false
        var replaced = false
        f.onAttributeRead = { element, attribute in
            guard attribute == kAXSelectedAttribute as String else {
                // The first read of anything after the last row was read in poll 1.
                if armed, !replaced {
                    replaced = true
                    f.b.setAttribute(f.rows[3], kAXSelectedAttribute as String, NSNumber(value: 0))
                    f.b.setAttribute(f.rows[2], kAXSelectedAttribute as String, NSNumber(value: 1))
                    f.b.setChildren(f.window, [f.rail, list])
                }
                return
            }
            if CFEqual(element, f.rows[3]) { armed = true }
        }
        // Inside a region that holds the rail, as the lookups before the verification run.
        let verdict = await TrackRailSession.scoped { () async -> AccessibilityChannel.TrackSelectionVerification in
            _ = AXLogicProElements.allTrackHeaders(runtime: logic)
            return await AccessibilityChannel.verifyTrackSelection(index: 2, runtime: logic)
        }
        #expect(replaced, "the replacement was never installed")
        #expect(verdict == .mismatch(selectedIndex: 0))
    }

    @Test func aVerificationTiedToTheRetainedTargetDoesNotVerifyAnotherElementInTheRow() async {
        let f = Logic13SelectFixture(headers: names, strips: inOrder(names), selected: 2)
        let logic = f.runtime
        let other = f.b.element(1_609_001)
        #expect(await AccessibilityChannel.verifyTrackSelection(index: 2, runtime: logic, retained: f.rows[2]) == .verified)
        #expect(await AccessibilityChannel.verifyTrackSelection(index: 2, runtime: logic, retained: other) != .verified)
    }

    @Test func aRailWhoseRoleChangedIsNotServedFromTheHeldRail() {
        let f = fixture()
        let logic = f.runtime
        TrackRailSession.scoped {
            #expect(AXLogicProElements.allTrackHeaders(runtime: logic).count == 4)
            f.b.setAttribute(f.rail, kAXRoleAttribute as String, kAXScrollAreaRole as String)
            let now = AXLogicProElements.allTrackHeaders(runtime: logic)
            #expect(!now.contains { row in f.rows.contains { CFEqual($0, row) } })
        }
    }

    @Test func aLookupUnderFreshWalksEvenInsideAScope() {
        let f = fixture()
        let perWalk = readsPerWalk(f)
        let logic = f.runtime
        let before = f.probeReads
        TrackRailSession.scoped {
            _ = AXLogicProElements.allTrackHeaders(runtime: logic)
            _ = AXLogicProElements.allTrackHeaders(runtime: logic)
            TrackRailSession.fresh { _ = AXLogicProElements.allTrackHeaders(runtime: logic) }
            _ = AXLogicProElements.allTrackHeaders(runtime: logic)
        }
        #expect(f.probeReads - before == 2 * perWalk)
    }

    @Test func aDocumentThatDoesNotReadIsNeverHeld() {
        let f = fixture()
        f.b.removeAttribute(f.window, kAXDocumentAttribute as String)
        let logic = f.runtime
        let perWalk = readsPerWalk(f)
        let before = f.probeReads
        TrackRailSession.scoped { for _ in 0..<3 { _ = AXLogicProElements.allTrackHeaders(runtime: logic) } }
        #expect(f.probeReads - before == 3 * perWalk)
    }

    @Test func publicSelectWalksForTheRailOnlyWhereItDecides() async {
        let f = fixture()
        let logic = f.sharedRuntime
        // Learn the rail write is inert so the measured call is the steady state.
        _ = await AccessibilityChannel.defaultSelectTrack(
            params: ["index": "0"], runtime: logic, processRuntime: f.processRuntime)
        let perWalk = readsPerWalk(f)
        let before = f.probeReads
        let result = await AccessibilityChannel.defaultSelectTrack(
            params: ["index": "3"], runtime: logic, processRuntime: f.processRuntime)
        guard case .success(let text) = result else { Issue.record("expected success, got \(result)"); return }
        #expect(text.contains("\"state\":\"A\"") || text.contains("\"state\" : \"A\""))
        // Includes discovery of both owners and the entry checks.
        #expect(f.probeReads - before <= 12 * perWalk, "reads \(f.probeReads - before), one walk \(perWalk)")
    }
}
