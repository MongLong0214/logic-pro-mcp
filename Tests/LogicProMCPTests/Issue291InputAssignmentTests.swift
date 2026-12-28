@preconcurrency import ApplicationServices
import Foundation
import MCP
import Testing
@testable import LogicProMCP

@Suite("#291 bounded input assignment", .serialized)
struct Issue291InputAssignmentTests {
    @Test("Selected input renewal challenges a visible peer and returns to the exact original header",
          arguments: [false, true], [false, true])
    func selectedInputRenewalAvoidsClippedMixerPeer(wrongHeader: Bool, report: Bool) async throws {
        let f = try Issue965HeldSelectionAssociationTests.Fixture(withViewport: true, fourTracks: true)
        defer { f.removeBundle() }
        let b = f.builder
        b.setFrame(f.mixer, x: 0, y: 313, width: 240, height: 750)
        for (i, strip) in f.strips.enumerated() {
            b.setFrame(strip, x: CGFloat(i) * 73 - 73, y: 313, width: 73, height: 750)
        }
        b.setAttribute(f.headers[1], kAXTitleAttribute as String, "Peer")
        b.setAttribute(b.element(f.nameFieldID(3)), kAXValueAttribute as String, "Peer")
        f.fault = "no_op"
        b.setAttributeSettable(f.mixer, kAXSelectedChildrenAttribute as String, true)
        b.setAttribute(f.mixer, kAXSelectedChildrenAttribute as String, [f.strips[1]])
        f.mixerSelection = { candidate in
            let landed: Int
            if CFEqual(candidate, f.strips[3]) { landed = wrongHeader ? 2 : 1 }
            else if CFEqual(candidate, f.strips[1]) { landed = 0 }
            else { return false }
            for (i, header) in f.headers.enumerated() {
                f.builder.setAttribute(header, kAXSelectedAttribute as String, i == landed)
            }
            f.builder.setAttribute(f.mixer, kAXSelectedChildrenAttribute as String, [candidate])
            f.builder.setAttribute(f.app, kAXFocusedUIElementAttribute as String, candidate)
            return true
        }
        let gate = LogicMutationGate()
        let claim = try #require(gate.tryAcquire(operation: "mixer.set_input_bus_verified"))
        defer { gate.release(claim) }
        try await OperationTraceContext.$current.withValue(.init(mutationGateAcquired: true,
            ownsGate: { gate.stillOwns(claim) })) {
            let runtime = f.logic()
            let source = AccessibilityChannel.HeldSelectionAssociation.Pair(
                track: .init(window: f.window, header: f.headers[0], document: f.bundle.absoluteString, runtime: runtime),
                strip: .init(window: f.window, mixer: f.mixer, strip: f.strips[1], document: f.bundle.absoluteString))
            let result = if report {
                await AccessibilityChannel.renewSourceThroughOriginalHeader(source, original: source.strip,
                    runtime: runtime, selectedHeaderRequired: false, sourceDisposition: .readObservation,
                    observingPeerHeaders: [source.track])
            } else {
                await AccessibilityChannel.renewInputWriterSource(source, original: source.strip,
                    runtime: runtime, sourceDisposition: .readObservation)
            }
            let first = try #require(f.mixerSelectionWrites.first)
            #expect(CFEqual(first, f.strips[3]))
            if wrongHeader {
                #expect(result.source == nil)
            } else {
                let renewed = try #require(result.source)
                #expect(renewed.pair.track.matches(source.track))
                #expect(renewed.pair.strip.matches(source.strip))
                #expect(result.effects.restoration == "restored")
                #expect(f.mixerSelectionWrites.count == 2)
            }
        }
    }

    /// #971, Logic 13.0.1, 12-28: strip 1 belonged to track 29. A renewal that names no peers
    /// walked on to a strip of another header and lost the source. It tries the strip with the
    /// name of the header first now, so it finds the source either way; one that names it needs two selections.
    @Test("A source renewal finds its strip in an unordered Mixer",
          arguments: [false, true])
    func sourceRenewalDoesNotWalkAnUnorderedMixer(everyHeader: Bool) async throws {
        let f = try Issue965HeldSelectionAssociationTests.Fixture(withViewport: true, fourTracks: true)
        defer { f.removeBundle() }
        let b = f.builder
        b.setFrame(f.mixer, x: 0, y: 313, width: 240, height: 750)
        for (i, strip) in f.strips.enumerated() {
            b.setFrame(strip, x: CGFloat(i) * 73 - 73, y: 313, width: 73, height: 750)
        }
        b.setAttribute(f.headers[1], kAXTitleAttribute as String, "Peer")
        b.setAttribute(b.element(f.nameFieldID(3)), kAXValueAttribute as String, "Peer")
        f.fault = "no_op"
        b.setAttributeSettable(f.mixer, kAXSelectedChildrenAttribute as String, true)
        b.setAttribute(f.mixer, kAXSelectedChildrenAttribute as String, [f.strips[1]])
        f.mixerSelection = { candidate in
            guard let slot = f.strips.firstIndex(where: { CFEqual($0, candidate) }),
                  let landed = [0: 2, 1: 0, 2: 3, 3: 1][slot] else { return false }
            for (i, header) in f.headers.enumerated() {
                f.builder.setAttribute(header, kAXSelectedAttribute as String, i == landed)
            }
            f.builder.setAttribute(f.mixer, kAXSelectedChildrenAttribute as String, [candidate])
            f.builder.setAttribute(f.app, kAXFocusedUIElementAttribute as String, candidate)
            return true
        }
        let gate = LogicMutationGate()
        let claim = try #require(gate.tryAcquire(operation: "mixer.set_output_verified"))
        defer { gate.release(claim) }
        try await OperationTraceContext.$current.withValue(.init(mutationGateAcquired: true,
            ownsGate: { gate.stillOwns(claim) })) {
            let runtime = f.logic()
            let source = AccessibilityChannel.HeldSelectionAssociation.Pair(
                track: .init(window: f.window, header: f.headers[0], document: f.bundle.absoluteString, runtime: runtime),
                strip: .init(window: f.window, mixer: f.mixer, strip: f.strips[1], document: f.bundle.absoluteString))
            let result = await AccessibilityChannel.renewSourceThroughOriginalHeader(source, original: source.strip,
                runtime: runtime, sourceDisposition: .survivingOriginal,
                observingPeerHeaders: everyHeader ? nil : [source.track])
            let renewed = try #require(result.source, "\(result.effects)")
            #expect(renewed.pair.strip.matches(source.strip))
            if !everyHeader { #expect(f.mixerSelectionWrites.count == 2) }
            #expect(result.effects.restoration == "restored")
        }
    }

    final class Fixture: @unchecked Sendable {
        let f: Issue291PhysicalStripReferenceTests.Fixture
        var input: AXUIElement
        var redraws = 0
        let inputRoot: AXUIElement
        let echo: AXUIElement
        let one: AXUIElement
        let last: AXUIElement
        let outputRoot: AXUIElement
        var open: AXUIElement?
        var currentBus = 256
        var leafPresses: [Int] = []
        var noEffect = false
        var conflictAfterWrite = false
        var failedWriterOpenAcknowledgement = false
        var interruptClock: LateMenuClock?
        var interruptOpen = 1
        var lingeringWindow = false
        var selectedRegion: AXUIElement?
        var inputOpens = 0
        var popupReads: [String] = []
        var writerFocusFault: String?
        var lateFault: String?
        var lateFaultObserved = false
        /// How many reads of the Mixer's children fail while Logic draws the strips again after the choice.
        var failedReadsAfterChoice = 0
        var koreanInputAlias = false
        var ordinaryEffectCurrent = false
        var unownedPhysicalEffectAccepted = false

        init() throws {
            f = try .init()
            let b = f.b
            b.setAttribute(f.app, kAXFrontmostAttribute as String, true)
            input = b.element(291_980); inputRoot = b.element(291_981)
            echo = b.element(291_982); one = b.element(291_983); last = b.element(291_984)
            outputRoot = b.element(291_985)
            b.setButton(input, description: "Bus 256", help: "Input slot. Choose the channel strip input source.",
                x: 0, y: 130, width: 60, height: 20)
            b.setActionNames(input, [kAXPressAction as String])
            b.setActionNames(f.outputs[0], [kAXPressAction as String])
            b.setChildren(input, [])
            let existing = AXHelpers.getChildren(f.strips[0], runtime: f.logic.ax)
            b.setChildren(f.strips[0], existing + [input])
            for (node, title) in [(echo, "Bus 256"), (one, "Bus 1 ← Sender"), (last, "Bus 256 ← Sender")] {
                b.setRole(node, kAXMenuItemRole as String)
                b.setAttribute(node, kAXTitleAttribute as String, title)
                b.setAttribute(node, kAXEnabledAttribute as String, true)
                b.setActionNames(node, [kAXPressAction as String])
                b.setChildren(node, [])
            }
            let bus = b.element(291_986), buses = b.element(291_987)
            b.setRole(bus, kAXMenuItemRole as String); b.setAttribute(bus, kAXTitleAttribute as String, "Bus")
            b.setRole(buses, kAXMenuRole as String); b.setChildren(buses, [one, last]); b.setChildren(bus, [buses])
            b.setRole(inputRoot, kAXMenuRole as String); b.setChildren(inputRoot, [echo, b.routingMenuLeaf(291_993, "No Input"), bus])
            b.setActionNames(inputRoot, [kAXCancelAction as String])
            let output = b.element(291_988), outputs = b.element(291_989)
            let stereo = b.element(291_990), outputEcho = b.element(291_991)
            for node in [stereo, outputEcho, output] { b.setRole(node, kAXMenuItemRole as String) }
            for node in [stereo, outputEcho] {
                b.setAttribute(node, kAXTitleAttribute as String, "Stereo Output")
                b.setAttribute(node, "AXMenuItemMarkChar", "✓"); b.setChildren(node, [])
            }
            b.setAttribute(output, kAXTitleAttribute as String, "Output")
            b.setRole(outputs, kAXMenuRole as String); b.setChildren(outputs, [stereo]); b.setChildren(output, [outputs])
            b.setRole(outputRoot, kAXMenuRole as String); b.setChildren(outputRoot, [outputEcho, b.routingMenuLeaf(291_994, "No Output"), output])
            b.setActionNames(outputRoot, [kAXCancelAction as String])
            refreshInputMarks()
        }
        func refreshInputMarks() {
            f.b.setAttribute(echo, kAXTitleAttribute as String,
                koreanInputAlias ? "Bus \(currentBus)  (버스 \(currentBus))" : "Bus \(currentBus)")
            if koreanInputAlias {
                f.b.setAttribute(f.b.element(291_993), kAXTitleAttribute as String, "입력 없음")
                f.b.setAttribute(one, kAXTitleAttribute as String, "Bus 1  (버스 1)")
                f.b.setAttribute(last, kAXTitleAttribute as String, "Bus 256  (버스 256)")
                f.b.setAttribute(f.b.element(291_986), kAXTitleAttribute as String, "버스")
            }
            f.b.setAttribute(echo, "AXMenuItemMarkChar", "✓")
            f.b.setAttribute(one, "AXMenuItemMarkChar", currentBus == 1 || conflictAfterWrite && !leafPresses.isEmpty ? "✓" : "")
            f.b.setAttribute(last, "AXMenuItemMarkChar", currentBus == 256 || conflictAfterWrite && !leafPresses.isEmpty ? "✓" : "")
        }
        func action(_ node: AXUIElement, _ action: String) -> Bool {
            if action == kAXCancelAction as String, let open, CFEqual(node, open) {
                lingeringWindow = interruptClock != nil && inputOpens == 2
                if lateFault == "foreign_input", CFEqual(open, outputRoot), inputOpens == 1 { currentBus = 1 }
                if redraws > 0 {
                    let view = f.b.element(291_970 + redraws)
                    f.b.setButton(view, description: "Bus \(currentBus)", help: "Input slot. Choose the channel strip input source.",
                        x: 0, y: 130, width: 60, height: 20)
                    f.b.setActionNames(view, [kAXPressAction as String])
                    f.b.setChildren(view, [])
                    let rows = f.b.makeAXRuntime().children(f.strips[0])
                    f.b.setChildren(f.strips[0], rows.map { CFEqual($0, input) ? view : $0 })
                    input = view
                    redraws -= 1
                }
                self.open = nil; f.b.setChildren(f.mixer, f.strips)
                f.b.setAttribute(f.app, kAXFocusedUIElementAttribute as String, f.window); return true
            }
            if action == kAXPressAction as String {
                if CFEqual(node, input) || CFEqual(node, f.outputs[0]) {
                    popupReads.append(CFEqual(node, input) ? "input" : "output")
                    open = CFEqual(node, input) ? inputRoot : outputRoot
                    refreshInputMarks(); f.b.setChildren(f.mixer, f.strips + [open!])
                    if CFEqual(node, input) {
                        inputOpens += 1
                        if let selectedRegion {
                            f.b.setAttribute(selectedRegion, kAXSelectedAttribute as String, false)
                        }
                        if inputOpens == interruptOpen { interruptClock?.expire() }
                        if inputOpens == 2, let writerFocusFault {
                            let search = f.b.element(291_992)
                            f.b.setRole(search, kAXTextFieldRole as String); f.b.setChildren(search, [])
                            if writerFocusFault.hasPrefix("owned_search") {
                                let rows = AXHelpers.getChildren(inputRoot, runtime: f.logic.ax)
                                f.b.setChildren(inputRoot, rows + [search])
                            } else {
                                f.b.setChildren(f.window, AXHelpers.getChildren(f.window, runtime: f.logic.ax) + [search])
                            }
                            f.b.setAttribute(f.app, kAXFocusedUIElementAttribute as String, search)
                        }
                        if failedWriterOpenAcknowledgement && inputOpens == 2 { return false }
                    }
                    return true
                }
                if open.map({ CFEqual($0, inputRoot) }) == true, CFEqual(node, one) || CFEqual(node, last) {
                    let bus = CFEqual(node, one) ? 1 : 256
                    leafPresses.append(bus)
                    if !noEffect { currentBus = bus; f.b.setAttribute(input, kAXDescriptionAttribute as String, "Bus \(bus)") }
                    open = nil; f.b.setChildren(f.mixer, f.strips); refreshInputMarks()
                    f.b.setAttribute(f.app, kAXFocusedUIElementAttribute as String, f.window); return true
                }
            }
            Issue.record("Unexpected input fixture action \(action)"); return false
        }
        var runtime: AXLogicProElements.Runtime {
            let base = f.logic
            let ax = f.b.makeAXRuntime(appElement: f.app,
                attributeValueResultHandler: { [self] node, attribute in
                    if CFEqual(node, f.app), attribute == kAXFocusedWindowAttribute as String,
                       inputOpens == 2, open != nil, writerFocusFault == "owned_search_no_focused_window" {
                        return .failure(.init(raw: AXError.noValue.rawValue))
                    }
                    if failedReadsAfterChoice > 0, !leafPresses.isEmpty, open == nil,
                       attribute == kAXRoleAttribute as String, CFEqual(node, f.strips[0]) {
                        failedReadsAfterChoice -= 1
                        return .failure(.init(raw: AXError.cannotComplete.rawValue))
                    }
                    return nil
                },
                actionNamesHandler: { [self] node in
                    if CFEqual(node, inputRoot), inputOpens == 2, lateFault == "cancel_wrong_project" {
                        lateFaultObserved = true
                        f.b.setAttribute(f.window, kAXDocumentAttribute as String, "file:///wrong.logicx")
                        return [kAXCancelAction as String]
                    }
                    guard CFEqual(node, one), let lateFault else { return nil }
                    lateFaultObserved = true
                    switch lateFault {
                    case "changed_mark": currentBus = 1; refreshInputMarks()
                    case "disabled_leaf": f.b.setAttribute(one, kAXEnabledAttribute as String, false)
                    case "unread_enabled": f.b.removeAttribute(one, kAXEnabledAttribute as String)
                    case "missing_mark": f.b.setAttribute(last, "AXMenuItemMarkChar", "")
                    case "detached_leaf": f.b.setChildren(f.b.element(291_987), [last])
                    case "source_changed": f.b.setAttribute(input, kAXDescriptionAttribute as String, "Bus 1")
                    case "wrong_project": f.b.setAttribute(f.window, kAXDocumentAttribute as String, "file:///wrong.logicx")
                    case "foreground_lost": f.b.setAttribute(f.app, kAXFrontmostAttribute as String, false)
                    default: Issue.record("Unknown late fault")
                    }
                    return [kAXPressAction as String]
                },
                setAttributeHandler: { [self] node, key, value in
                    if let selectedRegion, CFEqual(node, selectedRegion), key == kAXSelectedAttribute as String {
                        f.b.setAttribute(node, key, value)
                        return true
                    }
                    Issue.record("Parameter setter forbidden")
                    return false
                },
                performActionHandler: { [self] in action($0, $1) },
                performActionResultHandler: { [self] in action($0, $1) ? .success(()) : .failure(.init(raw: -25204)) })
            return .init(logicProPID: base.logicProPID, ax: ax,
                executeAppleScript: { _ in Issue.record("AppleScript forbidden"); return .error("forbidden") },
                onScreenWindowList: { [self] in
                    var windows: [[String: Any]] = [[kCGWindowOwnerPID as String: f.pid,
                        kCGWindowNumber as String: 291_999, kCGWindowLayer as String: 0]]
                    defer { lingeringWindow = false }
                    if open != nil || lingeringWindow { windows.append([kCGWindowOwnerPID as String: f.pid,
                        kCGWindowNumber as String: 291_998, kCGWindowLayer as String: LogicOnScreenWindows.popupMenuLevel]) }
                    return windows
                }, postPopupMenuEscape: { Issue.record("Escape forbidden") },
                focusedApplicationPID: base.focusedApplicationPID, observeFrontmost: base.observeFrontmost)
        }
        func write(_ destination: Int, expected: Int = 256, replacement: Bool = true, inverseID: String? = nil) async -> ChannelResult {
            let owner = AXMixerStripBinding.Binding(window: f.window, mixer: f.mixer,
                strip: f.strips[0], document: f.bundle.absoluteString)
            let gate = LogicMutationGate()
            guard let claim = gate.tryAcquire(operation: "logic_mixer.set_input_bus_verified") else {
                Issue.record("Fixture gate acquisition failed"); return .error("fixture")
            }
            defer { gate.release(claim) }
            let context = OperationTraceContext(mutationGateAcquired: true, ownsGate: { gate.stillOwns(claim) })
            return await OperationTraceContext.$current.withValue(context) {
              await AXMixerStripBinding.$current.withValue(owner) {
                await AccessibilityChannel.setInputBusVerified(params: ["destination": "bus:\(destination)",
                    "expected_current": "bus:\(expected)", "replace_existing": replacement ? "true" : "false"]
                    .merging(inverseID.map { ["inverse_id": $0] } ?? [:]) { _, new in new },
                    runtime: runtime, timing: .immediate)
              }
            }
        }
    }
    @Test(arguments: [1, 2])
    func interruptedInputReadClosesWithoutOpeningAnotherMenu(open: Int) async throws {
        let fixture = try Fixture()
        let clock = LateMenuClock()
        fixture.interruptClock = clock
        fixture.interruptOpen = open
        let reply = await OperationTraceContext.$current.withValue(clock.context) {
            await fixture.write(1)
        }
        let body = try #require(sharedJSONObject(reply.message))
        #expect(body["error"] as? String == "operation_timeout")
        #expect(fixture.popupReads == (open == 1 ? ["input"] : ["input", "output", "input"]))
        if open == 2 { #expect(body["popup_menu_state"] as? String == "closed") }
        #expect(fixture.leafPresses.isEmpty)
        #expect(fixture.open == nil)
    }

    @Test(arguments: [true, false])
    func verifiedInputFinishesRegionRestoration(restored: Bool) throws {
        var restorationCalls = 0
        let reply = AccessibilityChannel.finishVerifiedInput(["after": 6]) {
            restorationCalls += 1
            return restored
        }
        let body = try #require(sharedJSONObject(reply.message))
        #expect(body["state"] as? String == (restored ? "A" : "B"))
        let reported = try #require(body["region_selection_restored"] as? Bool)
        if restored {
            #expect(reported)
        } else {
            #expect(!reported)
        }
        #expect(body["after"] as? Int == 6)
    }

    @Test func noOpRechecksInputAfterOutputCancel() async throws {
        let f = try Fixture()
        f.lateFault = "foreign_input"
        let body = try #require(sharedJSONObject(await f.write(256).message))
        #expect(body["state"] as? String == "C")
        #expect(f.popupReads == ["input", "output", "input"])
        #expect(f.leafPresses.isEmpty)
    }

    @Test("The input redraws on its own Cancel and again on output Cancel")
    func inputRedrawsAcrossBothMenus() async throws {
        let f = try Fixture()
        f.redraws = 2
        let body = try #require(sharedJSONObject(await f.write(1).message))
        #expect(f.redraws == 0)
        #expect(body["state"] as? String == "A")
        #expect(f.leafPresses == [1])
    }

    @Test("Actual checked input changes and explicitly requested inverse", arguments: [1, 256])
    func writesOnlyTheExactOfferedInput(_ destination: Int) async throws {
        let f = try Fixture()
        f.currentBus = destination == 1 ? 256 : 1
        f.f.b.setAttribute(f.input, kAXDescriptionAttribute as String, "Bus \(f.currentBus)")
        let before = f.currentBus
        let body = try #require(sharedJSONObject(await f.write(destination, expected: before).message))
        #expect(body["state"] as? String == "A", "Actual input receipt: \(body)")
        let verified = try #require(body["verified"] as? Bool); #expect(verified)
        #expect(f.leafPresses == [destination])
        #expect(f.currentBus == destination)
        #expect(f.popupReads.filter { $0 == "output" }.count == 2,
            "Acquire checked physical output once before the write and once after, without a redundant pre-input popup")
        #expect(Array(f.popupReads.suffix(2)) == ["output", "input"],
            "The final checked input/renewal must follow the last output popup rather than be invalidated by it")
        let inverse = try #require(sharedJSONObject(await f.write(before, expected: destination).message))
        #expect(inverse["state"] as? String == "A")
        #expect(f.leafPresses == [destination, before])
        #expect(f.currentBus == before)
        #expect(f.open == nil)
    }
    @Test func unreadInputFormatDoesNotBlockTheCheckedWrite() async throws {
        let f = try Fixture()
        f.f.b.removeAttribute(f.f.modes[0], kAXValueAttribute as String)
        let body = try #require(sharedJSONObject(await f.write(1).message))
        #expect(body["state"] as? String == "A", "\(body)")
        #expect(body["dependency_check"] as? String == "unverified")
        #expect(f.leafPresses == [1])
    }

    @Test func returnedInputInverseIsBoundAndSingleUse() async throws {
        let f = try Fixture()
        let body = try #require(sharedJSONObject(await f.write(1).message))
        let inverse = try #require(body["inverse"] as? [String: Any])
        let params = try #require(inverse["params"] as? [String: Any])
        let token = try #require(params["inverse_id"] as? String)
        let restored = try #require(sharedJSONObject(await f.write(256, expected: 1, inverseID: token).message))
        #expect(restored["state"] as? String == "A")
        #expect(f.currentBus == 256)
        let forward = try #require(sharedJSONObject(await f.write(1).message))
        #expect(forward["state"] as? String == "A")
        let stale = try #require(sharedJSONObject(await f.write(256, expected: 1, inverseID: token).message))
        #expect(stale["state"] as? String == "C")
        #expect(f.leafPresses == [1, 256, 1])
    }

    @Test func koreanInputAliasWriterUsesCheckedBeforeAndActualAfter() async throws {
        let f = try Fixture(); f.koreanInputAlias = true; f.refreshInputMarks()
        for (destination, before) in [(1, 256), (256, 1)] {
            let body = try #require(sharedJSONObject(await f.write(destination, expected: before).message))
            #expect(body["state"] as? String == "A", "Actual input alias writer: \(body)")
            #expect(f.currentBus == destination)
            #expect(f.open == nil)
        }
        #expect(f.leafPresses == [1, 256])
    }

    @Test func ordinaryInputEffectCannotBecomeAPhysicalInitialization() async throws {
        let f = try Fixture()
        let pair = AccessibilityChannel.HeldSelectionAssociation.Pair(
            track: .init(window: f.f.window, header: f.f.headers[1], document: f.f.bundle.absoluteString, runtime: f.runtime),
            strip: .init(window: f.f.window, mixer: f.f.mixer, strip: f.f.strips[0], document: f.f.bundle.absoluteString))
        let result = await AXMixerStripBinding.$outputAssociation.withValue(pair) {
            await AccessibilityChannel.$inputChangeObserver.withValue({ proof in
                f.ordinaryEffectCurrent = proof.permits() && proof.before == .bus(256) && proof.creation == nil
                let unowned = AccessibilityChannel.ChangedInputObservation(original: proof.original, current: proof.current,
                    renewal: proof.renewal, control: proof.control, population: proof.population, sink: proof.sink,
                    before: .physical([1, 2]), after: proof.after, creation: nil, focus: proof.focus,
                    checkedAfter: proof.checkedAfter, sampledAt: proof.sampledAt, heldFocus: nil)
                f.unownedPhysicalEffectAccepted = unowned.permits()
            }) { await f.write(1) }
        }
        #expect(try #require(sharedJSONObject(result.message))["state"] as? String == "A")
        #expect(f.ordinaryEffectCurrent && !f.unownedPhysicalEffectAccepted)
        #expect(f.leafPresses == [1])
    }

    @Test func publicPhysicalExpectedInputStillRefusesBeforeNavigation() async throws {
        let f = try Fixture()
        let owner = AXMixerStripBinding.Binding(window: f.f.window, mixer: f.f.mixer,
            strip: f.f.strips[0], document: f.f.bundle.absoluteString)
        let result = await AXMixerStripBinding.$current.withValue(owner) {
            await AccessibilityChannel.setInputBusVerified(params: ["destination": "bus:1", "expected_current": "input:1-2",
                "replace_existing": "true"], runtime: f.runtime, timing: .immediate)
        }
        let body = try #require(sharedJSONObject(result.message))
        #expect(body["state"] as? String == "C" && body["error"] as? String == "invalid_params")
        #expect(f.inputOpens == 0 && f.leafPresses.isEmpty)
    }

    @Test func staleInputRestoresRegionClearedByCheckedRead() async throws {
        let fixture = try Fixture()
        let f = fixture.f, b = f.b
        let content = b.element(291_996), region = b.element(291_997)
        let children = AXHelpers.getChildren(f.window, runtime: f.logic.ax)
        let rail = try #require(children.first)
        b.setRole(rail, kAXGroupRole as String)
        b.setAttribute(rail, kAXDescriptionAttribute as String, "Tracks header")
        b.setAttribute(f.window, kAXPositionAttribute as String, axPoint(0, 0))
        b.setAttribute(f.window, kAXSizeAttribute as String, axSize(1200, 400))
        for (index, header) in f.headers.enumerated() {
            b.setAttribute(header, kAXPositionAttribute as String, axPoint(0, CGFloat(100 + index * 60)))
            b.setAttribute(header, kAXSizeAttribute as String, axSize(200, 40))
        }
        b.setChildren(f.window, children + [content])
        b.setRole(content, kAXGroupRole as String)
        b.setAttribute(content, kAXDescriptionAttribute as String, "Tracks contents")
        b.setChildren(content, [region])
        b.setRole(region, kAXLayoutItemRole as String)
        b.setAttribute(region, kAXDescriptionAttribute as String, "Visible MIDI Region")
        b.setAttribute(region, kAXHelpAttribute as String, "Region starts at 1 bars and ends at 2 bars, MIDI region.")
        b.setAttribute(region, kAXPositionAttribute as String, axPoint(240, 108))
        b.setAttribute(region, kAXSizeAttribute as String, axSize(320, 24))
        b.setAttribute(region, kAXSelectedAttribute as String, true)
        fixture.selectedRegion = region
        let priorTracks = f.headers.map { AXValueExtractors.extractSelectedState($0, runtime: fixture.runtime.ax) }
        let context = OperationTraceContext(menuRoute: "mixer.set_input_bus_verified")
        let result = await OperationTraceContext.$current.withValue(context) {
            await fixture.write(1, expected: 1)
        }
        let body = try #require(sharedJSONObject(result.message))
        #expect(body["error"] as? String == "stale_snapshot")
        #expect(fixture.inputOpens == 1)
        #expect(fixture.leafPresses.isEmpty)
        let attempted = try #require(body["write_attempted"] as? Bool)
        #expect(!attempted)
        let finalTracks = f.headers.map { AXValueExtractors.extractSelectedState($0, runtime: fixture.runtime.ax) }
        #expect(finalTracks == priorTracks)
        let selected = try #require(AXValueExtractors.extractSelectedState(region, runtime: fixture.runtime.ax))
        #expect(selected)
        let restored = try #require(body["region_selection_restored"] as? Bool)
        #expect(restored)
    }

    @Test("Replacement and actual current input must agree before a write", arguments: [false, true])
    func refusesMissingReplacementOrStaleBefore(_ stale: Bool) async throws {
        let f = try Fixture()
        let body = try #require(sharedJSONObject(await f.write(1, expected: stale ? 1 : 256, replacement: stale).message))
        #expect(body["state"] as? String == "C")
        #expect(f.leafPresses.isEmpty)
        #expect(f.currentBus == 256)
    }
    @Test("A destination press is not verified effect", arguments: [false, true])
    func withholdsStateAForIgnoredWriteOrConflictingAfter(_ conflict: Bool) async throws {
        let f = try Fixture(); f.noEffect = !conflict; f.conflictAfterWrite = conflict
        let body = try #require(sharedJSONObject(await f.write(1).message))
        #expect(body["state"] as? String != "A")
        #expect(f.leafPresses == [1], "Actual input receipt: \(body)")
        #expect(f.open == nil)
    }
    @Test("Opener acknowledgement is not authority; actual owned checked menus decide")
    func observesEffectAfterFailedOpenerAcknowledgement() async throws {
        let f = try Fixture(); f.failedWriterOpenAcknowledgement = true
        let body = try #require(sharedJSONObject(await f.write(1).message))
        #expect(body["state"] as? String == "A")
        #expect(f.leafPresses == [1])
        #expect(f.open == nil)
        #expect(body["popup_menu_state"] as? String == "closed" || body["popup_menu_state"] as? String == "dismissed")
    }
    /// 13.0.1, 12-29: the change was made and its menu was gone, but one read during the redraw failed and the answer was State B.
    @Test(arguments: [1, 2, 3])
    func aFailedReadAfterTheChoiceIsNoOpenMenu(_ failures: Int) async throws {
        let f = try Fixture(); f.failedReadsAfterChoice = failures
        let body = try #require(sharedJSONObject(await f.write(1).message))
        #expect(f.failedReadsAfterChoice == 0)
        #expect(f.leafPresses == [1])
        #expect(body["state"] as? String == "A", "\(body)")
        #expect(body["popup_menu_state"] as? String == "closed")
    }
    @Test(arguments: ["changed_mark", "disabled_leaf", "unread_enabled", "missing_mark"])
    func finalInputChoiceStillRequiresExpectedMarkAndEnabledLeaf(_ fault: String) async throws {
        let f = try Fixture()
        f.lateFault = fault
        let body = try #require(sharedJSONObject(await f.write(1).message))
        #expect(f.lateFaultObserved)
        #expect(body["state"] as? String == "C")
        #expect(f.leafPresses.isEmpty)
        #expect(f.open == nil)
    }

    @Test("Late destination, source, project and foreground changes cannot press a leaf",
          arguments: ["detached_leaf", "source_changed", "wrong_project", "foreground_lost"])
    func rejectsLateCustodyChange(_ fault: String) async throws {
        let f = try Fixture(); f.lateFault = fault
        let body = try #require(sharedJSONObject(await f.write(1).message))
        #expect(f.lateFaultObserved)
        #expect(body["state"] as? String == "C")
        #expect(f.leafPresses.isEmpty)
        #expect(f.currentBus == 256)
        if fault == "detached_leaf" {
            #expect(f.open == nil)
        } else {
            #expect(f.open != nil)
            #expect(body["popup_menu_state"] as? String == "custody_lost")
        }
    }
    @Test("Stable original sources still require exact owned popup focus",
          arguments: ["foreign_editor", "owned_search", "owned_search_no_focused_window"])
    func stableSourceCannotWriteFromForeignEditor(_ fault: String) async throws {
        let f = try Fixture(); f.writerFocusFault = fault
        let body = try #require(sharedJSONObject(await f.write(1).message))
        if fault.hasPrefix("owned_search") {
            #expect(body["state"] as? String == "A"); #expect(f.leafPresses == [1])
        } else {
            #expect(body["state"] as? String == "C"); #expect(f.leafPresses.isEmpty)
            #expect(f.currentBus == 256)
        }
    }
    @Test("Cancel capability lookup cannot authorize cleanup after project revocation")
    func refusesLateWrongProjectCleanup() async throws {
        let f = try Fixture(); f.failedWriterOpenAcknowledgement = true; f.lateFault = "cancel_wrong_project"
        f.f.b.setAttribute(f.one, kAXTitleAttribute as String, "Bus 2 ← Sender")
        let body = try #require(sharedJSONObject(await f.write(1).message))
        #expect(f.lateFaultObserved)
        #expect(f.leafPresses.isEmpty)
        #expect(f.open != nil)
        #expect(body["popup_menu_state"] as? String == "custody_lost")
    }
    @Test("The registered input writer reaches the exact physical reference under the real gate")
    func registeredInputWriterUsesPhysicalReference() async throws {
        let spec = try #require(OperationRegistry.spec(tool: "logic_mixer", command: "set_input_bus_verified"))
        #expect(spec.mutability == .mutating)
        #expect(spec.target == .acceptsStableTarget)
        let handler = try #require(OperationHandlerRegistry.handler(tool: "logic_mixer", command: "set_input_bus_verified"))
        let f = try Fixture(), cache = StateCache(), registry = TargetRegistry(), router = ChannelRouter()
        let channel = f.f.channel(logicOverride: f.runtime)
        await router.register(channel)
        let poller = StatePoller(axChannel: channel, cache: cache,
            runtime: .init(hasVisibleWindow: { true }, dialogPresent: { false }, blockingDialogInfo: { nil },
                projectFileReader: .unavailable, keyboardFocus: { .notTextEditing }))
        #expect(await poller.refreshNow())
        let mixer = try await ResourceHandlers.read(uri: "logic://mixer", cache: cache, router: router,
            targetRegistry: registry, fileReader: .unavailable)
        let rows = try #require(sharedJSONObject(sharedResourceText(mixer))?["strips"] as? [[String: Any]])
        var target: String?
        for reference in rows.compactMap({ $0["mixer_strip_ref"] as? String }) {
            if let physical = await registry.resolve(.init(rawValue: reference))?.physicalMixerStrip,
               CFEqual(physical.strip, f.f.strips[0]) { target = reference }
        }
        let reference = try #require(target)
        let dependencies = HandlerDependencies(router: router, cache: cache, targetRegistry: registry, poller: poller,
            dialogPresent: { false }, supportBundleExporter: nil, mutationGate: LogicMutationGate(),
            liveTrackNames: { [0: "A", 1: "B"] }, projectFileReader: .unavailable, verifiedGate: VerifiedOpGate())
        let params: [String: Value] = ["target_ref": .string(reference),
            "destination": .object(["kind": "bus", "number": .int(1)]),
            "expected_current": .object(["kind": "bus", "number": .int(256)]), "replace_existing": .bool(true)]
        let result = await LogicProServer.runWithDeadline(tool: "logic_mixer", command: "set_input_bus_verified",
            commandParams: params, mutationGate: dependencies.mutationGate) {
            await FeatureFlags.withAdr002TargetRefForTests(true) { await handler(dependencies, params) }
        }
        let body = try #require(sharedJSONObject(sharedToolText(result)))
        #expect(body["state"] as? String == "A", "Actual registered response: \(body)")
        #expect(f.leafPresses == [1])
        #expect(f.open == nil)
        #expect(dependencies.mutationGate?.currentOperation() == nil)
        for extra in ["track", "index", "values"] {
            var invalid = params; invalid[extra] = .int(0)
            let rejected = await FeatureFlags.withAdr002TargetRefForTests(true) { await handler(dependencies, invalid) }
            #expect(sharedJSONObject(sharedToolText(rejected))?["state"] as? String == "C")
            #expect(f.leafPresses == [1])
        }
    }
}
