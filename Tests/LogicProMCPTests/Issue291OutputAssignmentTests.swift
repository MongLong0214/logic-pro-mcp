@preconcurrency import ApplicationServices
import Foundation
import MCP
import Testing
@testable import LogicProMCP

extension FakeAXRuntimeBuilder {
    func routingMode(_ id: Int) -> AXUIElement {
        let mode = element(id)
        setButton(mode, description: "channel mode", help: "Channel Mode button. Click to switch the channel strip input format.",
            value: "Stereo", x: 1, y: 1, width: 10, height: 10)
        setChildren(mode, [])
        return mode
    }

    func routingHeaders(_ rail: AXUIElement, window: AXUIElement) -> AXUIElement {
        let split = element(8291400), left = element(8291401), right = element(8291402)
        let scroll = element(8291403), legend = element(8291404), show = element(8291405)
        for part in [split, left, right] { setRole(part, kAXSplitGroupRole as String) }
        setRole(scroll, kAXScrollAreaRole as String)
        setRole(legend, kAXGroupRole as String)
        setRole(rail, kAXGroupRole as String)
        setAttribute(rail, kAXDescriptionAttribute as String, "Tracks header")
        setRole(show, kAXCheckBoxRole as String)
        setAttribute(show, kAXDescriptionAttribute as String, "Show/Hide Hidden Tracks   H")
        setAttribute(show, kAXValueAttribute as String, 1)
        setAttribute(show, kAXWindowAttribute as String, window)
        setChildren(show, [])
        setChildren(scroll, [rail])
        setChildren(left, [scroll])
        setChildren(legend, [show])
        setChildren(right, [legend])
        setChildren(split, [left, right])
        return split
    }

    func routingPane(_ mixer: AXUIElement) -> AXUIElement {
        let pane = element(8291000), toolbar = element(8291001), filters = element(8291002)
        for group in [pane, toolbar, filters] {
            setRole(group, kAXGroupRole as String)
            setAttribute(group, kAXDescriptionAttribute as String, "Mixer")
        }
        let modes = ["Single", "Tracks", "All"].enumerated().map { index, title in
            let mode = element(8291010 + index)
            setRole(mode, kAXRadioButtonRole as String)
            setAttribute(mode, kAXDescriptionAttribute as String, title)
            setAttribute(mode, kAXValueAttribute as String, index == 2 ? 1 : 0)
            setChildren(mode, [])
            return mode
        }
        let types = ["Audio", "Inst", "Aux", "Bus", "Input", "Output", "Master/VCA", "MIDI"]
        setChildren(filters, types.enumerated().map { index, title in
            let button = element(8291020 + index)
            setRole(button, kAXCheckBoxRole as String)
            setAttribute(button, kAXDescriptionAttribute as String, title)
            setAttribute(button, kAXValueAttribute as String, 1)
            setChildren(button, [])
            return button
        })
        setChildren(toolbar, modes + [filters])
        setChildren(pane, [toolbar, mixer])
        return pane
    }
}

// #291 R2 — `logic_mixer set_output_verified`. The fixture is the output popup as measured on
// Logic 12.3 in ko and de on 2026-09-28: pressing a strip's output slot parents one AXMenu to the
// Mixer's AXLayoutArea; its root holds a checked echo of the CURRENT output, `No Output`, an Output
// submenu that holds `Stereo Output` and `Output 3-4`, and a Bus submenu whose first entry reads
// `Bus 1 → Aux 1` because an aux already takes Bus 1. Pressing an entry closes the menu and
// REPLACES the strip: the held strip and its slots answer -25202 from then on, and a new strip at
// the same ordinal carries the new output (measured ko: invalid from about 0.6 s after the press).
// A bus nothing receives makes Logic add an aux strip, which the fixture models too.

private let r2PID: pid_t = 4291
private let r2InvalidElement = AXHelpers.AXStatusError(raw: -25202)
private let r2CannotComplete = AXHelpers.AXStatusError(raw: -25204)
private let r2NoValue = AXHelpers.AXStatusError(raw: -25212)
private let r2AttributeUnsupported = AXHelpers.AXStatusError(raw: -25205)

/// The labels one Logic language draws in the output popup and on the slot.
struct R2PopupLanguage: Sendable, CustomStringConvertible {
    let name: String
    let stereoOutput: String
    let noOutput: String
    let outputSubmenu: String
    let pair34: String
    let monoSubmenu: String
    let monoEntries: [String]
    let surround: String
    let busSubmenu: String
    let busWord: String
    let pan: String
    var description: String { name }

    func bus(_ number: Int) -> String { "\(busWord) \(number)" }

    static let en = R2PopupLanguage(
        name: "en", stereoOutput: "Stereo Output", noOutput: "No Output", outputSubmenu: "Output",
        pair34: "Output 3-4", monoSubmenu: "Mono", monoEntries: ["Output 1", "Output 2"],
        surround: "Surround", busSubmenu: "Bus", busWord: "Bus", pan: "Pan"
    )
    /// Measured: the ko popup keeps `Stereo Output` in English and draws the rest in Korean.
    static let ko = R2PopupLanguage(
        name: "ko", stereoOutput: "Stereo Output", noOutput: "출력 없음", outputSubmenu: "출력",
        pair34: "출력 3-4", monoSubmenu: "모노", monoEntries: ["출력 1", "출력 2"],
        surround: "서라운드", busSubmenu: "버스", busWord: "버스", pan: "패닝"
    )
    /// Measured: German draws the Output submenu AND its pairs with `Ausgang`, not `Output`.
    static let de = R2PopupLanguage(
        name: "de", stereoOutput: "Stereo-Ausgabe", noOutput: "Kein Ausgang", outputSubmenu: "Ausgang",
        pair34: "Ausgang 3-4", monoSubmenu: "Mono", monoEntries: ["Ausgang 1", "Ausgang 2"],
        surround: "Surround", busSubmenu: "Bus", busWord: "Bus", pan: "Pan"
    )
}

private enum R2SourcePopupDrift: String, CaseIterable, Sendable {
    case reordered, replaced
}

private final class R2Fixture: @unchecked Sendable {
    enum CurrentOutput { case stereo, bus(Int), label(String), blank }
    enum AfterPress { case applies, doesNothing, slotGoesBlank }
    enum AuxSend { case none, empty, occupied }
    /// A read that fails with -25204, which is not an answer.
    enum FailingRead {
        case mixerChildren, sourceStripRole, sourceInputRole, thirdStripChildren
        case secondBusOneTitle, nestedBusItemChildren
    }
    /// A read of the second `Bus 1` entry that ANSWERS with an AX status (#1062 review R2-03):
    /// -25212 or -25205, injected explicitly, because the builder reads an unset attribute as
    /// success-and-nil and that would not exercise the status path.
    enum AnsweringRead { case secondBusOneTitle(AXHelpers.AXStatusError), secondBusOneRole(AXHelpers.AXStatusError) }
    /// The root's first entry as measured on Logic 12.3 ko: a menu item whose title answers -25212
    /// and whose single child is an AXTextField holding one AXButton (the popup's search field).
    /// `withSubmenu` adds an AXMenu child beside the text field, which makes it not a search field.
    enum UntitledRootItem { case searchField, withSubmenu }

    struct Options {
        var language = R2PopupLanguage.en
        var current = CurrentOutput.stereo
        var changeSelectionAfterOutput = false
        var offerBusFive = false
        var formatChange: String?
        var loseAfterLookup: String?
        /// Strip 0's input. A bus here is what lets an output assignment close a loop.
        var sourceInput = "Input 1"
        var thirdInput: String?
        var thirdOutput: String?
        var auxInput: String?
        var auxOutput: String?
        var auxSend = AuxSend.none
        var failingRead: FailingRead?
        var afterPress = AfterPress.applies
        /// Logic adds an aux for a bus no strip receives; `always` makes any press add one.
        var alwaysCreatesStrip = false
        /// The name of the strip a press adds, as Logic adds `Output 3-4` for the first strip that plays there.
        var createdStripName: String?
        var play: Bool? = false
        var record: Bool? = false
        var mixerVisible = true
        var duplicateSubmenuStereoOutput = false
        var duplicateBusOne = false
        var answeringRead: AnsweringRead?
        var untitledRootItem: UntitledRootItem?
        /// The source strip's input-slot help; nil keeps the measured "Input slot." wording. A help
        /// that names no known slot is an input slot this project's LabelSet does not recognise.
        var sourceInputHelp: String?
        /// False: the press puts a popup-level window up, but no AXMenu appears under the Mixer.
        var menuAppearsUnderMixer = true
        /// Aux 1's input becomes this when the output popup opens, as a user reassigning it would.
        var auxInputWhilePopupOpen: String?
        /// How that change reaches AX: the input slot relabelled, or the strip's elements replaced.
        var auxChange = R2ReceiverChange.inPlace
        /// A strip is added to the Mixer when the output popup opens.
        var stripAddedWhilePopupOpen = false
        /// Synthetic source drift during the opener, before any terminal entry is selected.
        var sourceDriftWhilePopupOpen: R2SourcePopupDrift?
        /// A foreign popup already exists before this request owns or presses an output slot.
        var preexistingPopupOpen = false
    }

    let options: Options
    let b = FakeAXRuntimeBuilder()
    private let lock = NSLock()
    private var nextID = 291_20_000
    var menuClock: LateMenuClock?
    private var menuOpen = false
    private(set) var lookupFaultInjected = false
    private var pressLog: [Int] = []
    private var cancels = 0
    private var resultLabel: [Int: String] = [:]
    private var stripChildren: [Int: [AXUIElement]] = [:]
    private var invalidated: Set<Int> = []
    private var failingAttribute: [Int: String] = [:]
    private var answeringAttribute: [Int: (String, AXHelpers.AXStatusError)] = [:]
    private var failingChildren: Set<Int> = []
    private var replacedStrips = 0
    private var sourceOpenerDrifts = 0
    private var sourceOpenerStripSnapshot: [AXUIElement]?
    private var auxInputNow = ""

    private(set) var app: AXUIElement!
    private(set) var window: AXUIElement!
    private(set) var mixer: AXUIElement!
    private(set) var strips: [AXUIElement] = []
    private(set) var outputButton: AXUIElement!
    private(set) var root: AXUIElement!
    private(set) var rootEcho: AXUIElement!
    private(set) var submenuStereoOutput: AXUIElement!
    private(set) var busOne: AXUIElement!
    private(set) var secondBusOne: AXUIElement?
    private(set) var untitledRootEntry: AXUIElement?
    private(set) var pair34: AXUIElement!

    init(_ options: Options = Options()) {
        self.options = options
        let language = options.language
        auxInputNow = options.auxInput ?? language.bus(1)
        app = make()
        window = make()
        b.setAttribute(window, kAXDocumentAttribute as String, "file:///tmp/R2.logicx")
        b.setAttribute(app, kAXMainWindowAttribute as String, window)

        let controlBar = make(role: kAXGroupRole as String, description: "Control Bar")
        let play = make(role: kAXCheckBoxRole as String, description: "Play")
        let record = make(role: kAXCheckBoxRole as String, description: "Record")
        if let value = options.play { b.setAttribute(play, kAXValueAttribute as String, NSNumber(value: value ? 1 : 0)) }
        if let value = options.record { b.setAttribute(record, kAXValueAttribute as String, NSNumber(value: value ? 1 : 0)) }
        b.setChildren(controlBar, [play, record])

        mixer = make(role: "AXLayoutArea", description: "Mixer")
        if case .mixerChildren = options.failingRead {
            b.setAttribute(mixer, kAXRoleAttribute as String, kAXGroupRole as String)
            b.setAttribute(mixer, kAXIdentifierAttribute as String, "Mixer")
        }
        let current: String
        switch options.current {
        case .stereo: current = language.stereoOutput
        case .bus(let number): current = language.bus(number)
        case .label(let label): current = label
        case .blank: current = ""
        }
        let (audio, audioOutput) = strip(name: "Audio 1", output: current, input: options.sourceInput, inputHelp: options.sourceInputHelp)
        outputButton = audioOutput
        let (aux, _) = strip(name: "Aux 1", output: options.auxOutput ?? language.stereoOutput,
                             input: options.auxInput ?? language.bus(1), send: options.auxSend)
        let (stereoOut, _) = strip(name: "Stereo Out", output: options.thirdOutput, input: options.thirdInput)
        strips = [audio, aux, stereoOut]
        b.setChildren(mixer, strips)
        let rail = make(role: kAXGroupRole as String, description: "트랙 헤더")
        let header = make(role: kAXLayoutItemRole as String, description: "1개의 ‘Audio 1’ 트랙")
        b.setChildren(header, [])
        b.setChildren(rail, [header])
        b.setAttribute(header, kAXSelectedAttribute as String, true)
        b.linkMixerSelection(mixer, headers: [header], strips: [audio])
        b.setAttribute(window, kAXRoleAttribute as String, kAXWindowRole as String)
        b.setAttribute(app, kAXWindowsAttribute as String, [window])
        b.setChildren(window, options.mixerVisible ? [controlBar, b.routingHeaders(rail, window: window), b.routingPane(mixer)] : [controlBar, rail])
        buildPopup(current: current)
        if options.preexistingPopupOpen { menuOpen = true }
        switch options.failingRead {
        case .mixerChildren: failingChildren.insert(id(mixer))
        case .sourceStripRole: failingAttribute[id(audio)] = kAXRoleAttribute as String
        case .sourceInputRole: failingAttribute[id(stripChildren[id(audio)]![0])] = kAXRoleAttribute as String
        case .thirdStripChildren: failingChildren.insert(id(stereoOut))
        case .secondBusOneTitle, .nestedBusItemChildren, nil: break
        }
    }

    var runtime: AXLogicProElements.Runtime {
        let base = b.makeLogicRuntime(
            pid: r2PID,
            appElement: app,
            attributeValueHandler: { [self] element, attribute -> AnyObject?? in
                if let fault = options.loseAfterLookup, !lookupFaultInjected, CFEqual(element, busOne),
                   attribute == kAXEnabledAttribute as String {
                    lookupFaultInjected = true
                    switch fault {
                    case "title": b.removeAttribute(busOne, kAXTitleAttribute as String)
                    case "enabled": b.removeAttribute(busOne, kAXEnabledAttribute as String)
                    case "caption": b.removeAttribute(outputButton, kAXDescriptionAttribute as String)
                    default: Issue.record("Unknown lookup fault")
                    }
                    return .some(NSNumber(value: true))
                }
                if isGone(element) || failingAttribute[id(element)] == attribute { return .some(nil) }
                return .none
            },
            attributeValueResultHandler: { [self] element, attribute in
                if isGone(element) { return .failure(r2InvalidElement) }
                if let (answered, status) = answeringAttribute[id(element)], answered == attribute {
                    return .failure(status)
                }
                return failingAttribute[id(element)] == attribute ? .failure(r2CannotComplete) : nil
            },
            childrenHandler: { [self] element in isGone(element) ? [] : nil },
            childrenResultHandler: { [self] element in
                if isGone(element) { return .failure(r2InvalidElement) }
                return failingChildren.contains(id(element)) ? .failure(r2CannotComplete) : nil
            },
            setAttributeHandler: nil,
            performActionHandler: { [self] element, action in press(element, action) }
        )
        return AXLogicProElements.Runtime(
            logicProPID: base.logicProPID,
            ax: base.ax,
            executeAppleScript: base.executeAppleScript,
            executeAppleScriptWithTimeout: base.executeAppleScriptWithTimeout,
            onScreenWindowList: { [self] in windows() },
            postPopupMenuEscape: { Issue.record("a menu is closed on its own element; nothing may be typed") }
        )
    }

    var presses: [Int] { lock.withLock { pressLog } }
    /// AXCancel on the popup itself.
    var cancelCount: Int { lock.withLock { cancels } }
    var stripsReplaced: Int { lock.withLock { replacedStrips } }
    var sourceOpenerDriftCount: Int { lock.withLock { sourceOpenerDrifts } }
    var stripsAtSourceOpenerDrift: [AXUIElement]? { lock.withLock { sourceOpenerStripSnapshot } }
    func id(_ element: AXUIElement) -> Int { b.elementID(element) }
    func isGone(_ element: AXUIElement) -> Bool { lock.withLock { invalidated.contains(id(element)) } }

    private func make(role: String? = nil, description: String? = nil) -> AXUIElement {
        nextID += 1
        let element = b.element(nextID)
        if let role { b.setAttribute(element, kAXRoleAttribute as String, role) }
        if let description { b.setAttribute(element, kAXDescriptionAttribute as String, description) }
        return element
    }

    private func strip(
        name: String, output: String?, input: String?, send: AuxSend = .none, inputHelp: String? = nil
    ) -> (AXUIElement, AXUIElement?) {
        let strip = make(role: kAXLayoutItemRole as String)
        var children: [AXUIElement] = []
        var outputSlot: AXUIElement?
        if let input {
            let slot = make(role: kAXButtonRole as String, description: input)
            b.setAttribute(slot, kAXHelpAttribute as String,
                           inputHelp ?? "Input slot. Click and hold to choose the channel strip input.")
            children.append(slot)
        }
        if send != .none {
            // Measured shape: an occupied send is a send-slot button followed by its level knob.
            let slot = make(role: kAXButtonRole as String, description: "send button")
            b.setAttribute(slot, kAXHelpAttribute as String, "Send slot. Click to choose a send destination.")
            children.append(slot)
            if send == .occupied {
                let knob = make(role: kAXSliderRole as String, description: "send level")
                b.setAttribute(knob, kAXHelpAttribute as String, "Send Level knob. Drag to set the send level.")
                children.append(knob)
            }
        }
        if let output {
            let slot = make(role: kAXButtonRole as String, description: output)
            b.setAttribute(slot, kAXHelpAttribute as String, "Output slot. Click and hold to choose the channel strip output.")
            children.append(slot)
            outputSlot = slot
        }
        let field = make(role: kAXTextFieldRole as String, description: "이름")
        b.setAttribute(field, kAXValueAttribute as String, name)
        children.append(field)
        children.append(b.routingMode(8292000 + nextID))
        b.setChildren(strip, children)
        stripChildren[id(strip)] = children
        return (strip, outputSlot)
    }

    /// Logic replaces the audio strip's elements when its output changes: the old strip and its
    /// slots answer -25202, and a new strip at the same ordinal carries the new output.
    private func replaceAudioStrip(output: String) {
        let old = strips[0]
        invalidated.insert(id(old))
        for child in stripChildren[id(old)] ?? [] { invalidated.insert(id(child)) }
        strips[0] = strip(name: "Audio 1", output: output, input: options.sourceInput, inputHelp: options.sourceInputHelp).0
        b.setAttribute(mixer, kAXSelectedChildrenAttribute as String, [strips[options.changeSelectionAfterOutput ? 1 : 0]])
        replacedStrips += 1
    }

    /// Logic drew the source again after its change was read back, as an inspection makes it do.
    func redrawSource(moved: Bool = false) {
        replaceAudioStrip(output: options.language.bus(1))
        if moved { strips.swapAt(0, 2) }
        b.setChildren(mixer, strips)
    }

    /// Not a measured host transition: these two synthetic races keep the strip count and
    /// Aux 1 receiver unchanged while invalidating the source binding acquired before the opener.
    /// This is separate from the measured post-terminal replacement and its counter above.
    private func driftSourceAtOpener(_ drift: R2SourcePopupDrift) {
        switch drift {
        case .reordered:
            strips.swapAt(0, 2)
        case .replaced:
            let old = strips[0]
            invalidated.insert(id(old))
            for child in stripChildren[id(old)] ?? [] { invalidated.insert(id(child)) }
            strips[0] = strip(name: "Audio 1", output: resultLabel[id(rootEcho)], input: options.sourceInput,
                              inputHelp: options.sourceInputHelp).0
        }
        // Capture before any terminal action can replace the strip at the old ordinal.
        sourceOpenerStripSnapshot = strips
        sourceOpenerDrifts += 1
    }

    /// Aux 1 takes another input while the popup is open. Whether Logic relabels the slot or
    /// replaces the strip's elements is not measured, so both are modelled.
    private func reassignAuxInput(to input: String) {
        auxInputNow = input
        let aux = strips[1]
        switch options.auxChange {
        case .inPlace:
            b.setAttribute(stripChildren[id(aux)]![0], kAXDescriptionAttribute as String, input)
        case .replaced:
            invalidated.insert(id(aux))
            for child in stripChildren[id(aux)] ?? [] { invalidated.insert(id(child)) }
            strips[1] = strip(name: "Aux 1", output: options.auxOutput ?? options.language.stereoOutput, input: input,
                              send: options.auxSend).0
        }
    }

    private func item(_ title: String, result: String? = nil, submenu: [AXUIElement]? = nil) -> AXUIElement {
        let item = make(role: kAXMenuItemRole as String)
        b.setAttribute(item, kAXTitleAttribute as String, title)
        b.setAttribute(item, kAXEnabledAttribute as String, true)
        if let submenu {
            let menu = make(role: kAXMenuRole as String)
            b.setChildren(menu, submenu)
            b.setChildren(item, [menu])
        }
        if let result { resultLabel[id(item)] = result }
        return item
    }

    private func buildPopup(current: String) {
        let language = options.language
        // Measured: the root's checked entry echoes the current output, and a bus that an aux takes
        // is drawn with the aux's name.
        let echoTitle: String
        if case .bus(1) = options.current { echoTitle = "\(language.bus(1)) \u{2192} Aux 1" } else { echoTitle = current }
        rootEcho = item(echoTitle, result: current)
        submenuStereoOutput = item(language.stereoOutput, result: language.stereoOutput)
        pair34 = item(language.pair34, result: language.pair34)
        busOne = item("\(language.bus(1)) \u{2192} Aux 1", result: language.bus(1))
        b.setAttribute(rootEcho, "AXMenuItemMarkChar", "✓")
        let selected: AXUIElement? = current == language.stereoOutput ? submenuStereoOutput : (current == language.pair34 ? pair34 : busOne)
        if let selected { b.setAttribute(selected, "AXMenuItemMarkChar", "✓") }
        var outputItems = [submenuStereoOutput!]
        if options.duplicateSubmenuStereoOutput {
            outputItems.append(item(language.stereoOutput, result: language.stereoOutput))
        }
        outputItems += [
            pair34, item(language.surround), item(""),
            item(language.monoSubmenu, submenu: language.monoEntries.map { item($0, result: $0) }),
        ]
        var rootItems = [item(""), rootEcho!, item(""), item(language.noOutput, result: language.noOutput), item("")]
        rootItems.append(item(language.outputSubmenu, submenu: outputItems))
        var busItems = [busOne!]
        if options.offerBusFive { busItems.append(item(language.bus(5), result: language.bus(5))) }
        if options.duplicateBusOne {
            let second = item(language.bus(1), result: language.bus(1))
            if options.failingRead == .secondBusOneTitle { failingAttribute[id(second)] = kAXTitleAttribute as String }
            switch options.answeringRead {
            case .secondBusOneTitle(let status): answeringAttribute[id(second)] = (kAXTitleAttribute as String, status)
            case .secondBusOneRole(let status): answeringAttribute[id(second)] = (kAXRoleAttribute as String, status)
            case nil: break
            }
            secondBusOne = second
            busItems.append(second)
        }
        busItems += (2...3).map { item(language.bus($0), result: language.bus($0)) }
        let nested = item("33 - 64", submenu: [item(language.bus(33), result: language.bus(33))])
        if options.failingRead == .nestedBusItemChildren { failingChildren.insert(id(nested)) }
        busItems.append(nested)
        rootItems.append(item(language.busSubmenu, submenu: busItems))
        rootItems += [item(""), item(language.pan)]
        if let untitled = options.untitledRootItem {
            let entry = make(role: kAXMenuItemRole as String)
            answeringAttribute[id(entry)] = (kAXTitleAttribute as String, r2NoValue)
            let field = make(role: kAXTextFieldRole as String)
            b.setChildren(field, [make(role: kAXButtonRole as String)])
            var children = [field]
            if untitled == .withSubmenu {
                let menu = make(role: kAXMenuRole as String)
                b.setChildren(menu, [item(language.bus(9), result: language.bus(9))])
                children.append(menu)
            }
            b.setChildren(entry, children)
            untitledRootEntry = entry
            rootItems.insert(entry, at: 0)
        }
        root = make(role: kAXMenuRole as String)
        b.setChildren(root, rootItems)
        b.setActionNames(root, [kAXCancelAction as String])
    }

    private func press(_ element: AXUIElement, _ action: String) -> Bool {
        lock.withLock {
            let pressed = id(element)
            if action == kAXCancelAction as String {
                if menuOpen, pressed == id(root) {
                    cancels += 1
                    menuOpen = false
                    b.setChildren(mixer, strips)
                    b.setChildren(app, [])
                }
                return true
            }
            pressLog.append(pressed)
            if pressed == id(outputButton) {
                menuOpen = true
                menuClock?.expire()
                if let change = options.formatChange, change != "after" {
                    let row = strips[change == "source" ? 0 : 1]
                    if let mode = stripChildren[id(row)]?.last { b.setAttribute(mode, kAXValueAttribute as String, "Mono") }
                }
                if let drift = options.sourceDriftWhilePopupOpen { driftSourceAtOpener(drift) }
                if let input = options.auxInputWhilePopupOpen { reassignAuxInput(to: input) }
                if options.stripAddedWhilePopupOpen { strips.append(make(role: kAXLayoutItemRole as String)) }
                if options.menuAppearsUnderMixer { b.setChildren(mixer, strips + [root]) } else { b.setChildren(app, [root]) }
                // Measured: the press that opens the popup reports -25204 while the menu is up.
                return false
            }
            guard menuOpen, let label = resultLabel[pressed] else { return true }
            menuOpen = false
            switch options.afterPress {
            case .applies: replaceAudioStrip(output: label)
            case .doesNothing: break
            case .slotGoesBlank: replaceAudioStrip(output: "")
            }
            b.setChildren(mixer, strips)
            if options.formatChange == "after", let mode = stripChildren[id(strips[1])]?.last {
                b.setAttribute(mode, kAXValueAttribute as String, "Mono")
            }
            if let name = options.createdStripName {
                strips.append(strip(name: name, output: nil, input: nil).0)
                b.setChildren(mixer, strips)
                return true
            }
            let busWithoutReceiver = label.hasPrefix(options.language.busWord) && label != auxInputNow
            if options.alwaysCreatesStrip || busWithoutReceiver {
                strips.append(make(role: kAXLayoutItemRole as String))
                b.setChildren(mixer, strips)
            }
            return true
        }
    }

    private func windows() -> [[String: Any]]? {
        lock.withLock {
            var rows: [[String: Any]] = [[
                kCGWindowOwnerPID as String: NSNumber(value: r2PID),
                kCGWindowNumber as String: NSNumber(value: 29_100),
                kCGWindowLayer as String: NSNumber(value: 0),
            ]]
            if menuOpen {
                rows.append([
                    kCGWindowOwnerPID as String: NSNumber(value: r2PID),
                    kCGWindowNumber as String: NSNumber(value: 29_101),
                    kCGWindowLayer as String: NSNumber(value: 101),
                ])
            }
            return rows
        }
    }
}

private func runChannel(
    _ fixture: R2Fixture,
    destination: OutputAssignment,
    expected: OutputAssignment? = nil,
    index: Int = 0,
    byStripReference: Bool = false
) async throws -> [String: Any] {
    var params = ["index": String(index), "destination": destination.token]
    if let expected { params["expected_current"] = expected.token }
    // An unread neighbour leaves a track's strip unproved, so those cases name the strip itself.
    let held = byStripReference ? AXMixerStripBinding.Binding(
        window: fixture.window, mixer: fixture.mixer, strip: fixture.strips[index], document: "file:///tmp/R2.logicx") : nil
    let result = await AXMixerStripBinding.$current.withValue(held) { [params] in
        await AccessibilityChannel.setOutputVerified(params: params, runtime: fixture.runtime, timing: .immediate)
    }
    let data = try #require(result.message.data(using: .utf8))
    return try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
}

@Test func checkedMenuBatchesLeafAttributesAndStillDetectsConflicts() throws {
    let f = R2Fixture()
    f.b.controlBatchReadsEnabled = true
    let lock = NSLock()
    final class Counter: @unchecked Sendable { var calls = 0 }
    let counter = Counter()
    f.b.beforeBatchRead = { element, fields in
        if CFEqual(element, f.busOne), fields.contains("AXMenuItemMarkChar"), fields.contains(kAXTitleAttribute as String) {
            lock.withLock { counter.calls += 1 }
        }
    }
    defer { f.b.beforeBatchRead = nil }
    let ax = f.runtime.ax
    #expect(AccessibilityChannel.currentOutputMenuAssignment(in: f.root, runtime: ax) == .stereoOutput)
    #expect(lock.withLock { counter.calls } == 1)
    f.b.setAttribute(f.busOne, "AXMenuItemMarkChar", "✓")
    #expect(AccessibilityChannel.currentOutputMenuAssignment(in: f.root, runtime: ax) == nil)
}

@Test("R11 Tracks view routes to Bus 5 without changing presentation")
func tracksViewBusFive() async throws {
    let fixture = R2Fixture(.init(offerBusFive: true, auxInput: "Bus 5"))
    fixture.b.setAttribute(fixture.b.element(8291012), kAXValueAttribute as String, 0)
    fixture.b.setAttribute(fixture.b.element(8291011), kAXValueAttribute as String, 1)
    let body = try await runChannel(fixture, destination: .bus(5), byStripReference: true)
    #expect(body["state"] as? String == "A", "\(body)")
    #expect(dictionary(body["after"]) == json(.bus(5)))
    #expect(body["dependency_check"] as? String == "unverified")
    let reasons = try #require(body["dependency_reasons"] as? [String])
    #expect(!reasons.isEmpty)
    #expect(fixture.presses.count == 2)
}

@Test(arguments: ["title", "enabled", "caption"])
func outputRefusesUnreadTargetAfterInitialLookup(_ fault: String) async throws {
    let fixture = R2Fixture(.init(loseAfterLookup: fault))
    let result = try await runChannel(fixture, destination: .bus(1))
    #expect(fixture.lookupFaultInjected)
    #expect(result["state"] as? String == "C")
    let attempted = try #require(result["write_attempted"] as? Bool)
    #expect(!attempted)
    #expect(fixture.presses == [fixture.id(fixture.outputButton)])
}

@Test(arguments: ["missing", "unknown", "source_unknown", "mono"])
func busOutputReportsFormatEvidence(_ reading: String) async throws {
    let fixture = R2Fixture(.init(offerBusFive: true, auxInput: "Bus 5"))
    fixture.b.setAttribute(fixture.b.element(8291012), kAXValueAttribute as String, 0)
    fixture.b.setAttribute(fixture.b.element(8291011), kAXValueAttribute as String, 1)
    let source = reading == "source_unknown"
    let mode = try #require(fixture.b.makeAXRuntime().children(fixture.strips[source ? 0 : 1]).last)
    if reading == "missing" {
        fixture.b.removeAttribute(mode, kAXValueAttribute as String)
    } else {
        fixture.b.setAttribute(mode, kAXValueAttribute as String, reading == "mono" ? "Mono" : "Unrecognized")
    }
    let result = try await runChannel(fixture, destination: .bus(5), byStripReference: true)
    if reading == "mono" {
        // Logic routes mono into stereo and the other way round (v3.23.0 did it in ten languages): said, not refused.
        #expect(result["state"] as? String == "A")
        #expect(result["source_format"] as? String == "stereo")
        #expect(result["bus_receiver_formats"] as? [String] == ["mono"])
        #expect(dictionary(result["after"]) == json(.bus(5)))
        #expect(fixture.presses.count == 2)
    } else {
        #expect(result["state"] as? String == "A")
        #expect(result["dependency_check"] as? String == "unverified")
        let reasons = try #require(result["dependency_reasons"] as? [String])
        #expect(reasons.contains(source ? "Source channel format unavailable" : "Bus receiver format unavailable"))
        #expect(dictionary(result["after"]) == json(.bus(5)))
        #expect(fixture.presses.count == 2)
    }
}

@Test(arguments: ["filtered", "hidden", "collapsed", "source", "receiver", "after", "checkmark", "missing_mark"])
func outputReportsCoverageAndRequiresConsistentMenuAndFormat(_ fault: String) async throws {
    let fixture = R2Fixture(.init(formatChange: ["source", "receiver", "after"].contains(fault) ? fault : nil))
    if fault == "filtered" { fixture.b.setAttribute(fixture.b.element(8291022), kAXValueAttribute as String, 0) }
    if fault == "hidden" { fixture.b.setAttribute(fixture.b.element(8291405), kAXValueAttribute as String, 0) }
    if fault == "collapsed" {
        let arrow = fixture.b.element(8291406)
        fixture.b.setRole(arrow, kAXDisclosureTriangleRole as String)
        fixture.b.setAttribute(arrow, kAXValueAttribute as String, 0)
        let rail = try #require(fixture.b.makeAXRuntime().children(fixture.b.element(8291403)).first)
        let header = try #require(fixture.b.makeAXRuntime().children(rail).first)
        fixture.b.setChildren(header, [arrow])
    }
    if fault == "missing_mark" { fixture.b.removeAttribute(fixture.rootEcho, "AXMenuItemMarkChar") }
    if fault == "checkmark" {
        fixture.b.setAttribute(fixture.rootEcho, kAXTitleAttribute as String, "Bus 1 → Aux 1")
        fixture.b.setAttribute(fixture.submenuStereoOutput, "AXMenuItemMarkChar", "")
        fixture.b.setAttribute(fixture.busOne, "AXMenuItemMarkChar", "✓")
    }
    let result = try await runChannel(fixture, destination: .bus(1))
    if ["filtered", "hidden", "collapsed"].contains(fault) {
        #expect(result["state"] as? String == "A")
        #expect(result["dependency_check"] as? String == "unverified")
        #expect(fixture.presses == [fixture.id(fixture.outputButton), fixture.id(fixture.busOne)])
        return
    }
    #expect(result["state"] as? String == (fault == "after" ? "B" : "C"))
    let attempted = try #require(result["write_attempted"] as? Bool)
    #expect(fault == "after" ? attempted : !attempted)
    #expect(result["inverse"] == nil)
    let pressed = fixture.presses.contains(fixture.id(fixture.busOne))
    #expect(fault == "after" ? pressed : !pressed)
}

private func json(_ assignment: OutputAssignment) -> NSDictionary {
    assignment.json as NSDictionary
}

private func dictionary(_ value: Any?) -> NSDictionary? {
    value as? NSDictionary
}

// MARK: - The parse

/// Kills M01: dropping the 1...256 range check on a bus number (`bus:0`, `bus:257` would parse).
@Test("a destination round-trips through its token, and a malformed one is refused")
func outputAssignmentTokensRoundTrip() {
    for assignment: OutputAssignment in [.bus(1), .bus(256), .physical(3, 4), .stereoOutput, .noOutput] {
        #expect(OutputAssignment(token: assignment.token) == assignment)
    }
    for bad in ["bus:0", "bus:257", "physical:4-3", "physical:3", "physical:3-4-5", "bus:x", "stereo", ""] {
        #expect(OutputAssignment(token: bad) == nil, "\(bad) must not parse")
    }
    #expect(OutputAssignment.make(kind: "bus", number: 1, ports: [1, 2]).value == nil)
    #expect(OutputAssignment.make(kind: "physical", number: nil, ports: [3, 4, 5]).value == nil)
    #expect(OutputAssignment.make(kind: "no_output", number: 2, ports: nil).value == nil)
}

/// The label Logic 13.0's main output slot carries, read in all ten locales (2026-12-12 censuses).
@Test("Logic 13's main output slot reads as the stereo output in every locale", arguments: [
    "Stereo Out", "스테레오 출력", "ステレオ出力", "Stereo-Ausgang", "Salida estéreo", "Sortie stéréo",
    "Uscita stereo", "Saída Estéreo", "立体声输出", "立體聲輸出",
])
func logic13MainOutputSlotIsTheStereoOutput(_ label: String) {
    #expect(OutputAssignment.observed(slotLabel: label) == .stereoOutput)
}

/// Kills M02: classifying a Bus entry's whole title instead of cutting it at the arrow Logic
/// appends; and M04: parsing a pair with R1's physical prefix, which has no German `Ausgang`.
@Test("slot descriptions classify by structure in en, ko and de", arguments: [R2PopupLanguage.en, .ko, .de])
func outputAssignmentReadsSlotDescriptions(_ language: R2PopupLanguage) {
    #expect(OutputAssignment.observed(slotLabel: language.stereoOutput) == .stereoOutput)
    #expect(OutputAssignment.observed(slotLabel: language.noOutput) == .noOutput)
    #expect(OutputAssignment.observed(slotLabel: language.bus(1)) == .bus(1))
    #expect(OutputAssignment.observed(slotLabel: language.pair34) == .physical(3, 4))
    // 13.0.1, 12-29: the slot itself says `Out 3-4`, the menu and the new strip `Output 3-4`.
    #expect(OutputAssignment.observed(slotLabel: "Out 3-4") == .physical(3, 4))
    #expect(OutputAssignment.observed(slotLabel: "Out") == nil && OutputAssignment.observed(slotLabel: "Outer 3-4") == nil)
    // A mono entry is not a pair, and a submenu title alone is nothing.
    #expect(OutputAssignment.observed(slotLabel: language.monoEntries[0]) == nil)
    #expect(OutputAssignment.observed(slotLabel: language.outputSubmenu) == nil)
    // The receiver suffix Logic appends at run time is cut at the arrow before classifying.
    #expect(OutputAssignment.busNumber(ofMenuItemTitle: "\(language.bus(1)) \u{2192} Aux 1") == 1)
    #expect(OutputAssignment.busNumber(ofMenuItemTitle: language.bus(12)) == 12)
    #expect(OutputAssignment.busNumber(ofMenuItemTitle: "33 - 64") == nil)
}

// MARK: - State A

@Test func outputAssignmentStopsAtTheLegacyLeaf() async throws {
    let fixture = R2Fixture(), clock = LateMenuClock()
    fixture.menuClock = clock
    let body = try await OperationTraceContext.$current.withValue(clock.context) {
        try await runChannel(fixture, destination: .bus(1))
    }
    do {
        let held = body["write_attempted"] as? Bool == false
        #expect(held)
    }
    #expect(body["popup_menu_state"] as? String == "closed")
    #expect(fixture.presses.count == 1 && fixture.cancelCount == 1)
}

/// Kills M03 (red-on-revert): removing the entry press. The slot then never changes and the
/// after-read says so, State B. And M21: re-reading the slot element held from before the press,
/// which Logic has replaced by then, so it answers -25202 and the reply is State B.
@Test("Audio 1 to Bus 1 reads back Bus 1 with the strip count unchanged")
func outputAssignmentBusSetsAndReadsBack() async throws {
    let fixture = R2Fixture()
    let envelope = try await runChannel(fixture, destination: .bus(1))

    #expect(envelope["state"] as? String == "A")
    #expect(dictionary(envelope["before"]) == json(.stereoOutput))
    #expect(dictionary(envelope["after"]) == json(.bus(1)))
    let changed = try #require(envelope["changed"] as? Bool)
    #expect(changed)
    let written = try #require(envelope["write_attempted"] as? Bool)
    #expect(written)
    #expect(envelope["strip_count_before"] as? Int == 3)
    #expect(envelope["strip_count_after"] as? Int == 3)
    #expect(envelope["bus_receivers"] as? [Int] == [1])
    // The seam fired: the bus was checked again with the popup open, and still had its receiver.
    #expect(envelope["bus_receivers_at_press"] as? [Int] == [1])
    #expect(envelope["menu_path"] as? [String] == ["Bus", "Bus 1 \u{2192} Aux 1"])
    #expect(envelope["popup_menu_state"] as? String == "closed")
    #expect(envelope["verify_source"] as? String == "ax_output_slot")
    #expect(fixture.presses == [fixture.id(fixture.outputButton), fixture.id(fixture.busOne)])
    #expect(fixture.cancelCount == 0)
    // The seam fired: the slot that was pressed is gone, so the read-back came from the new strip.
    #expect(fixture.stripsReplaced == 1)
    let pressedSlotGone = fixture.isGone(fixture.outputButton)
    #expect(pressedSlotGone)
}

/// `Stereo Output` is taken from the Output submenu. The root's checked entry echoes the current
/// output (here the pair), so once the output is not Stereo Output the root has none. Kills M05:
/// looking for `Stereo Output` at the root, which refuses destination_not_offered (the defect the
/// first live run hit in ko and de); and M04: parsing pairs with R1's physical prefix, which reads
/// no `Ausgang 3-4`.
@Test("a physical pair sets and Stereo Output restores, by parent, in en, ko and de",
      arguments: [R2PopupLanguage.en, .ko, .de])
func outputAssignmentPhysicalSetsAndRestores(_ language: R2PopupLanguage) async throws {
    let set = R2Fixture(.init(language: language))
    let setEnvelope = try await runChannel(set, destination: .physical(3, 4))
    #expect(setEnvelope["state"] as? String == "A")
    #expect(dictionary(setEnvelope["after"]) == json(.physical(3, 4)))
    #expect(setEnvelope["menu_path"] as? [String] == [language.outputSubmenu, language.pair34])
    #expect(set.presses.last == set.id(set.pair34))

    let restore = R2Fixture(.init(language: language, current: .label(language.pair34)))
    let restoreEnvelope = try await runChannel(restore, destination: .stereoOutput, expected: .physical(3, 4))
    #expect(restoreEnvelope["state"] as? String == "A")
    #expect(dictionary(restoreEnvelope["before"]) == json(.physical(3, 4)))
    #expect(dictionary(restoreEnvelope["after"]) == json(.stereoOutput))
    #expect(restoreEnvelope["menu_path"] as? [String] == [language.outputSubmenu, language.stereoOutput])
    #expect(restore.presses.last == restore.id(restore.submenuStereoOutput))
    #expect(!restore.presses.contains(restore.id(restore.rootEcho)))
}

/// Kills M06: dropping the equal-already check, which opens the popup and presses anyway.
@Test("a destination already in place is State A changed:false with nothing pressed")
func outputAssignmentNoOpPressesNothing() async throws {
    let fixture = R2Fixture(.init(current: .bus(1)))
    let envelope = try await runChannel(fixture, destination: .bus(1), expected: .bus(1))

    #expect(envelope["state"] as? String == "A")
    let changed = try #require(envelope["changed"] as? Bool)
    #expect(!changed)
    let written = try #require(envelope["write_attempted"] as? Bool)
    #expect(!written)
    #expect(fixture.presses.isEmpty)
}

// MARK: - Refusals before any press

@Test("an unavailable Mixer terminates without asking a person to reveal it or retry")
func outputAssignmentTerminatesWhenMixerIsUnavailable() async throws {
    let fixture = R2Fixture(.init(mixerVisible: false))
    let envelope = try await runChannel(fixture, destination: .bus(1))

    #expect(envelope["state"] as? String == "C")
    #expect(envelope["error"] as? String == "element_not_found")
    #expect(!(try #require(envelope["write_attempted"] as? Bool)))
    #expect(try #require(envelope["terminal"] as? Bool))
    #expect(envelope["terminal_scope"] as? String == "mcp_request_only")
    #expect(!(try #require(envelope["safe_to_retry"] as? Bool)))
    #expect(try #require(envelope["automatic_precondition_attempts_exhausted"] as? Bool))
    #expect(!(try #require(envelope["human_intervention_required"] as? Bool)))
    #expect(envelope["human_intervention_requests"] as? Int == 0)
    #expect(envelope["human_dependent_transitions"] as? Int == 0)
    let hint = try #require(envelope["hint"] as? String)
    for forbiddenRequest in ["show", "open", "click", "manually", "retry"] {
        #expect(!hint.localizedCaseInsensitiveContains(forbiddenRequest))
    }
    #expect(fixture.presses.isEmpty)
    #expect(fixture.cancelCount == 0)
}

@Test("an out-of-range Mixer index terminates without asking for another target")
func outputAssignmentTerminatesWhenMixerIndexIsOutOfRange() async throws {
    let fixture = R2Fixture()
    let envelope = try await runChannel(fixture, destination: .bus(1), index: 99)

    #expect(envelope["state"] as? String == "C")
    #expect(envelope["error"] as? String == "element_not_found")
    #expect(!(try #require(envelope["write_attempted"] as? Bool)))
    #expect(try #require(envelope["terminal"] as? Bool))
    #expect(envelope["terminal_scope"] as? String == "mcp_request_only")
    #expect(!(try #require(envelope["safe_to_retry"] as? Bool)))
    #expect(try #require(envelope["automatic_precondition_attempts_exhausted"] as? Bool))
    #expect(!(try #require(envelope["human_intervention_required"] as? Bool)))
    #expect(envelope["human_intervention_requests"] as? Int == 0)
    #expect(envelope["human_dependent_transitions"] as? Int == 0)
    let hint = try #require(envelope["hint"] as? String)
    #expect(!hint.localizedCaseInsensitiveContains("retry"))
    #expect(fixture.presses.isEmpty)
    #expect(fixture.cancelCount == 0)
}

private func expectTerminalMixerReadFailure(_ failingRead: R2Fixture.FailingRead) async throws {
    let fixture = R2Fixture(.init(failingRead: failingRead))
    let envelope = try await runChannel(fixture, destination: .bus(1))

    #expect(envelope["state"] as? String == "C")
    #expect(envelope["error"] as? String == "element_not_found")
    #expect(!(try #require(envelope["write_attempted"] as? Bool)))
    #expect(try #require(envelope["terminal"] as? Bool))
    #expect(envelope["terminal_scope"] as? String == "mcp_request_only")
    #expect(!(try #require(envelope["safe_to_retry"] as? Bool)))
    #expect(try #require(envelope["automatic_precondition_attempts_exhausted"] as? Bool))
    #expect(!(try #require(envelope["human_intervention_required"] as? Bool)))
    #expect(envelope["human_intervention_requests"] as? Int == 0)
    #expect(envelope["human_dependent_transitions"] as? Int == 0)
    switch failingRead {
    case .mixerChildren:
        #expect(try #require(envelope["mixer_children_unread"] as? Bool))
    case .sourceStripRole:
        #expect(envelope["unreadable_mixer_children"] as? Int == 1)
    default:
        Issue.record("unexpected Mixer failure fixture")
    }
    let hint = try #require(envelope["hint"] as? String)
    for forbiddenRequest in ["show", "open", "click", "manually", "retry"] {
        #expect(!hint.localizedCaseInsensitiveContains(forbiddenRequest))
    }
    #expect(fixture.presses.isEmpty)
    #expect(fixture.cancelCount == 0)
}

@Test("unreadable Mixer children terminate without a human continuation")
func outputAssignmentTerminatesWhenMixerChildrenAreUnreadable() async throws {
    try await expectTerminalMixerReadFailure(.mixerChildren)
}

@Test("a Mixer child with an unreadable role terminates without a human continuation")
func outputAssignmentTerminatesWhenMixerChildRoleIsUnreadable() async throws {
    try await expectTerminalMixerReadFailure(.sourceStripRole)
}

/// Kills M07: reading an unreadable current output as "not equal" and pressing anyway.
@Test("an unreadable current output refuses, nothing pressed")
func outputAssignmentRefusesAnUnreadableCurrentOutput() async throws {
    let fixture = R2Fixture(.init(current: .blank))
    let envelope = try await runChannel(fixture, destination: .bus(1))

    #expect(envelope["state"] as? String == "C")
    #expect(envelope["error"] as? String == "readback_unavailable")
    let written = try #require(envelope["write_attempted"] as? Bool)
    #expect(!written)
    #expect(try #require(envelope["terminal"] as? Bool))
    #expect(envelope["terminal_scope"] as? String == "mcp_request_only")
    #expect(!(try #require(envelope["safe_to_retry"] as? Bool)))
    #expect(try #require(envelope["automatic_precondition_attempts_exhausted"] as? Bool))
    #expect(!(try #require(envelope["human_intervention_required"] as? Bool)))
    #expect(envelope["human_intervention_requests"] as? Int == 0)
    #expect(envelope["human_dependent_transitions"] as? Int == 0)
    #expect(fixture.presses.isEmpty)
}

/// Kills M07: an unclassifiable label read as "not equal" and pressed past.
@Test("a current output this cannot classify refuses, nothing pressed")
func outputAssignmentRefusesAnUnclassifiableCurrentOutput() async throws {
    let fixture = R2Fixture(.init(current: .label("Surround")))
    let envelope = try await runChannel(fixture, destination: .bus(1))

    #expect(envelope["state"] as? String == "C")
    #expect(envelope["error"] as? String == "readback_unavailable")
    #expect(envelope["observed_label"] as? String == "Surround")
    #expect(!(try #require(envelope["write_attempted"] as? Bool)))
    #expect(try #require(envelope["terminal"] as? Bool))
    #expect(envelope["terminal_scope"] as? String == "mcp_request_only")
    #expect(!(try #require(envelope["safe_to_retry"] as? Bool)))
    #expect(try #require(envelope["automatic_precondition_attempts_exhausted"] as? Bool))
    #expect(!(try #require(envelope["human_intervention_required"] as? Bool)))
    #expect(envelope["human_intervention_requests"] as? Int == 0)
    #expect(envelope["human_dependent_transitions"] as? Int == 0)
    #expect(fixture.presses.isEmpty)
}

/// Kills M08: ignoring `expected_current`.
@Test("expected_current that differs from the observed output refuses, nothing pressed")
func outputAssignmentRefusesAStaleExpectation() async throws {
    let fixture = R2Fixture()
    let envelope = try await runChannel(fixture, destination: .bus(1), expected: .physical(3, 4))

    #expect(envelope["state"] as? String == "C")
    #expect(envelope["error"] as? String == "stale_snapshot")
    #expect(dictionary(envelope["before"]) == json(.stereoOutput))
    #expect(dictionary(envelope["expected_current"]) == json(.physical(3, 4)))
    #expect(try #require(envelope["terminal"] as? Bool))
    #expect(envelope["terminal_scope"] as? String == "mcp_request_only")
    #expect(!(try #require(envelope["safe_to_retry"] as? Bool)))
    #expect(try #require(envelope["automatic_precondition_attempts_exhausted"] as? Bool))
    #expect(!(try #require(envelope["human_intervention_required"] as? Bool)))
    #expect(envelope["human_intervention_requests"] as? Int == 0)
    #expect(envelope["human_dependent_transitions"] as? Int == 0)
    let hint = try #require(envelope["hint"] as? String)
    #expect(!hint.localizedCaseInsensitiveContains("re-read"))
    #expect(!hint.localizedCaseInsensitiveContains("retry"))
    #expect(fixture.presses.isEmpty)
}

@Test("a pre-existing popup terminates without a person, press, or cleanup")
func outputAssignmentTerminatesOnAForeignPopup() async throws {
    let fixture = R2Fixture(.init(preexistingPopupOpen: true))
    let envelope = try await runChannel(fixture, destination: .bus(1))

    #expect(envelope["state"] as? String == "C")
    #expect(envelope["error"] as? String == "unsupported_state")
    #expect(envelope["open_popup_menu_windows"] as? Int == 1)
    #expect(try #require(envelope["terminal"] as? Bool))
    #expect(envelope["terminal_scope"] as? String == "mcp_request_only")
    #expect(!(try #require(envelope["human_intervention_required"] as? Bool)))
    #expect(envelope["human_intervention_requests"] as? Int == 0)
    #expect(envelope["human_dependent_transitions"] as? Int == 0)
    #expect(!(try #require(envelope["safe_to_retry"] as? Bool)))
    #expect(try #require(envelope["automatic_precondition_attempts_exhausted"] as? Bool))
    let hint = try #require(envelope["hint"] as? String)
    #expect(hint.localizedCaseInsensitiveContains("observed at the pre-write popup guard"))
    for unsupportedTemporalClaim in ["already open before this request", "pre-existing", "predates"] {
        #expect(!hint.localizedCaseInsensitiveContains(unsupportedTemporalClaim))
    }
    #expect(!hint.localizedCaseInsensitiveContains("close it"))
    #expect(!hint.localizedCaseInsensitiveContains("retry"))
    #expect(fixture.presses.isEmpty)
    #expect(fixture.cancelCount == 0)
}

/// Kills M09: dropping the receiver check. The press then lands on a bus nothing receives, the
/// fixture adds an aux as Logic does, and the reply is a side effect instead of a clean refusal.
@Test("a bus no other strip receives refuses bus_has_no_receiver, nothing pressed")
func outputAssignmentRefusesABusWithoutReceiver() async throws {
    let fixture = R2Fixture()
    let envelope = try await runChannel(fixture, destination: .bus(2))

    #expect(envelope["state"] as? String == "C")
    #expect(envelope["error"] as? String == "bus_has_no_receiver")
    #expect(envelope["bus"] as? Int == 2)
    // The Stereo Out strip was read whole and has no input slot. That is an answer, not a gap.
    #expect(envelope["strips_with_input_not_read"] as? [Int] == [])
    #expect(envelope["strip_count_before"] as? Int == 3)
    #expect(fixture.presses.isEmpty)
}

@Test("A replacement receiver at the same ordinal and bus cannot inherit the route")
func outputAssignmentRejectsReplacedReceiver() async throws {
    let fixture = R2Fixture(.init(auxInputWhilePopupOpen: "Bus 1", auxChange: .replaced))
    let result = try await runChannel(fixture, destination: .bus(1))
    #expect(result["error"] as? String == "stale_snapshot")
    #expect(fixture.presses == [fixture.id(fixture.outputButton)])
    #expect(fixture.cancelCount == 1)
}

enum R2ReceiverChange: String, CaseIterable, Sendable { case inPlace, replaced }

/// Kills M32: checking the bus only before the popup opens. Aux 1, Bus 1's only receiver, takes
/// another input while the popup is up, so the press would land on a bus nothing receives and the
/// fixture would add an aux, as Logic does.
@Test("a receiver reassigned while the popup is open refuses bus_has_no_receiver, nothing selected",
      arguments: R2ReceiverChange.allCases)
func outputAssignmentRechecksTheBusAtThePress(_ change: R2ReceiverChange) async throws {
    let fixture = R2Fixture(.init(auxInputWhilePopupOpen: "Input 2", auxChange: change))
    let envelope = try await runChannel(fixture, destination: .bus(1))

    #expect(envelope["state"] as? String == "C")
    #expect(envelope["error"] as? String == "bus_has_no_receiver")
    let readWithPopupOpen = try #require(envelope["read_with_popup_open"] as? Bool)
    #expect(readWithPopupOpen)
    // Before the popup opened, Aux 1 at index 1 was Bus 1's receiver.
    #expect(envelope["bus_receivers"] as? [Int] == [1])
    let written = try #require(envelope["write_attempted"] as? Bool)
    #expect(!written)
    #expect(envelope["popup_menu_state"] as? String == "dismissed")
    #expect(fixture.cancelCount == 1)
    #expect(fixture.presses == [fixture.id(fixture.outputButton)])
    #expect(fixture.strips.count == 3)
}

@Test func outputRequiresCurrentReceiverWhenInputGoesBlank() async throws {
    let fixture = R2Fixture(.init(auxInputWhilePopupOpen: ""))
    let body = try await runChannel(fixture, destination: .bus(1), byStripReference: true)
    #expect(body["error"] as? String == "routing_dependency_unknown")
    #expect(body["strips_with_input_not_read"] as? [Int] == [1])
    #expect(fixture.presses == [fixture.id(fixture.outputButton)])
    #expect(fixture.cancelCount == 1)
}

/// Kills M33: rechecking the bus without comparing the strip count. A strip added while the popup is
/// open can shift what an ordinal names, so the strips are not checked again by ordinal: it refuses.
@Test("a strip count that moved while the popup is open refuses, nothing selected")
func outputAssignmentRechecksTheStripCountAtThePress() async throws {
    let fixture = R2Fixture(.init(stripAddedWhilePopupOpen: true))
    let envelope = try await runChannel(fixture, destination: .bus(1))

    #expect(envelope["state"] as? String == "C")
    #expect(envelope["error"] as? String == "unsupported_state")
    let readWithPopupOpen = try #require(envelope["read_with_popup_open"] as? Bool)
    #expect(readWithPopupOpen)
    #expect(envelope["strip_count_at_press"] as? Int == 4)
    let written = try #require(envelope["write_attempted"] as? Bool)
    #expect(!written)
    #expect(envelope["popup_menu_state"] as? String == "dismissed")
    #expect(fixture.presses == [fixture.id(fixture.outputButton)])
}

/// #291/#967 primitive prerequisite only: a same-count source reorder/replacement must not
/// validate another strip at the original ordinal and then select the held source's popup entry.
/// The original receiver stays in place; no lifecycle allocation or post-terminal identity is
/// qualified by these synthetic opener races.
@Test("same-count source drift while the output popup opens refuses before terminal selection",
      arguments: R2SourcePopupDrift.allCases)
private func outputAssignmentRefusesSourceDriftWhilePopupOpens(_ drift: R2SourcePopupDrift) async throws {
    var options = R2Fixture.Options()
    options.sourceDriftWhilePopupOpen = drift
    let fixture = R2Fixture(options)
    let originalSource = try #require(fixture.strips.first)
    let originalReceiver = fixture.strips[1]
    let originalThird = fixture.strips[2]
    let originalOutput = try #require(fixture.outputButton)

    let envelope = try await runChannel(fixture, destination: .bus(1))

    // Establish the actual seam fired without growing the population or replacing the receiver.
    let openerStrips = try #require(fixture.stripsAtSourceOpenerDrift)
    try #require(openerStrips.count == 3)
    #expect(fixture.sourceOpenerDriftCount == 1)
    #expect(fixture.strips.count == 3)
    #expect(envelope["strip_count_before"] as? Int == 3)
    #expect(envelope["bus_receivers"] as? [Int] == [1])
    #expect(CFEqual(openerStrips[1], originalReceiver))
    #expect(!CFEqual(openerStrips[0], originalSource))
    switch drift {
    case .reordered:
        #expect(CFEqual(openerStrips[0], originalThird))
        #expect(CFEqual(openerStrips[2], originalSource))
        #expect(!fixture.isGone(originalSource))
    case .replaced:
        #expect(fixture.isGone(originalSource))
        #expect(fixture.isGone(originalOutput))
    }

    #expect(envelope["state"] as? String == "C")
    // Same-count binding drift belongs to the adapter's existing unsupported-state refusal.
    #expect(envelope["error"] as? String == "unsupported_state")
    let written = try #require(envelope["write_attempted"] as? Bool)
    #expect(!written)
    #expect(envelope["popup_menu_state"] as? String == "dismissed")
    #expect(fixture.cancelCount == 1)
    #expect(fixture.presses == [fixture.id(originalOutput)])
    #expect(fixture.presses.filter { $0 == fixture.id(fixture.busOne) }.isEmpty)
    // Opener drift must not be counted as the legitimate replacement after a selected entry.
    #expect(fixture.stripsReplaced == 0)
}

@Test("An unread peer never authorizes a positional readback after a selection change")
func unreadPeerRequiresOriginalSelectionAfterRedraw() async throws {
    let fixture = R2Fixture(.init(changeSelectionAfterOutput: true, failingRead: .thirdStripChildren))
    let body = try await runChannel(fixture, destination: .bus(1), byStripReference: true)
    #expect(body["state"] as? String == "B")
    #expect(body["inverse"] == nil)
    #expect(fixture.presses == [fixture.id(fixture.outputButton), fixture.id(fixture.busOne)])
}

@Test("A selected child cannot replace a failed Arrange track binding")
func unreadTrackBindingRefusesBeforeOpeningOutput() async throws {
    let fixture = R2Fixture(.init(failingRead: .thirdStripChildren))
    let body = try await runChannel(fixture, destination: .bus(1))
    #expect(body["state"] as? String == "C")
    #expect(body["error"] as? String == "element_not_found")
    #expect(fixture.presses.isEmpty)
}

@Test("A proven track can route with an unread peer input")
func unreadPeerInputAllowsTrackOutput() async throws {
    let fixture = R2Fixture(.init(thirdInput: ""))
    let body = try await runChannel(fixture, destination: .bus(1))
    #expect(body["state"] as? String == "A", "\(body)")
    #expect(body["strips_with_input_not_read"] as? [Int] == [2])
    #expect(body["dependency_check"] as? String == "unverified")
    #expect(fixture.presses == [fixture.id(fixture.outputButton), fixture.id(fixture.busOne)])
}

@Test("Selection corroborates a redrawn physical strip only after a bound write")
func unreadPeerAllowsPhysicalOutputReadback() async throws {
    let fixture = R2Fixture(.init(failingRead: .thirdStripChildren))
    let body = try await runChannel(fixture, destination: .bus(1), byStripReference: true)
    #expect(body["state"] as? String == "A", "\(body)")
    #expect(body["source_renewal"] as? String == "original_selected_header_and_mixer_child")
    #expect((body["inverse"] as? [String: Any])?["command"] as? String == "set_output_verified")
    #expect(body["dependency_check"] as? String == "unverified")
    #expect(fixture.presses == [fixture.id(fixture.outputButton), fixture.id(fixture.busOne)])
}

@Test("A strip that Logic drew again after the change keeps its inverse, and the inverse goes back")
func redrawnStripKeepsItsInverse() async throws {
    let fixture = R2Fixture(.init())
    let body = try await runChannel(fixture, destination: .bus(1), byStripReference: true)
    #expect(fixture.stripsReplaced > 0)
    #expect(body["state"] as? String == "A", "\(body)")
    #expect(body["source_renewal"] as? String == "unique_strip_name_and_position", "\(body)")
    let inverse = try #require(body["inverse"] as? [String: Any], "\(body)")
    #expect(inverse["command"] as? String == "set_output_verified")
    #expect((inverse["params"] as? [String: Any])?["inverse_id"] as? String != nil)
}

/// An inspection between a change and its undo draws every strip again (13.0.1, 12-28): the undo was refused.
@Test("The inverse follows a strip drawn again at its place, and no other", arguments: ["redrawn", "moved", "neighbour"])
func inverseFollowsARedraw(_ change: String) async throws {
    let fixture = R2Fixture(.init())
    let body = try await runChannel(fixture, destination: .bus(1), byStripReference: true)
    let params = try #require((body["inverse"] as? [String: Any])?["params"] as? [String: Any], "\(body)")
    let token = try #require(params["inverse_id"] as? String)
    fixture.redrawSource(moved: change == "moved")
    let place = ["redrawn": 0, "moved": 2, "neighbour": 1][change]!
    let owner = AXMixerStripBinding.Binding(window: fixture.window, mixer: fixture.mixer, strip: fixture.strips[place],
                                            document: "file:///tmp/R2.logicx")
    let permitted = AccessibilityChannel.RoutingInverse.permits(
        ["inverse_id": token, "expected_current": "bus:1", "destination": "stereo_output"],
        command: "set_output_verified", owner: owner, runtime: fixture.runtime.ax)
    #expect(change == "redrawn" ? permitted : !permitted)
}

@Test func unreadReceiverMayReturnToInputBus() async throws {
    var options = R2Fixture.Options()
    options.sourceInput = "Bus 1"
    options.auxInput = "Bus 2"
    options.thirdInput = ""
    options.thirdOutput = "Bus 1"
    let f = R2Fixture(options)
    let body = try await runChannel(f, destination: .bus(2), byStripReference: true)
    #expect(body["error"] as? String == "routing_dependency_unknown")
    #expect(f.presses.isEmpty)
}

@Test("One receiver cannot establish fanout when a peer input is unreadable")
func outputAssignmentReportsIncompleteFanout() async throws {
    let fixture = R2Fixture(.init(failingRead: .thirdStripChildren))
    let body = try await runChannel(fixture, destination: .bus(1), byStripReference: true)
    #expect(body["state"] as? String == "A")
    #expect(body["dependency_check"] as? String == "unverified")
    #expect(body["strips_with_input_not_read"] as? [Int] == [2])
    #expect(fixture.presses == [fixture.id(fixture.outputButton), fixture.id(fixture.busOne)])
}

@Test("a strip whose input did not read is listed beside bus_has_no_receiver, never counted")
func outputAssignmentListsAnUnreadInputBesideTheRefusal() async throws {
    var options = R2Fixture.Options()
    options.failingRead = .thirdStripChildren
    let fixture = R2Fixture(options)
    let envelope = try await runChannel(fixture, destination: .bus(2), byStripReference: true)

    #expect(envelope["error"] as? String == "bus_has_no_receiver")
    #expect(envelope["strips_with_input_not_read"] as? [Int] == [2])
    #expect(fixture.presses.isEmpty)
}

/// R2-01: after No Output was selected, pressing the slot opened no menu (three presses, and again
/// at 0, 5, 15 and 30 seconds), so this command could not set the strip back.
@Test("no_output is refused as a destination, nothing pressed")
func outputAssignmentRefusesNoOutputAsADestination() async throws {
    let fixture = R2Fixture()
    let envelope = try await runChannel(fixture, destination: .noOutput)

    #expect(envelope["state"] as? String == "C")
    #expect(envelope["error"] as? String == "invalid_params")
    #expect(fixture.presses.isEmpty)
}

@Test("a strip already at No Output refuses unsupported_state, nothing pressed")
func outputAssignmentRefusesAStripAtNoOutput() async throws {
    var options = R2Fixture.Options()
    options.current = .label(R2PopupLanguage.en.noOutput)
    let fixture = R2Fixture(options)
    let envelope = try await runChannel(fixture, destination: .stereoOutput)

    #expect(envelope["state"] as? String == "C")
    #expect(envelope["error"] as? String == "unsupported_state")
    #expect(fixture.presses.isEmpty)
}

/// R2-02, the reviewer's topology: strip 0 receives Bus 1 and outputs Stereo Output, the aux
/// receives Bus 2 and outputs Bus 1. Both buses have a receiver, and strip 0 to Bus 2 would close
/// strip 0 → aux → strip 0.
@Test("an assignment that closes a loop through a receiver refuses routing_cycle, nothing pressed", arguments: [false, true])
func outputAssignmentRefusesALoop(unreadPeer: Bool) async throws {
    var options = R2Fixture.Options()
    if unreadPeer { options.thirdInput = "" }
    options.sourceInput = R2PopupLanguage.en.bus(1)
    options.auxInput = R2PopupLanguage.en.bus(2)
    options.auxOutput = R2PopupLanguage.en.bus(1)
    let fixture = R2Fixture(options)
    let envelope = try await runChannel(fixture, destination: .bus(2))

    #expect(envelope["state"] as? String == "C")
    #expect(envelope["error"] as? String == "routing_cycle")
    #expect(envelope["input_bus"] as? Int == 1)
    #expect(fixture.presses.isEmpty)
}

/// Strip 0 is the only reader of Bus 1 and is sent to Bus 1. No other strip receives that bus,
/// but the reason to refuse is the loop, not a missing receiver.
@Test("a strip sent to the bus it alone reads refuses routing_cycle, not bus_has_no_receiver")
func outputAssignmentRefusesASelfLoop() async throws {
    var options = R2Fixture.Options()
    options.sourceInput = R2PopupLanguage.en.bus(1)
    options.auxInput = R2PopupLanguage.en.bus(2)
    let fixture = R2Fixture(options)
    let envelope = try await runChannel(fixture, destination: .bus(1))

    #expect(envelope["state"] as? String == "C")
    #expect(envelope["error"] as? String == "routing_cycle")
    #expect(envelope["input_bus"] as? Int == 1)
    #expect(fixture.presses.isEmpty)
}

/// The same strip fed by Bus 1, sent to Bus 2 whose receiver goes on to Bus 3 with an empty send:
/// a chain that never reaches Bus 1 is not a loop.
@Test("a chain that does not reach the strip's input bus is not a loop, and the assignment lands")
func outputAssignmentAllowsAChainThatDoesNotLoop() async throws {
    var options = R2Fixture.Options()
    options.sourceInput = R2PopupLanguage.en.bus(1)
    options.auxInput = R2PopupLanguage.en.bus(2)
    options.auxOutput = R2PopupLanguage.en.bus(3)
    options.auxSend = .empty
    let fixture = R2Fixture(options)
    let envelope = try await runChannel(fixture, destination: .bus(2))

    #expect(envelope["state"] as? String == "A")
    #expect(envelope["after"] as? NSDictionary == json(.bus(2)))
    #expect(envelope["bus_receivers"] as? [Int] == [1])
}

@Test func blankSourceInputCannotExcludeSendReturn() async throws {
    let fixture = R2Fixture(.init(sourceInput: "", auxInput: "Bus 2", auxSend: .occupied))
    let body = try await runChannel(fixture, destination: .bus(2), byStripReference: true)
    #expect(body["state"] as? String == "C")
    #expect(body["error"] as? String == "routing_dependency_unknown")
    #expect(body["dependency_strip"] as? Int == 0)
    #expect(body["dependency_unread"] as? String == "input")
    #expect(fixture.presses.isEmpty)
}

@Test(arguments: ["Bus 1 → Return", "Bus 3 → Other", "Stereo Output", "unread"])
func outputFollowsReachableSend(_ display: String) async throws {
    // A blank third input independently refuses incomplete fanout (unreadReceiverMayReturnToInputBus).
    let fixture = R2Fixture(.init(sourceInput: "Bus 1", auxInput: "Bus 2", auxSend: .occupied))
    let b = fixture.b, receiver = fixture.strips[1]
    let group = b.element(8292111), bypass = b.element(8292112), list = b.element(8292113)
    b.setRole(group, kAXGroupRole as String)
    b.setAttribute(group, kAXDescriptionAttribute as String, display)
    b.setRole(bypass, kAXCheckBoxRole as String)
    b.setAttribute(bypass, kAXValueAttribute as String, 0)
    b.setRole(list, kAXButtonRole as String)
    b.setAttribute(list, kAXDescriptionAttribute as String, "list")
    b.setChildren(list, [])
    b.setChildren(bypass, [])
    b.setChildren(group, [bypass, list])
    var controls = b.makeAXRuntime().children(receiver)
    controls.insert(group, at: 2) // Input, empty Send anchor, assigned group, level.
    b.setChildren(receiver, controls)
    let body = try await runChannel(fixture, destination: .bus(2), byStripReference: true)
    if display == "Bus 1 → Return" || display == "unread" {
        #expect(body["error"] as? String == (display == "unread" ? "routing_dependency_unknown" : "routing_cycle"))
        #expect(fixture.presses.isEmpty)
    } else {
        #expect(body["state"] as? String == "A")
        #expect(dictionary(body["after"]) == json(.bus(2)))
    }
}

enum R2Dependency: String, CaseIterable, Sendable { case ownInput, otherInput, receiverOutput, occupiedSend }

@Test("Unread dependencies are reported while an unread source control still blocks the press",
      arguments: R2Dependency.allCases)
func outputAssignmentReportsAnUnfollowableDependency(_ dependency: R2Dependency) async throws {
    var options = R2Fixture.Options()
    options.sourceInput = R2PopupLanguage.en.bus(1)
    options.auxInput = R2PopupLanguage.en.bus(2)
    let strip: Int
    let part: String
    switch dependency {
    case .ownInput: options.failingRead = .sourceInputRole; (strip, part) = (0, "input")
    case .otherInput: options.failingRead = .thirdStripChildren; (strip, part) = (2, "input")
    case .receiverOutput: options.auxOutput = ""; (strip, part) = (1, "output")
    case .occupiedSend: options.auxSend = .occupied; (strip, part) = (1, "send")
    }
    let fixture = R2Fixture(options)
    let envelope = try await runChannel(fixture, destination: .bus(2), byStripReference: true)

    if dependency == .ownInput {
        #expect(envelope["state"] as? String == "C")
        #expect(fixture.presses.isEmpty)
        // The unread role could itself be another output control. Output uniqueness therefore
        // fails before the later dependency traversal can identify this as an input failure.
        #expect(envelope["error"] as? String == "readback_unavailable")
        #expect(envelope["dependency_strip"] == nil)
        #expect(envelope["dependency_unread"] == nil)
    } else {
        // A2: “refuse where v3.23.0 refused (a reachable return path that cannot be excluded)”
        #expect(envelope["state"] as? String == "C")
        #expect(envelope["error"] as? String == "routing_dependency_unknown")
        #expect(envelope["dependency_strip"] as? Int == strip)
        #expect(envelope["dependency_unread"] as? String == part)
        #expect(fixture.presses.isEmpty)

    }
}

enum R2Transport: String, CaseIterable, Sendable { case playing, recording, unreadable }

/// Kills M10: ignoring a running transport; and M11: reading an unread transport as stopped.
@Test("a running or unreadable transport refuses, nothing pressed", arguments: R2Transport.allCases)
func outputAssignmentRefusesUnlessStopped(_ transport: R2Transport) async throws {
    var options = R2Fixture.Options()
    switch transport {
    case .playing: options.play = true
    case .recording: options.play = true; options.record = true
    case .unreadable: options.record = nil
    }
    let fixture = R2Fixture(options)
    let envelope = try await runChannel(fixture, destination: .physical(3, 4))

    #expect(envelope["state"] as? String == "C")
    switch transport {
    case .playing, .recording:
        #expect(envelope["error"] as? String == "unsupported_state")
        #expect(envelope["transport"] as? String == transport.rawValue)
        #expect(try #require(envelope["terminal"] as? Bool))
        #expect(envelope["terminal_scope"] as? String == "mcp_request_only")
        #expect(!(try #require(envelope["safe_to_retry"] as? Bool)))
        #expect(try #require(envelope["automatic_precondition_attempts_exhausted"] as? Bool))
        #expect(!(try #require(envelope["human_intervention_required"] as? Bool)))
        #expect(envelope["human_intervention_requests"] as? Int == 0)
        #expect(envelope["human_dependent_transitions"] as? Int == 0)
        let hint = try #require(envelope["hint"] as? String)
        #expect(!hint.localizedCaseInsensitiveContains("stop it"))
        #expect(!hint.localizedCaseInsensitiveContains("retry"))
    case .unreadable:
        #expect(envelope["error"] as? String == "transport_state_unknown")
        #expect(try #require(envelope["terminal"] as? Bool))
        #expect(envelope["terminal_scope"] as? String == "mcp_request_only")
        #expect(!(try #require(envelope["safe_to_retry"] as? Bool)))
        #expect(try #require(envelope["automatic_precondition_attempts_exhausted"] as? Bool))
        #expect(!(try #require(envelope["human_intervention_required"] as? Bool)))
        #expect(envelope["human_intervention_requests"] as? Int == 0)
        #expect(envelope["human_dependent_transitions"] as? Int == 0)
        let hint = try #require(envelope["hint"] as? String)
        #expect(!hint.localizedCaseInsensitiveContains("retry"))
    }
    #expect(fixture.presses.isEmpty)
}

// MARK: - Refusals with the popup open

/// Kills M12: matching any pair the Output submenu lists instead of the requested ports.
@Test("ports the popup does not offer refuse with what it does offer, nothing selected")
func outputAssignmentRefusesMissingPorts() async throws {
    let fixture = R2Fixture()
    let envelope = try await runChannel(fixture, destination: .physical(5, 6))

    #expect(envelope["state"] as? String == "C")
    #expect(envelope["error"] as? String == "element_not_found")
    #expect(envelope["menu_failure"] as? String == "destination_not_offered")
    #expect(envelope["offered"] as? [String] == ["physical:3-4"])
    let written = try #require(envelope["write_attempted"] as? Bool)
    #expect(!written)
    #expect(fixture.presses == [fixture.id(fixture.outputButton)])
    #expect(envelope["popup_menu_state"] as? String == "dismissed")
}

enum R2Repeat: String, CaseIterable, Sendable { case stereoOutput, busOne }

/// Kills M13: first match. Two entries with the same meaning under the same parent cannot be
/// told apart, and pressing either would be a guess.
@Test("a title repeated under one parent refuses, nothing selected", arguments: R2Repeat.allCases)
func outputAssignmentRefusesARepeatedTitle(_ repeated: R2Repeat) async throws {
    var options = R2Fixture.Options()
    let destination: OutputAssignment
    switch repeated {
    case .stereoOutput:
        options.duplicateSubmenuStereoOutput = true
        options.current = .label("Output 3-4")
        destination = .stereoOutput
    case .busOne:
        options.duplicateBusOne = true
        destination = .bus(1)
    }
    let fixture = R2Fixture(options)
    let envelope = try await runChannel(fixture, destination: destination)

    #expect(envelope["state"] as? String == "C")
    #expect(envelope["error"] as? String == "ambiguous_target_name")
    #expect(envelope["menu_failure"] as? String == "destination_title_repeated")
    #expect(envelope["matching_entries"] as? Int == 2)
    #expect(fixture.presses == [fixture.id(fixture.outputButton)])
}

enum R2MenuRead: String, CaseIterable, Sendable { case secondTitle, nestedSubmenu }

/// R2-03: an entry whose title or submenu did not read could be the second of two, so passing it
/// over would make the other look unique. The Bus submenu was not read whole; nothing is selected.
@Test("a menu entry whose title or submenu did not read refuses menu_not_read, nothing selected",
      arguments: R2MenuRead.allCases)
func outputAssignmentRefusesAMenuNotReadWhole(_ read: R2MenuRead) async throws {
    var options = R2Fixture.Options()
    switch read {
    case .secondTitle:
        options.duplicateBusOne = true
        options.failingRead = .secondBusOneTitle
    case .nestedSubmenu:
        options.failingRead = .nestedBusItemChildren
    }
    let fixture = R2Fixture(options)
    let envelope = try await runChannel(fixture, destination: .bus(1))

    #expect(envelope["state"] as? String == "C")
    #expect(envelope["error"] as? String == "element_not_found")
    #expect(envelope["menu_failure"] as? String == "menu_not_read")
    #expect(envelope["menu_path"] as? [String] == [options.language.busSubmenu])
    #expect(fixture.presses == [fixture.id(fixture.outputButton)])
}

/// Reads `attribute` through the production status seam and returns the AX status it answered, or
/// nil when it read. Proves a fixture reaches the status path, not the builder's success-and-nil.
private func r2AnsweredStatus(
    _ fixture: R2Fixture, _ element: AXUIElement, _ attribute: String
) -> Int32? {
    let read: Result<String?, AXHelpers.AXStatusError> =
        AXHelpers.getAttributeResult(element, attribute, runtime: fixture.runtime.ax)
    guard case let .failure(error) = read else { return nil }
    return error.raw
}

enum R2AnsweredItemRead: String, CaseIterable, Sendable {
    case titleNoValue, titleAttributeUnsupported, roleNoValue, roleAttributeUnsupported
}

/// #1062 review R2-03: an entry whose title or role ANSWERS "none" (-25212, -25205) has no
/// identity that was read, so it could be the second of two `Bus 1` entries. Passing it over would
/// make the first look unique and pressable. The Bus submenu is not read whole; nothing is selected.
@Test("a menu entry whose title or role answers none refuses menu_not_read, nothing selected",
      arguments: R2AnsweredItemRead.allCases)
func outputAssignmentRefusesAnEntryWhoseIdentityAnswersNone(_ read: R2AnsweredItemRead) async throws {
    var options = R2Fixture.Options()
    options.duplicateBusOne = true
    let status: AXHelpers.AXStatusError
    let attribute: String
    switch read {
    case .titleNoValue: (status, attribute) = (r2NoValue, kAXTitleAttribute as String)
    case .titleAttributeUnsupported: (status, attribute) = (r2AttributeUnsupported, kAXTitleAttribute as String)
    case .roleNoValue: (status, attribute) = (r2NoValue, kAXRoleAttribute as String)
    case .roleAttributeUnsupported: (status, attribute) = (r2AttributeUnsupported, kAXRoleAttribute as String)
    }
    options.answeringRead = attribute == (kAXTitleAttribute as String)
        ? .secondBusOneTitle(status) : .secondBusOneRole(status)
    let fixture = R2Fixture(options)
    let second = try #require(fixture.secondBusOne)
    // The seam fired: the entry answers the injected status, not the builder's success-and-nil.
    let answered = try #require(r2AnsweredStatus(fixture, second, attribute))
    #expect(answered == status.raw)

    let envelope = try await runChannel(fixture, destination: .bus(1))

    #expect(envelope["state"] as? String == "C")
    #expect(envelope["error"] as? String == "element_not_found")
    #expect(envelope["menu_failure"] as? String == "menu_not_read")
    #expect(envelope["menu_path"] as? [String] == [options.language.busSubmenu])
    #expect(fixture.presses == [fixture.id(fixture.outputButton)])
}

/// Positive control for R2-03, the shape measured on Logic 12.3 ko (2026-09-29): the root's first
/// entry answers -25212 for its title and holds one AXTextField, the popup's search field. It is
/// passed over, and a unique `Bus 1` entry is still pressed.
@Test("an untitled root entry holding only the search field is passed over, and the bus entry is pressed")
func outputAssignmentPassesOverTheSearchFieldEntry() async throws {
    var options = R2Fixture.Options()
    options.untitledRootItem = .searchField
    let fixture = R2Fixture(options)
    let entry = try #require(fixture.untitledRootEntry)
    let answered = try #require(r2AnsweredStatus(fixture, entry, kAXTitleAttribute as String))
    #expect(answered == r2NoValue.raw)

    let envelope = try await runChannel(fixture, destination: .bus(1))

    #expect(envelope["state"] as? String == "A")
    #expect(dictionary(envelope["after"]) == json(.bus(1)))
    #expect(fixture.presses == [fixture.id(fixture.outputButton), fixture.id(fixture.busOne)])
}

/// An untitled entry that also holds a submenu is not the search field: it could be an entry, so
/// the root is not read whole and nothing is selected.
@Test("an untitled root entry that holds a submenu refuses menu_not_read, nothing selected")
func outputAssignmentRefusesAnUntitledEntryWithASubmenu() async throws {
    var options = R2Fixture.Options()
    options.untitledRootItem = .withSubmenu
    let fixture = R2Fixture(options)
    let entry = try #require(fixture.untitledRootEntry)
    let answered = try #require(r2AnsweredStatus(fixture, entry, kAXTitleAttribute as String))
    #expect(answered == r2NoValue.raw)

    let envelope = try await runChannel(fixture, destination: .bus(1))

    #expect(envelope["state"] as? String == "C")
    #expect(envelope["menu_failure"] as? String == "menu_not_read")
    #expect(envelope["menu_path"] as? [String] == [])
    #expect(fixture.presses == [fixture.id(fixture.outputButton)])
}

/// #1062 review R2-02, the reviewer's refusal witness: the source strip is fed by Bus 1, but its
/// input slot's help is wording the LabelSet does not know. Bus 2's receiver outputs Bus 1, so
/// Bus 2 would close a loop. Reading that strip as "no input slot" would clear the loop check and
/// press; its input is unknown instead, and the assignment is refused before anything is pressed.
@Test("an unrecognised source input naming a bus refuses before opening the output popup")
func outputAssignmentReportsAnUnrecognisedInputThatNamesABus() async throws {
    var options = R2Fixture.Options()
    options.sourceInput = R2PopupLanguage.en.bus(1)
    options.sourceInputHelp = "Source selector. Choose what this channel strip hears."
    options.auxInput = R2PopupLanguage.en.bus(2)
    options.auxOutput = R2PopupLanguage.en.bus(1)
    let fixture = R2Fixture(options)
    let envelope = try await runChannel(fixture, destination: .bus(2))

    #expect(envelope["state"] as? String == "C")
    #expect(envelope["error"] as? String == "routing_dependency_unknown")
    #expect(envelope["dependency_check"] as? String == "unverified")
    #expect(envelope["dependency_strip"] as? Int == 0)
    #expect(envelope["dependency_unread"] as? String == "input")
    let attempted = try #require(envelope["write_attempted"] as? Bool)
    #expect(!attempted)
    #expect(fixture.presses.isEmpty)
}

// MARK: - inputSlotReading establishes absence (#1062 review R2-02)

enum R2UnknownButton: String, CaseIterable, Sendable {
    case helpUnmatchedBusDescription, helpAbsentBusDescription, helpUnmatchedOtherDescription
    case descriptionAnswersNoValue, descriptionFailsCannotComplete
}

/// One strip: an identified output slot and send slot both described as buses (never consulted),
/// a Mute button, and one button whose help names no known slot, read as `unknown` says.
private func r2InputReadingStrip(
    unknown: R2UnknownButton?, recognisedInputAfter: String? = nil
) -> (AXUIElement, AXHelpers.Runtime) {
    let b = FakeAXRuntimeBuilder()
    var nextID = 29_130_000
    func make(_ role: String, help: String?, description: String?) -> AXUIElement {
        nextID += 1
        let element = b.element(nextID)
        b.setAttribute(element, kAXRoleAttribute as String, role)
        if let help { b.setAttribute(element, kAXHelpAttribute as String, help) }
        if let description { b.setAttribute(element, kAXDescriptionAttribute as String, description) }
        return element
    }
    let strip = make(kAXLayoutItemRole as String, help: nil, description: nil)
    var children = [
        make(kAXButtonRole as String, help: "Mute button. Mutes the channel strip.", description: "Mute"),
        make(kAXButtonRole as String, help: "Send slot. Click to choose a send destination.", description: "Bus 4"),
        make(kAXButtonRole as String, help: "Output slot. Click and hold to choose the channel strip output.",
             description: "Bus 3"),
    ]
    var failingID: Int?
    var failingStatus = r2CannotComplete
    if let unknown {
        let help: String? = unknown == .helpAbsentBusDescription ? nil : "Source selector. Choose what this strip hears."
        let description: String? = unknown == .helpUnmatchedOtherDescription ? "Library indicator" : "Bus 1"
        let button = make(kAXButtonRole as String, help: help, description: description)
        switch unknown {
        case .descriptionAnswersNoValue: (failingID, failingStatus) = (b.elementID(button), r2NoValue)
        case .descriptionFailsCannotComplete: (failingID, failingStatus) = (b.elementID(button), r2CannotComplete)
        default: break
        }
        children.append(button)
    }
    if let recognisedInputAfter {
        children.append(make(kAXButtonRole as String, help: "Input slot. Click and hold to choose the channel strip input.",
                             description: recognisedInputAfter))
    }
    b.setChildren(strip, children)
    let runtime = b.makeAXRuntime(
        attributeValueResultHandler: { [failingID, failingStatus, b] element, attribute in
            guard let failingID, attribute == kAXDescriptionAttribute as String,
                  b.elementID(element) == failingID else { return nil }
            return .failure(failingStatus)
        },
        setAttributeHandler: nil,
        performActionHandler: nil
    )
    return (strip, runtime)
}

@Test("inputSlotReading: a button whose help names no known slot decides by its description",
      arguments: R2UnknownButton.allCases)
func inputSlotReadingEstablishesAbsence(_ unknown: R2UnknownButton) throws {
    let (strip, runtime) = r2InputReadingStrip(unknown: unknown)
    let reading = AXLogicProElements.inputSlotReading(in: strip, runtime: runtime)
    switch unknown {
    case .helpUnmatchedBusDescription, .helpAbsentBusDescription, .descriptionFailsCannotComplete:
        #expect(reading == .unreadable)
    case .helpUnmatchedOtherDescription, .descriptionAnswersNoValue:
        #expect(reading == .noSlot)
    }
}

/// The control: a strip whose buttons are all identified slots or ordinary controls reads
/// `.noSlot`, although its output and send slots are described as buses.
@Test("inputSlotReading: identified slots and ordinary buttons still read noSlot")
func inputSlotReadingNoSlotWithOnlyIdentifiedButtons() throws {
    let (strip, runtime) = r2InputReadingStrip(unknown: nil)
    #expect(AXLogicProElements.inputSlotReading(in: strip, runtime: runtime) == .noSlot)
}

/// An unidentified bus button may be another input. A recognised slot cannot make the
/// existing output writer's loop precheck treat that competing possibility as a known route.
@Test("inputSlotReading: an unidentified bus button remains unknown beside a recognised slot")
func inputSlotReadingRecognisedSlotStillDecides() throws {
    let (strip, runtime) = r2InputReadingStrip(unknown: .helpUnmatchedBusDescription, recognisedInputAfter: "Bus 2")
    #expect(AXLogicProElements.inputSlotReading(in: strip, runtime: runtime) == .unreadable)
}

/// Kills M14: skipping the cleanup when no menu appears under the Mixer. The press still put a
/// popup-level window up, which would stay open and wedge Logic's AppleEvents.
@Test("a slot press whose popup is not under the Mixer refuses, and the popup is dismissed")
func outputAssignmentRefusesWhenNoPopupOpens() async throws {
    let fixture = R2Fixture(.init(menuAppearsUnderMixer: false))
    let envelope = try await runChannel(fixture, destination: .bus(1))

    #expect(envelope["state"] as? String == "C")
    #expect(envelope["menu_failure"] as? String == "popup_not_opened")
    let written = try #require(envelope["write_attempted"] as? Bool)
    #expect(!written)
    #expect(envelope["popup_menu_state"] as? String == "dismissed")
    #expect(fixture.cancelCount == 1)
    #expect(fixture.presses == [fixture.id(fixture.outputButton)])
}

@Test("unknown output-popup cleanup terminates without requesting a person")
func outputPopupUnknownCleanupHasAutomaticTerminalRecovery() async throws {
    let builder = FakeAXRuntimeBuilder()
    let runtime = builder.makeLogicRuntime(pid: r2PID, appElement: builder.element(291_99_001))

    let fields = await AccessibilityChannel.closeOutputPopup(
        runtime: runtime,
        timing: .immediate,
        waitForSelfClose: false,
        cleaner: { _ in .popupCountUnavailable }
    )

    #expect(fields["popup_menu_state"] as? String == "window_count_unavailable")
    let hint = try #require(fields["recovery_hint"] as? String)
    #expect(hint.contains("Automatic output-popup cleanup"))
    #expect(hint.contains("operation terminated"))
    #expect(!hint.contains("Escape before"))
}

@Test("stuck output-popup cleanup terminates with observed counts and no human request")
func outputPopupStuckCleanupHasAutomaticTerminalRecovery() async throws {
    let builder = FakeAXRuntimeBuilder()
    let runtime = builder.makeLogicRuntime(pid: r2PID, appElement: builder.element(291_99_002))

    let fields = await AccessibilityChannel.closeOutputPopup(
        runtime: runtime,
        timing: .immediate,
        waitForSelfClose: false,
        cleaner: { _ in .couldNotDismiss(initialPopupCount: 2, remainingPopupCount: 1) }
    )

    #expect(fields["popup_menu_state"] as? String == "could_not_be_dismissed")
    #expect(fields["popup_menu_initial_window_count"] as? Int == 2)
    #expect(fields["popup_menu_remaining_window_count"] as? Int == 1)
    let hint = try #require(fields["recovery_hint"] as? String)
    #expect(hint.contains("Automatic output-popup cleanup"))
    #expect(hint.contains("operation terminated"))
    #expect(!hint.contains("Dismiss it"))
    #expect(!hint.contains("Escape before"))
}

// MARK: - After the press

/// Kills M15: treating an unreadable after-read as "not equal" (it would say readback_mismatch).
@Test("an after-read that fails is State B readback_unavailable")
func outputAssignmentLostAfterReadIsStateB() async throws {
    let fixture = R2Fixture(.init(afterPress: .slotGoesBlank))
    let envelope = try await runChannel(fixture, destination: .bus(1))

    #expect(envelope["state"] as? String == "B")
    #expect(envelope["reason"] as? String == "readback_unavailable")
    let written = try #require(envelope["write_attempted"] as? Bool)
    #expect(written)
    #expect(envelope["after"] is NSNull)
}

/// Kills M16: trusting the request. The press lands and the slot still reads Stereo Output.
@Test("an after-read that disagrees is State B readback_mismatch")
func outputAssignmentMismatchedAfterReadIsStateB() async throws {
    let fixture = R2Fixture(.init(afterPress: .doesNothing))
    let envelope = try await runChannel(fixture, destination: .bus(1))

    #expect(envelope["state"] as? String == "B")
    #expect(envelope["reason"] as? String == "readback_mismatch")
    #expect(dictionary(envelope["after"]) == json(.stereoOutput))
    #expect(envelope["observed_label"] as? String == "Stereo Output")
}

/// 13.0.1, 12-29: the first strip sent to Output 3-4 gave the Mixer a strip of that name (37 to 38). Only that one strip
/// belongs to the change.
@Test("the Output strip that Logic makes for the chosen output is part of the change, any other strip is not",
      arguments: ["Output 3-4", "Output 5-6", "Aux 2"])
func outputAssignmentAdmitsItsOwnOutputStrip(name: String) async throws {
    let fixture = R2Fixture(.init(createdStripName: name))
    let envelope = try await runChannel(fixture, destination: .physical(3, 4), byStripReference: true)

    #expect(envelope["strip_count_before"] as? Int == 3)
    #expect(envelope["strip_count_after"] as? Int == 4)
    if name == "Output 3-4" {
        #expect(envelope["state"] as? String == "A", "\(envelope)")
        #expect(dictionary(envelope["after"]) == json(.physical(3, 4)))
        let created = try #require(envelope["created_output_strip"] as? [String: Any])
        #expect(created["name"] as? String == name)
        #expect(created["strip_index"] as? Int == 3)
    } else {
        #expect(envelope["state"] as? String == "C")
        #expect(envelope["unexpected_side_effect"] as? String == "strip_created")
        #expect(envelope["created_output_strip"] == nil)
    }
}

/// Kills M17: ignoring the strip count after the press. Once the count moved the ordinal may name
/// another strip, so no output is read back from it.
@Test("a strip count that grew is State C unexpected_side_effect strip_created, nothing cleaned up")
func outputAssignmentStripCreatedIsStateC() async throws {
    let fixture = R2Fixture(.init(alwaysCreatesStrip: true))
    let envelope = try await runChannel(fixture, destination: .bus(1))

    #expect(envelope["state"] as? String == "C")
    #expect(envelope["error"] as? String == "unexpected_side_effect")
    #expect(envelope["unexpected_side_effect"] as? String == "strip_created")
    #expect(envelope["strip_count_before"] as? Int == 3)
    #expect(envelope["strip_count_after"] as? Int == 4)
    let written = try #require(envelope["write_attempted"] as? Bool)
    #expect(written)
    #expect(envelope["after"] is NSNull)
    // Exactly the slot and the entry: no undo, no removal.
    #expect(fixture.presses.count == 2)
}

// MARK: - Through the dispatcher

private func dispatch(
    _ fixture: R2Fixture,
    _ params: [String: Value],
    targetRegistry: TargetRegistry? = nil
) async throws -> [String: Any] {
    let channel = AccessibilityChannel(runtime: .axBacked(
        isTrusted: { true },
        isLogicProRunning: { true },
        hasVisibleWindow: { true },
        logicRuntime: fixture.runtime
    ))
    let router = ChannelRouter()
    await router.register(channel)
    let result = await MixerDispatcher.handle(
        command: "set_output_verified",
        params: params,
        router: router,
        cache: StateCache(),
        targetRegistry: targetRegistry,
        verifiedGate: VerifiedOpGate()
    )
    let data = try #require(sharedToolText(result).data(using: .utf8))
    return try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
}

/// The production path: MixerDispatcher -> ChannelRouter -> AccessibilityChannel.execute ->
/// setOutputVerified, with the live timing and the live popup cleanup over the fixture.
/// Kills M18: dropping the router row (the chain is then exhausted); and M03.
@Test("the public command reaches the channel through the router and reads back")
func outputAssignmentProductionPathSetsBus() async throws {
    let fixture = R2Fixture()
    let envelope = try await dispatch(fixture, [
        "track": .int(0),
        "destination": .object(["kind": .string("bus"), "number": .int(1)]),
        "expected_current": .object(["kind": .string("stereo_output")]),
    ])

    #expect(envelope["state"] as? String == "A")
    #expect(envelope["operation"] as? String == "mixer.set_output_verified")
    #expect(dictionary(envelope["after"]) == json(.bus(1)))
    #expect(fixture.presses == [fixture.id(fixture.outputButton), fixture.id(fixture.busOne)])
}

/// Kills M19: an unresolved reference falling back to strip 0.
@Test("a target_ref that does not resolve refuses before the channel")
func outputAssignmentRefusesAnUnresolvedReference() async throws {
    let fixture = R2Fixture()
    let envelope = try await dispatch(fixture, [
        "target_ref": .string("trk_0000000000000000"),
        "destination": .object(["kind": .string("bus"), "number": .int(1)]),
    ], targetRegistry: TargetRegistry())

    #expect(envelope["state"] as? String == "C")
    #expect(envelope["error"] as? String == "stale_target_reference")
    #expect(fixture.presses.isEmpty)
}

/// Kills M20: ignoring an unknown key. A localized `label` next to a valid `{kind, number}` must be
/// refused, not dropped: D2 keeps every localized string out of the parameters.
@Test("a destination that is not {kind, number|ports} is invalid_params, nothing routed")
func outputAssignmentRefusesMalformedDestinations() async throws {
    let malformed: [Value] = [
        .object(["kind": .string("bus"), "number": .int(1), "label": .string("Bus 1")]),
        .string("Bus 1"),
        .object(["kind": .string("bus"), "number": .int(1), "ports": .array([.int(1), .int(2)])]),
        .object(["kind": .string("physical"), "ports": .array([.int(3), .int(4), .int(5)])]),
        .object(["kind": .string("bus"), "numbr": .int(1)]),
        .object(["kind": .string("aux"), "number": .int(1)]),
    ]
    for destination in malformed {
        let fixture = R2Fixture()
        let envelope = try await dispatch(fixture, ["track": .int(0), "destination": destination])
        #expect(envelope["error"] as? String == "invalid_params", "\(destination)")
        #expect(fixture.presses.isEmpty)
    }
}
