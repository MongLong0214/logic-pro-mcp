@preconcurrency import ApplicationServices
import Foundation
import Testing
@testable import LogicProMCP

/// Models Logic Pro 13.0 (7801): AXPress on the track-header Mute, Solo and Record Enable checkboxes
/// is acknowledged and changes nothing; the posted key command is what flips the value. A rung that
/// did nothing is remembered for one process and one open document and skipped afterwards.
private final class ToggleRig: @unchecked Sendable {
    let b = FakeAXRuntimeBuilder()
    let app: AXUIElement
    let window: AXUIElement
    let rail: AXUIElement
    let mute: AXUIElement
    let solo: AXUIElement
    let header: AXUIElement
    private(set) var presses: [String] = []
    private(set) var keys: [CGKeyCode] = []
    private(set) var order: [String] = []
    /// Which key code flips which control.
    var keyFlips: [CGKeyCode: AXUIElement] = [:]
    /// When false, a posted key changes nothing.
    var keysLand = true
    /// When true, a press flips the checkbox (Logic 12.3 for Solo).
    var pressesLand = false
    var pid: pid_t = 4242
    let memory = TrackRungMemory()
    private(set) var activations = 0
    /// What `logicIsFrontmost` answers; it reads true after an activation unless `activationFails`.
    var frontmost = true
    var activationFails = false
    /// The first reads answer from this script, one per read; later reads answer `frontmost`.
    var readScript: [Bool] = []
    /// When set, `logicIsFrontmost` answers false once this many keys were posted.
    var frontmostLostAfterKeys: Int?
    /// Reads of the Mute checkbox's value so far, and a hook run after each one with that count.
    private(set) var muteValueReads = 0
    var onMuteValueRead: ((Int) -> Void)?
    /// Called for every read of a header's AXSelected.
    var onSelectedRead: (() -> Void)?
    /// Called for every `logicIsFrontmost` read, before it is answered.
    var onFrontmostRead: (() -> Void)?
    let arm: AXUIElement
    let transportRecord: AXUIElement
    let controlBar: AXUIElement
    /// A posted flagged key (the arm chord) starts transport recording instead of arming.
    var armKeyStartsRecording = false

    init(document: String? = "file:///tmp/RungOrder.logicx", groupRail: Bool = false) {
        app = b.element(7000)
        window = b.element(7001)
        rail = b.element(7002)
        header = b.element(7003)
        mute = b.element(7004)
        solo = b.element(7005)
        arm = b.element(7006)
        transportRecord = b.element(7007)
        controlBar = b.element(7008)
        b.setAttribute(app, kAXMainWindowAttribute as String, window)
        b.setAttribute(app, kAXWindowsAttribute as String, [AXUIElement]())
        b.setAttribute(app, kAXFocusedUIElementAttribute as String, rail)
        b.setAttribute(window, kAXRoleAttribute as String, kAXWindowRole as String)
        if let document { b.setAttribute(window, kAXDocumentAttribute as String, document) }
        if groupRail {
            b.setAttribute(rail, kAXRoleAttribute as String, kAXGroupRole as String)
            b.setAttribute(rail, kAXDescriptionAttribute as String, "Track Headers")
        } else {
            b.setAttribute(rail, kAXRoleAttribute as String, kAXListRole as String)
            b.setAttribute(rail, kAXIdentifierAttribute as String, "Track Headers")
        }
        b.setAttribute(header, kAXRoleAttribute as String, kAXLayoutItemRole as String)
        b.setAttribute(header, kAXSelectedAttribute as String, true)
        for (control, description) in [(mute, "Mute"), (solo, "Solo")] {
            b.setAttribute(control, kAXRoleAttribute as String, kAXCheckBoxRole as String)
            b.setAttribute(control, kAXDescriptionAttribute as String, description)
            b.setAttribute(control, kAXValueAttribute as String, 0)
        }
        b.setAttribute(arm, kAXRoleAttribute as String, kAXCheckBoxRole as String)
        b.setAttribute(arm, kAXDescriptionAttribute as String, "Record Enable")
        b.setAttribute(arm, kAXValueAttribute as String, 0)
        b.setAttribute(controlBar, kAXRoleAttribute as String, kAXGroupRole as String)
        b.setAttribute(controlBar, kAXDescriptionAttribute as String, "Control Bar")
        b.setAttribute(transportRecord, kAXRoleAttribute as String, kAXCheckBoxRole as String)
        b.setAttribute(transportRecord, kAXTitleAttribute as String, "Record")
        b.setAttribute(transportRecord, kAXValueAttribute as String, 0)
        b.setChildren(controlBar, [transportRecord])
        b.setChildren(header, [mute, solo, arm])
        b.setChildren(rail, [header])
        b.setChildren(window, [rail, controlBar])
        b.setAttribute(header, kAXTitleAttribute as String, "Audio 1")
        b.installTrackMixer(window: window, rail: rail)
        b.setChildren(app, [window])
        keyFlips = [AccessibilityChannel.trackMuteKeyCode: mute, AccessibilityChannel.trackSoloKeyCode: solo]
    }

    func value(_ control: AXUIElement) -> Bool {
        (b.attributeValue(control, kAXValueAttribute as String) as? NSNumber)?.boolValue ?? false
    }

    /// A second rail appears in the same window and document, as discovery prefers it (an AXList
    /// identified as Track Headers), and reports its only row as not selected.
    @discardableResult
    func installReplacementRail(rowSelected: Bool = false) -> AXUIElement {
        let list = b.element(7200)
        let row = b.element(7201)
        b.setAttribute(list, kAXRoleAttribute as String, kAXListRole as String)
        b.setAttribute(list, kAXIdentifierAttribute as String, "Track Headers")
        b.setAttribute(row, kAXRoleAttribute as String, kAXLayoutItemRole as String)
        b.setAttribute(row, kAXSelectedAttribute as String, rowSelected)
        b.setChildren(row, [])
        b.setChildren(list, [row])
        b.setChildren(window, [rail, controlBar, list])
        return list
    }

    func setDocument(_ document: String) { b.setAttribute(window, kAXDocumentAttribute as String, document) }

    private func flip(_ control: AXUIElement) {
        b.setAttribute(control, kAXValueAttribute as String, value(control) ? 0 : 1)
    }

    var logic: AXLogicProElements.Runtime {
        AXLogicProElements.Runtime(
            logicProPID: { [self] in pid },
            ax: b.makeAXRuntime(
                appElement: app,
                attributeValueHandler: { [self] element, attribute in
                    if CFEqual(element, mute), attribute == kAXValueAttribute as String {
                        muteValueReads += 1
                        onMuteValueRead?(muteValueReads)
                    }
                    if attribute == kAXSelectedAttribute as String, CFEqual(element, header) { onSelectedRead?() }
                    return nil
                },
                setAttributeHandler: nil,
                performActionHandler: { [self] element, action in
                    if action == kAXPressAction as String {
                        let name = CFEqual(element, mute) ? "Mute" : CFEqual(element, solo) ? "Solo" : "other"
                        presses.append(name)
                        order.append("press:\(name)")
                        if pressesLand { flip(element) }
                    }
                    return true
                }
            ),
            rungMemory: memory
        )
    }

    var keyRuntime: AXMouseHelper.Runtime {
        AXMouseHelper.Runtime(
            postMouseEvent: { _, _, _ in true },
            postKeyEvent: { [self] code in
                keys.append(code)
                order.append("key:\(code)")
                if keysLand, let control = keyFlips[code] { flip(control) }
                return true
            },
            postUnicodeScalar: { _ in false },
            sleepMicros: { _ in },
            postFlaggedKeyEvent: { [self] _, _ in
                keys.append(AccessibilityChannel.defaultArmKeyCode)
                order.append("armkey")
                if armKeyStartsRecording { b.setAttribute(transportRecord, kAXValueAttribute as String, 1) }
                else if keysLand { flip(arm) }
                return true
            }
        )
    }

    var processRuntime: ProcessUtils.Runtime {
        ProcessUtils.Runtime(
            logicProPID: { 4242 }, fallbackLogicProPID: { 4242 }, logicProRunning: { true },
            activateLogicPro: { [self] in
                activations += 1
                order.append("activate")
                if !activationFails { frontmost = true }
                return true
            },
            logicIsFrontmost: { [self] in
                onFrontmostRead?()
                if !readScript.isEmpty { return readScript.removeFirst() }
                if let limit = frontmostLostAfterKeys, keys.count >= limit { return false }
                return frontmost
            },
            logicProBundleURL: { nil }
        )
    }

    @discardableResult
    func toggle(_ button: String, _ enabled: Bool, runtime: AXLogicProElements.Runtime? = nil) -> [String: Any] {
        let result = AccessibilityChannel.defaultSetTrackToggle(
            params: ["index": "0", "enabled": enabled ? "true" : "false"], button: button,
            runtime: runtime ?? logic, keyRuntime: keyRuntime, processRuntime: processRuntime
        )
        return (try? JSONSerialization.jsonObject(with: Data(result.message.utf8)) as? [String: Any]) ?? [:]
    }
}

@Suite("track toggles: rung order follows what this process and document were seen to do")
struct TrackRungOrderTests {
    @Test func aPressThatDidNothingIsNotRepeatedOnTheNextCallInTheSameProcessAndDocument() throws {
        let rig = ToggleRig()
        let logic = rig.logic
        let first = rig.toggle("Mute", true, runtime: logic)
        #expect(first["state"] as? String == "A")
        #expect(first["action"] as? String == "keyboard-mute")
        #expect(rig.presses == ["Mute"])
        let second = rig.toggle("Mute", false, runtime: logic)
        #expect(second["state"] as? String == "A")
        let verified = try #require(second["verified"] as? Bool)
        #expect(verified)
        #expect(rig.presses == ["Mute"], "the press was repeated although it was seen to do nothing")
        #expect(rig.keys == [AccessibilityChannel.trackMuteKeyCode, AccessibilityChannel.trackMuteKeyCode])
        #expect(!rig.value(rig.mute))
    }

    @Test func theRememberedPressIsPerButton() {
        let rig = ToggleRig()
        let logic = rig.logic
        rig.toggle("Mute", true, runtime: logic)
        let solo = rig.toggle("Solo", true, runtime: logic)
        #expect(solo["state"] as? String == "A")
        #expect(rig.presses == ["Mute", "Solo"], "Solo was never seen to ignore a press")
    }

    @Test func anotherDocumentProbesThePressAgain() {
        let rig = ToggleRig()
        let logic = rig.logic
        rig.toggle("Mute", true, runtime: logic)
        rig.setDocument("file:///tmp/Another.logicx")
        let second = rig.toggle("Mute", false, runtime: logic)
        #expect(second["state"] as? String == "A")
        #expect(rig.presses == ["Mute", "Mute"])
    }

    @Test func anotherProcessProbesThePressAgain() {
        let rig = ToggleRig()
        rig.toggle("Mute", true)
        rig.pid = 4343
        let second = rig.toggle("Mute", false)
        #expect(second["state"] as? String == "A")
        #expect(rig.presses == ["Mute", "Mute"])
    }

    @Test func comingBackToTheFirstDocumentDoesNotRestoreWhatWasForgotten() {
        let rig = ToggleRig()
        rig.toggle("Mute", true)
        rig.setDocument("file:///tmp/Another.logicx")
        rig.toggle("Mute", false)
        #expect(rig.presses == ["Mute", "Mute"])
        rig.setDocument("file:///tmp/RungOrder.logicx")
        rig.toggle("Mute", true)
        // The second document's probe ended in a key too, so its scope was remembered; going back
        // to the first scope drops that and probes once more.
        #expect(rig.presses == ["Mute", "Mute", "Mute"])
    }

    @Test func aDocumentThatDoesNotReadIsNeverAScope() {
        let rig = ToggleRig(document: nil)
        let logic = rig.logic
        rig.toggle("Mute", true, runtime: logic)
        rig.toggle("Mute", false, runtime: logic)
        #expect(rig.presses == ["Mute", "Mute"])
    }

    @Test func aPressThatLandsIsNeverRemembered() {
        let rig = ToggleRig()
        rig.pressesLand = true
        let logic = rig.logic
        let first = rig.toggle("Solo", true, runtime: logic)
        let second = rig.toggle("Solo", false, runtime: logic)
        #expect(first["action"] as? String == "press")
        #expect(second["action"] as? String == "press")
        #expect(rig.presses == ["Solo", "Solo"])
        #expect(rig.keys.isEmpty)
    }

    @Test func aKeyThatDoesNotLandMakesTheNextCallTryThePressAgain() {
        let rig = ToggleRig()
        let logic = rig.logic
        rig.toggle("Mute", true, runtime: logic)
        #expect(rig.presses == ["Mute"])
        rig.keysLand = false
        let failed = rig.toggle("Mute", false, runtime: logic)
        #expect(failed["state"] as? String == "C")
        #expect(rig.presses == ["Mute"], "the press was still skipped on the call that failed")
        rig.keysLand = true
        let third = rig.toggle("Mute", false, runtime: logic)
        #expect(third["state"] as? String == "A")
        #expect(rig.presses == ["Mute", "Mute"], "a failed key must send the next call back through the full ladder")
    }

    @Test func theWarmedKeyRungStillRefusesAFocusThatTurnsUnsafeAfterEveryEarlierGate() throws {
        let rig = ToggleRig()
        let logic = rig.logic
        rig.toggle("Mute", true, runtime: logic)
        #expect(rig.presses == ["Mute"])
        let keysBefore = rig.keys.count
        // The call enters with a safe focus. The text field appears after the third read of the Mute
        // value: the entry read, the halt barrier and the read in front of the key. Only the focus
        // gate that sits directly in front of the post can still see it.
        let field = rig.b.element(7100)
        rig.b.setAttribute(field, kAXRoleAttribute as String, kAXTextFieldRole as String)
        let readsAtStart = rig.muteValueReads
        rig.onMuteValueRead = { count in
            if count == readsAtStart + 3 { rig.b.setAttribute(rig.app, kAXFocusedUIElementAttribute as String, field) }
        }
        let refused = rig.toggle("Mute", false, runtime: logic)
        #expect(rig.muteValueReads >= readsAtStart + 3, "the warmed key rung was not reached")
        #expect(refused["state"] as? String == "C")
        #expect(refused["error"] as? String == "unsafe_focus_for_synthetic_key")
        #expect(rig.keys.count == keysBefore)
        #expect(rig.presses == ["Mute"], "the press was not skipped")
        #expect(rig.value(rig.mute))
    }

    @Test func aRailThatDiscoveryWouldNowPreferIsReadByTheGateInFrontOfTheKey() throws {
        let rig = ToggleRig(groupRail: true)
        let logic = rig.logic
        rig.toggle("Mute", true, runtime: logic)
        let keysBefore = rig.keys.count
        let readsAtStart = rig.muteValueReads
        // After the read in front of the key a new Track Headers list appears in the same window and
        // document; its only row is not selected. The held group still says the row is.
        rig.onMuteValueRead = { count in
            if count == readsAtStart + 3 { rig.installReplacementRail() }
        }
        let refused = rig.toggle("Mute", false, runtime: logic)
        #expect(rig.muteValueReads >= readsAtStart + 3)
        #expect(refused["state"] as? String == "C")
        #expect(refused["error"] as? String == "selection_not_exclusive")
        #expect(rig.keys.count == keysBefore, "a key was posted on the strength of a retired rail")
        #expect(rig.value(rig.mute))
    }

    @Test func aPressThatWorksIsStillTriedWhenTheKeyRouteRefusesBeforeAnyKey() throws {
        let rig = ToggleRig()
        let logic = rig.logic
        rig.toggle("Mute", true, runtime: logic)
        #expect(rig.presses == ["Mute"])
        // Logic cannot be brought to the front, so the key route refuses; the press now works.
        rig.frontmost = false
        rig.activationFails = true
        rig.pressesLand = true
        let keysBefore = rig.keys.count
        let result = rig.toggle("Mute", false, runtime: logic)
        #expect(result["state"] as? String == "A")
        #expect(result["action"] as? String == "press")
        #expect(rig.presses == ["Mute", "Mute"])
        #expect(rig.keys.count == keysBefore)
        #expect(!rig.value(rig.mute))
        // A press that works is no longer remembered as inert.
        rig.frontmost = true
        rig.pressesLand = true
        rig.toggle("Mute", true, runtime: logic)
        #expect(rig.presses == ["Mute", "Mute", "Mute"])
    }

    @Test func aRefusalAfterAKeyWasPostedStaysTerminalAndNothingIsPressed() throws {
        let rig = ToggleRig()
        let logic = rig.logic
        rig.toggle("Mute", true, runtime: logic)
        rig.keysLand = false
        rig.pressesLand = true
        rig.frontmostLostAfterKeys = rig.keys.count + 1
        let result = rig.toggle("Mute", false, runtime: logic)
        #expect(result["state"] as? String == "C")
        #expect(result["error"] as? String == "logic_not_frontmost")
        #expect(rig.keys.count == 2, "exactly the one key before the refusal")
        #expect(rig.presses == ["Mute"], "a press after a key was posted could toggle twice")
    }

    @Test func theLadderWithoutPressStartsAtTheKeyRung() {
        let rig = ToggleRig()
        let rungs = AccessibilityChannel.trackToggleLadder(
            button: rig.mute, buttonName: "Mute", index: 0, desired: true, readValue: { nil },
            runtime: rig.logic, keyRuntime: rig.keyRuntime, processRuntime: rig.processRuntime,
            includePress: false)
        #expect(rungs.map(\.name) == ["keyboard-mute"])
        let full = AccessibilityChannel.trackToggleLadder(
            button: rig.mute, buttonName: "Mute", index: 0, desired: true, readValue: { nil },
            runtime: rig.logic, keyRuntime: rig.keyRuntime, processRuntime: rig.processRuntime)
        #expect(full.map(\.name) == ["press", "keyboard-mute"])
    }

    @Test func aLogicThatOwnsTheKeyboardIsNotActivated() {
        let rig = ToggleRig()
        let result = rig.toggle("Mute", true)
        #expect(result["state"] as? String == "A")
        #expect(rig.activations == 0)
        #expect(rig.keys == [AccessibilityChannel.trackMuteKeyCode])
    }

    @Test func aLogicThatIsNotFrontmostIsActivatedOnceBeforeAnyKey() {
        let rig = ToggleRig()
        rig.frontmost = false
        let result = rig.toggle("Mute", true)
        // #1906: activating Logic for the key breaks the click-free contract: never State A.
        #expect(result["state"] as? String == "B")
        #expect(result["reason"] as? String == "frontmost_changed")
        #expect(rig.activations == 1)
        let activate = rig.order.firstIndex(of: "activate")
        let key = rig.order.firstIndex(of: "key:\(AccessibilityChannel.trackMuteKeyCode)")
        #expect(activate != nil && key != nil && activate! < key!)
    }

    @Test func aLogicThatLosesTheFrontAfterTheFirstReadIsActivatedAtThatPoint() {
        let rig = ToggleRig()
        // The first read says frontmost, so nothing is activated up front; the next two say it is
        // not, and the first of those activates; afterwards Logic reads frontmost again.
        rig.readScript = [true, false, false]
        let result = rig.toggle("Mute", true)
        // #1906: activating Logic for the key breaks the click-free contract: never State A.
        #expect(result["state"] as? String == "B")
        #expect(result["reason"] as? String == "frontmost_changed")
        #expect(rig.activations == 1)
        #expect(rig.keys == [AccessibilityChannel.trackMuteKeyCode])
    }

    @Test func aLogicThatNeverReachesTheFrontGetsNoKey() {
        let rig = ToggleRig()
        rig.frontmost = false
        rig.activationFails = true
        let result = rig.toggle("Mute", true)
        #expect(result["state"] as? String == "C")
        #expect(result["error"] as? String == "logic_not_frontmost")
        #expect(rig.keys.isEmpty)
        #expect(rig.activations == 1)
    }

    @Test func aForegroundSwitchDuringTheGateReadsStopsTheKey() throws {
        let rig = ToggleRig()
        let logic = rig.logic
        rig.toggle("Mute", true, runtime: logic)
        let keysBefore = rig.keys.count
        let readsAtStart = rig.muteValueReads
        var armed = false
        var switched = false
        rig.onMuteValueRead = { count in if count == readsAtStart + 3 { armed = true } }
        // The first read of a header's selection after the read in front of the key belongs to the gate
        // that reads the rail; Logic loses the keyboard to another application during it.
        rig.onSelectedRead = {
            if armed, !switched { switched = true; rig.frontmost = false; rig.activationFails = true }
        }
        let refused = rig.toggle("Mute", false, runtime: logic)
        #expect(switched, "the gate reads were never reached")
        #expect(refused["state"] as? String == "C")
        #expect(refused["error"] as? String == "logic_not_frontmost")
        #expect(rig.keys.count == keysBefore, "a key was posted although Logic lost the keyboard during the gate reads")
    }

    @Test func aRetiredRowThatReadsSelectedDoesNotAuthoriseTheKey() throws {
        let rig = ToggleRig(groupRail: true)
        let logic = rig.logic
        rig.toggle("Mute", true, runtime: logic)
        let keysBefore = rig.keys.count
        let readsAtStart = rig.muteValueReads
        // The replacement list reads its only row as selected, but the row is not the one the Mute
        // control lies in.
        rig.onMuteValueRead = { count in
            if count == readsAtStart + 3 { rig.installReplacementRail(rowSelected: true) }
        }
        let refused = rig.toggle("Mute", false, runtime: logic)
        #expect(rig.muteValueReads >= readsAtStart + 3)
        #expect(refused["state"] as? String == "C")
        #expect(refused["error"] as? String == "selection_not_exclusive")
        #expect(rig.keys.count == keysBefore, "a key was posted for a control that is not in the selected row")
    }

    @Test func aPressIsNotTriedOnceAnEditorHasOpenedAfterTheForegroundRefusalSkippedTheFocusCheck() throws {
        let rig = ToggleRig()
        let logic = rig.logic
        rig.toggle("Mute", true, runtime: logic)
        #expect(rig.presses == ["Mute"])
        rig.frontmost = false
        rig.activationFails = true
        rig.pressesLand = true
        // The key rung's own focus check has passed when the first foreground read happens; an editor
        // opens then, and the foreground refusal never reaches the focus check in front of the post.
        let field = rig.b.element(7100)
        rig.b.setAttribute(field, kAXRoleAttribute as String, kAXTextFieldRole as String)
        var opened = false
        rig.onFrontmostRead = {
            if !opened { opened = true; rig.b.setAttribute(rig.app, kAXFocusedUIElementAttribute as String, field) }
        }
        let result = rig.toggle("Mute", false, runtime: logic)
        #expect(opened)
        #expect(result["state"] as? String == "C")
        #expect(rig.presses == ["Mute"], "a press was made while a text editor had focus")
        #expect(rig.value(rig.mute))
    }

    @Test func aPressIsNotTriedAfterThisCallWroteTheSelection() throws {
        let rig = ToggleRig()
        let logic = rig.logic
        rig.toggle("Mute", true, runtime: logic)
        // The track is no longer selected, and the selection does not take, so the confirm writes it
        // and the call is refused; a press that would work must not follow a selection write.
        rig.b.setAttribute(rig.header, kAXSelectedAttribute as String, false)
        rig.pressesLand = true
        let result = rig.toggle("Mute", false, runtime: logic)
        #expect(result["state"] as? String == "C")
        #expect(result["error"] as? String == "selection_not_exclusive")
        #expect(result["selection_check"] as? String == "exclusive_selection_confirmation")
        #expect(rig.presses == ["Mute"], "a press followed a selection write")
    }

    @Test func aRefusalAfterAKeyWasPostedSaysSoAndCarriesThePostHistory() throws {
        let rig = ToggleRig()
        let logic = rig.logic
        rig.toggle("Mute", true, runtime: logic)
        rig.keysLand = false
        rig.frontmostLostAfterKeys = rig.keys.count + 1
        let result = rig.toggle("Mute", false, runtime: logic)
        #expect(result["error"] as? String == "logic_not_frontmost")
        #expect(result["keys_posted"] as? Int == 1)
        let written = try #require(result["write_attempted"] as? Bool)
        #expect(written)
        let hint = try #require(result["hint"] as? String)
        #expect(hint.contains("key post(s) were made"))
        #expect(!hint.hasPrefix("track"), "the reply still opens with the claim that no key was posted")
    }

    @Test func armChecksTheTransportBeforeReturningARefusalAfterAKeyWasPosted() throws {
        let rig = ToggleRig()
        // The arm chord starts transport recording, and Logic then loses the keyboard before the retry.
        rig.armKeyStartsRecording = true
        rig.frontmostLostAfterKeys = 1
        let result = rig.toggle("Record", true)
        #expect(result["state"] as? String == "C")
        #expect(result["error"] as? String == "ax_write_failed")
        let recording = try #require(result["recording_started"] as? Bool)
        #expect(recording)
        #expect(result["keys_posted"] as? Int == 1)
    }

    @Test func memoryDropsEverythingWhenTheScopeChanges() {
        let memory = TrackRungMemory()
        let a = TrackRungMemory.Scope(pid: 1, document: "a")
        let b = TrackRungMemory.Scope(pid: 1, document: "b")
        let c = TrackRungMemory.Scope(pid: 2, document: "a")
        memory.recordInert(.press("Mute"), in: a)
        #expect(memory.isInert(.press("Mute"), in: a))
        #expect(!memory.isInert(.press("Mute"), in: b))
        memory.recordInert(.railSelectionWrite, in: b)
        #expect(!memory.isInert(.press("Mute"), in: b))
        #expect(memory.isInert(.railSelectionWrite, in: b))
        #expect(!memory.isInert(.railSelectionWrite, in: c))
        #expect(!memory.isInert(.railSelectionWrite, in: nil))
        memory.recordInert(.press("Solo"), in: nil)
        #expect(!memory.isInert(.press("Solo"), in: nil))
        #expect(!memory.isInert(.press("Solo"), in: c))
    }
}

@Test func issue1906InertBackgroundPressNeverRetargetsKeyboard() throws {
    let rig = ToggleRig()
    rig.frontmost = false
    let logic = AXLogicProElements.Runtime(logicProPID: { rig.pid }, ax: rig.logic.ax,
        focusedApplicationPID: { 24600 }, observeHost: { _ in .init(logicVersion: "13.0", logicBuild: "7801") })
    let result = rig.toggle("Mute", true, runtime: logic)
    #expect(rig.presses == ["Mute"])
    #expect(rig.keys.isEmpty)
    #expect(rig.activations == 0)
    #expect(result["state"] as? String == "B")
    let attempted = try #require(result["write_attempted"] as? Bool)
    #expect(attempted)
    let retry = try #require(result["safe_to_retry"] as? Bool)
    #expect(!retry)
}
