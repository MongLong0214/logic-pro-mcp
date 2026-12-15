@preconcurrency import ApplicationServices
import Foundation
import MCP
import Testing
@testable import LogicProMCP

/// Actual readers, registry issuance, dispatch and AX writes over injected elements only.
@Suite("#291 physical Mixer references", .serialized)
struct Issue291PhysicalStripReferenceTests {
    private final class Once: @unchecked Sendable {
        private let lock = NSLock()
        private var fired = false
        func take() -> Bool { lock.withLock { if fired { return false }; fired = true; return true } }
    }
    final class Fixture: @unchecked Sendable {
        let b = FakeAXRuntimeBuilder()
        let pid: pid_t = 2_910_900
        let bundle: URL
        let app: AXUIElement
        let window: AXUIElement
        let mixer: AXUIElement
        let headers: [AXUIElement]
        let strips: [AXUIElement]
        let headerVolumes: [AXUIElement]
        let headerPans: [AXUIElement]
        let volumes: [AXUIElement]
        let pans: [AXUIElement]
        let outputs: [AXUIElement]
        let root: AXUIElement
        let pair: AXUIElement
        private var currentStrips: [AXUIElement]
        private var openedSlot: AXUIElement?
        var reportedProjectPath: String?
        var onAttributeRead: (@Sendable (AXUIElement, String) -> Void)?
        var attributeReadResult: (@Sendable (AXUIElement, String) -> Result<AnyObject?, AXHelpers.AXStatusError>?)?
        var childrenReadResult: (@Sendable (AXUIElement) -> Result<[AXUIElement], AXHelpers.AXStatusError>?)?
        var onChildrenResultRead: (@Sendable (AXUIElement) -> Void)?
        var onActionNamesRead: (@Sendable (AXUIElement) -> Void)?
        var outputPressFailure: AXHelpers.AXStatusError?
        var outputPressOpensMenu = true
        var outputLeafLabel = "Output 3-4"
        var outputMenuWrapper: AXUIElement?
        var popupFrame: CGRect?
        var popupWindowsOverride: [[String: Any]]?
        var outputHitTest: (@Sendable (AXUIElement, CGPoint) -> Result<AXUIElement?, AXHelpers.AXStatusError>)?
        var typeLabelReplacementCount = 0
        private(set) var mutations: [(AXUIElement, String)] = []

        init(aux: Bool = false, duplicateNames: Bool = false, secondAux: Bool = false) throws {
            let builder = b
            let stripCount = secondAux ? 4 : (aux ? 3 : 2)
            bundle = FileManager.default.temporaryDirectory
                .appendingPathComponent("lpm291-physical-\(UUID().uuidString).logicx", isDirectory: true)
            try FileManager.default.createDirectory(at: bundle, withIntermediateDirectories: false)
            app = b.element(2_910_000); window = b.element(2_910_001)
            mixer = b.element(2_910_002)
            let rail = b.element(2_910_003)
            headers = [b.element(2_910_010), b.element(2_910_020)]
            headerVolumes = [b.element(2_910_011), b.element(2_910_021)]
            headerPans = [b.element(2_910_012), b.element(2_910_022)]
            strips = (0..<stripCount).map { builder.element(2_910_100 + $0 * 10) }
            volumes = (0..<stripCount).map { builder.element(2_910_101 + $0 * 10) }
            pans = (0..<stripCount).map { builder.element(2_910_102 + $0 * 10) }
            outputs = (0..<stripCount).map { builder.element(2_910_103 + $0 * 10) }
            root = b.element(2_910_200); pair = b.element(2_910_201)
            currentStrips = strips
            b.setRole(app, kAXApplicationRole as String)
            b.setRole(window, kAXWindowRole as String)
            b.setAttribute(window, kAXTitleAttribute as String, "Session - Tracks")
            b.setAttribute(window, kAXDocumentAttribute as String, bundle.absoluteString)
            b.setAttribute(app, kAXMainWindowAttribute as String, window)
            b.setAttribute(app, kAXWindowsAttribute as String, [window])
            b.setAttribute(app, kAXFocusedWindowAttribute as String, window)
            b.setAttribute(app, kAXFocusedUIElementAttribute as String, window)
            b.setRole(rail, kAXListRole as String)
            b.setAttribute(rail, kAXIdentifierAttribute as String, "Track Headers")
            for i in headers.indices {
                b.setRole(headers[i], kAXLayoutItemRole as String)
                b.setAttribute(headers[i], kAXTitleAttribute as String, duplicateNames ? "Same" : ["A", "B"][i])
                b.setAttribute(headers[i], kAXSelectedAttribute as String, false)
                slider(headerVolumes[i], value: 100, min: 0, max: 233, description: "Volume")
                slider(headerPans[i], value: 63.5, min: 0, max: 127, description: "")
                let indicator = b.element(2_910_030 + i)
                b.setRole(indicator, "AXValueIndicator")
                b.setAttribute(indicator, kAXDescriptionAttribute as String, "0 Pan")
                b.setChildren(headerPans[i], [indicator])
                b.setChildren(headers[i], [headerVolumes[i], headerPans[i]])
            }
            b.setChildren(rail, headers)
            b.setNamedContainer(mixer, role: "AXLayoutArea", description: "Mixer", x: 0, y: 100, width: 400, height: 400)
            for i in strips.indices {
                b.setRole(strips[i], kAXLayoutItemRole as String)
                b.setFrame(strips[i], x: CGFloat(i * 80), y: 100, width: 80, height: 400)
                let name = b.element(2_910_104 + i * 10)
                b.setRole(name, kAXTextFieldRole as String)
                b.setAttribute(name, kAXDescriptionAttribute as String, "Name")
                b.setAttribute(name, kAXValueAttribute as String, duplicateNames ? "Same" : ["B", "A", "Aux", "Aux 2"][i])
                b.setChildren(name, [])
                slider(volumes[i], value: 100, min: 0, max: 233, description: "Volume")
                slider(pans[i], value: 0, min: -64, max: 63, description: "")
                let indicator = b.element(2_910_105 + i * 10)
                b.setRole(indicator, "AXValueIndicator")
                b.setAttribute(indicator, kAXDescriptionAttribute as String, "0 Pan")
                b.setChildren(pans[i], [indicator])
                b.setButton(outputs[i], description: "Stereo Output",
                            help: "Output slot. Choose the channel strip output.",
                            x: CGFloat(i * 80), y: 150, width: 60, height: 20)
                b.setChildren(outputs[i], [])
                b.setChildren(strips[i], [name, outputs[i], volumes[i], pans[i]])
            }
            b.setChildren(mixer, strips)
            let bar = b.element(2_910_300)
            b.setRole(bar, kAXGroupRole as String)
            b.setAttribute(bar, kAXDescriptionAttribute as String, "Control Bar")
            let buttons = [b.element(2_910_301), b.element(2_910_302)]
            for (button, name) in zip(buttons, ["Play", "Record"]) {
                b.setRole(button, kAXCheckBoxRole as String)
                b.setAttribute(button, kAXDescriptionAttribute as String, name)
                b.setAttribute(button, kAXValueAttribute as String, 0)
                b.setChildren(button, [])
            }
            b.setChildren(bar, buttons)
            b.setChildren(window, [rail, bar, mixer])
            b.setRole(root, kAXMenuRole as String)
            let parent = b.element(2_910_202); let submenu = b.element(2_910_203)
            b.setRole(parent, kAXMenuItemRole as String)
            b.setAttribute(parent, kAXTitleAttribute as String, "Output")
            b.setAttribute(parent, kAXEnabledAttribute as String, true)
            b.setRole(submenu, kAXMenuRole as String)
            b.setRole(pair, kAXMenuItemRole as String)
            b.setAttribute(pair, kAXTitleAttribute as String, "Output 3-4")
            b.setAttribute(pair, kAXEnabledAttribute as String, true)
            b.setChildren(pair, []); b.setChildren(submenu, [pair])
            b.setChildren(parent, [submenu]); b.setChildren(root, [parent])
            b.setActionNames(root, [kAXCancelAction as String])
        }

        deinit { try? FileManager.default.removeItem(at: bundle) }

        private func slider(_ element: AXUIElement, value: Double, min: Double, max: Double, description: String) {
            b.setRole(element, kAXSliderRole as String)
            b.setAttribute(element, kAXDescriptionAttribute as String, description)
            b.setAttribute(element, kAXValueAttribute as String, value)
            b.setAttribute(element, kAXMinValueAttribute as String, min)
            b.setAttribute(element, kAXMaxValueAttribute as String, max)
            b.setAttributeSettable(element, kAXValueAttribute as String, true)
            b.setChildren(element, [])
        }

        func reorder(_ order: [Int]) {
            currentStrips = order.map { strips[$0] }
            b.setChildren(mixer, currentStrips)
        }

        func value(_ element: AXUIElement) -> Double? {
            (b.attributeValue(element, kAXValueAttribute as String) as? NSNumber)?.doubleValue
                ?? b.attributeValue(element, kAXValueAttribute as String) as? Double
        }

        private func action(_ element: AXUIElement, _ action: String) -> Bool {
            mutations.append((element, action))
            if action == kAXCancelAction as String, CFEqual(element, root) {
                openedSlot = nil; b.setChildren(mixer, currentStrips); return true
            }
            if action == kAXPressAction as String {
                if outputs.contains(where: { CFEqual($0, element) }) {
                    if !outputPressOpensMenu { return false }
                    openedSlot = element
                    if let outputMenuWrapper { b.setChildren(outputMenuWrapper, [root]) }
                    else { b.setChildren(mixer, currentStrips + [root]) }
                    return true
                }
                if CFEqual(element, pair), let slot = openedSlot {
                    b.setAttribute(slot, kAXDescriptionAttribute as String, outputLeafLabel)
                    openedSlot = nil; b.setChildren(mixer, currentStrips); return true
                }
            }
            let delta: Double = action == kAXIncrementAction as String ? 10 : (action == kAXDecrementAction as String ? -10 : 0)
            if delta != 0, let old = value(element) {
                let lo = b.attributeValue(element, kAXMinValueAttribute as String) as? Double ?? -1e9
                let hi = b.attributeValue(element, kAXMaxValueAttribute as String) as? Double ?? 1e9
                b.setAttribute(element, kAXValueAttribute as String, Swift.min(Swift.max(old + delta, lo), hi))
                return true
            }
            Issue.record("unexpected injected AX action \(action)"); return false
        }

        var logic: AXLogicProElements.Runtime {
            let ax = b.makeAXRuntime(appElement: app, attributeValueHandler: { [self] element, attribute in
                onAttributeRead?(element, attribute)
                if let result = attributeReadResult?(element, attribute) {
                    switch result {
                    case .success(let value): return .some(value)
                    case .failure: return .some(nil)
                    }
                }
                return nil
            }, attributeValueResultHandler: { [self] in attributeReadResult?($0, $1) },
            childrenHandler: { [self] element in
                guard let result = childrenReadResult?(element) else { return nil }
                switch result {
                case .success(let children): return children
                case .failure: return []
                }
            },
            childrenResultHandler: { [self] element in
                onChildrenResultRead?(element)
                return childrenReadResult?(element)
            },
            actionNamesHandler: { [self] element in onActionNamesRead?(element); return nil },
            setAttributeHandler: { [self] element, attribute, raw in
                mutations.append((element, attribute))
                guard attribute == kAXValueAttribute as String, let old = value(element), let requested = raw as? NSNumber else {
                    Issue.record("unexpected injected AX setter"); return false
                }
                let target = requested.doubleValue
                b.setAttribute(element, attribute, old + (target > old ? 1 : (target < old ? -1 : 0)))
                return true
            }, performActionHandler: { [self] in action($0, $1) },
            performActionResultHandler: { [self] element, requestedAction in
                if requestedAction == kAXPressAction as String, outputs.contains(where: { CFEqual($0, element) }),
                   let failure = outputPressFailure {
                    _ = action(element, requestedAction)
                    return .failure(failure)
                }
                return action(element, requestedAction) ? .success(()) : .failure(.init(raw: AXError.failure.rawValue))
            }, elementAtPosition: { [self] app, point in
                outputHitTest?(app, point) ?? .success(nil)
            }, executeAppleScript: { _ in Issue.record("AX AppleScript forbidden"); return .error("forbidden") })
            return AXLogicProElements.Runtime(
                logicProPID: { [self] in pid }, ax: ax,
                executeAppleScript: { _ in Issue.record("AppleScript forbidden"); return .error("forbidden") },
                executeAppleScriptWithTimeout: { _, _ in Issue.record("timed AppleScript forbidden"); return .error("forbidden") },
                onScreenWindowList: { [self] in
                    if let popupWindowsOverride { return popupWindowsOverride }
                    var windows: [[String: Any]] = [[kCGWindowOwnerPID as String: pid,
                        kCGWindowNumber as String: 291_900, kCGWindowLayer as String: 0]]
                    if openedSlot != nil {
                        var popup: [String: Any] = [kCGWindowOwnerPID as String: pid,
                            kCGWindowNumber as String: 291_901, kCGWindowLayer as String: LogicOnScreenWindows.popupMenuLevel]
                        if let popupFrame { popup[kCGWindowBounds as String] = popupFrame.dictionaryRepresentation }
                        windows.append(popup)
                    }
                    return windows
                },
                postPopupMenuEscape: { Issue.record("Escape forbidden") },
                focusedApplicationPID: { [self] in pid },
                observeFrontmost: { [self] in .init(reason: .logicOwnsKeyboard, keyboardOwnerPID: pid,
                    keyboardOwnerBundleID: "com.apple.logic10", keyboardWindowLayer: 0,
                    focusedApplicationPID: pid, focusRead: .read) }
            )
        }

        func channel(typedMixer: Bool = true, typedUnread: Bool = false,
                     logicOverride: AXLogicProElements.Runtime? = nil,
                     onJSONMixerRead: @escaping @Sendable () -> Void = {}) -> AccessibilityChannel {
            let runtime = logicOverride ?? logic
            let typed: (@Sendable (@escaping @Sendable () -> Bool) -> (states: [ChannelStripState]?, yielded: Bool))?
            if typedMixer {
                typed = { stop in typedUnread ? (nil, false) : AccessibilityChannel.defaultGetMixerStates(runtime: runtime, stoppingWhen: stop) }
            } else { typed = nil }
            return AccessibilityChannel(runtime: .init(
                isTrusted: { true }, isLogicProRunning: { true }, hasVisibleWindow: { true },
                appRoot: { [self] in app }, transportState: { .success("{}") },
                toggleTransportButton: { _ in Issue.record("transport action forbidden"); return .error("forbidden") },
                toggleStepInputKeyboard: { Issue.record("keyboard action forbidden"); return .error("forbidden") },
                setTempo: { _ in Issue.record("tempo forbidden"); return .error("forbidden") },
                setCycleRange: { _ in Issue.record("cycle forbidden"); return .error("forbidden") },
                tracks: { AccessibilityChannel.defaultGetTracks(runtime: runtime) },
                trackStates: { AccessibilityChannel.defaultGetTrackStates(runtime: runtime) },
                trackStatesStopping: { AccessibilityChannel.defaultGetTrackStates(runtime: runtime, stoppingWhen: $0) },
                selectedTrack: { AccessibilityChannel.defaultGetSelectedTrack(runtime: runtime) },
                selectTrack: { _ in Issue.record("select forbidden"); return .error("forbidden") },
                setTrackToggle: { _, _ in Issue.record("toggle forbidden"); return .error("forbidden") },
                renameTrack: { _ in Issue.record("rename forbidden"); return .error("forbidden") },
                sortTracks: { _ in Issue.record("sort forbidden"); return .error("forbidden") },
                mixerState: { onJSONMixerRead(); return AccessibilityChannel.defaultGetMixerState(runtime: runtime) },
                mixerStates: typed,
                channelStrip: { AccessibilityChannel.defaultGetChannelStrip(params: $0, runtime: runtime) },
                setMixerValue: { AccessibilityChannel.defaultSetMixerValue(params: $0, target: $1, runtime: runtime) },
                projectInfo: { [self] in AccessibilityChannel.encodeResult(ProjectInfo(name: "Session", filePath: reportedProjectPath ?? bundle.path)) },
                markers: { .success("[]") },
                openMarkerList: { Issue.record("marker forbidden"); return .error("forbidden") },
                createMarker: { _ in Issue.record("marker forbidden"); return .error("forbidden") },
                renameMarker: { _ in Issue.record("marker forbidden"); return .error("forbidden") },
                deleteMarker: { _ in Issue.record("marker forbidden"); return .error("forbidden") },
                importMIDIFile: { _ in Issue.record("import forbidden"); return .error("forbidden") },
                confirmNewTrackDialog: { Issue.record("Return forbidden") }, canPostEvents: { false }, logicRuntime: runtime
            ))
        }
    }

    @Test("Physical Mixer binding canonicalizes only local AXDocument file URLs")
    func physicalMixerBindingUsesCanonicalLocalProjectPath() async throws {
        let sandbox = URL(fileURLWithPath: "/tmp", isDirectory: true)
            .appendingPathComponent("lpm291-project-path-\(UUID().uuidString)", isDirectory: true)
        let project = sandbox.appendingPathComponent("qualification.logicx", isDirectory: true)
        let otherProject = sandbox.appendingPathComponent("other.logicx", isDirectory: true)
        let projectAlias = sandbox.appendingPathComponent("qualification-alias.logicx", isDirectory: true)
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: otherProject, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: projectAlias, withDestinationURL: project)
        defer { try? FileManager.default.removeItem(at: sandbox) }

        let expectedPath = project.standardizedFileURL.path
        let privatePath = "/private\(project.path)"
        let otherPrivatePath = "/private\(otherProject.path)"
        let builder = FakeAXRuntimeBuilder()
        let window = builder.element(2_919_700)
        let mixer = builder.element(2_919_701)
        let strip = builder.element(2_919_702)

        func binding(document: String) -> AXMixerStripBinding.Binding {
            AXMixerStripBinding.Binding(window: window, mixer: mixer, strip: strip, document: document)
        }
        func bind(document: String) async -> TargetReference? {
            let registry = TargetRegistry()
            let snapshot = await registry.currentSnapshot
            let projectDescriptor = TargetDescriptor.project(
                name: "Qualification", filePath: expectedPath, epoch: snapshot.projectEpoch
            )
            _ = await registry.bind(
                kind: .project, descriptor: projectDescriptor, fingerprint: projectDescriptor.fingerprint
            )
            let stripDescriptor = TargetDescriptor(trackIndex: 0, trackName: "Stereo Output")
            return await registry.bind(
                kind: .mixerStrip,
                descriptor: stripDescriptor,
                fingerprint: stripDescriptor.fingerprint,
                snapshot: snapshot,
                physicalMixerStrip: binding(document: document)
            )
        }

        let localDocuments = [
            URL(fileURLWithPath: privatePath, isDirectory: true).absoluteString,
            "file://localhost\(privatePath)/",
            projectAlias.absoluteString,
        ]
        for document in localDocuments {
            #expect(binding(document: document).projectPath == expectedPath)
            #expect(await bind(document: document) != nil)
        }

        let wrongPath = URL(fileURLWithPath: otherPrivatePath, isDirectory: true).absoluteString
        #expect(binding(document: wrongPath).projectPath != expectedPath)
        #expect(await bind(document: wrongPath) == nil)

        for document in [
            "https://localhost\(expectedPath)",
            "file://foreign.invalid\(expectedPath)",
            "file://user@localhost\(expectedPath)",
            "file://user:secret@localhost\(expectedPath)",
            "file://localhost:99\(expectedPath)",
            "file://localhost\(expectedPath)?scope=other",
            "file://localhost\(expectedPath)#other",
        ] {
            #expect(binding(document: document).projectPath == nil)
            #expect(await bind(document: document) == nil)
        }
    }

    @Test("A held No Output source recovers only through its owned checked popup and current source",
          arguments: ["owned", "legacy", "missing_expected", "other_destination", "missing_press",
                      "label_changed_at_capability", "contradictory_check", "late_source_label",
                      "late_document", "late_transport", "late_slot", "late_popup", "disabled_leaf"])
    func physicalNoOutputRecoveryUsesOwnedNativePopup(fault: String) async throws {
        let f = try Fixture()
        let wrapper = f.b.element(2_919_980), noOutput = f.b.element(2_919_981)
        f.b.setAttribute(f.app, kAXFrontmostAttribute as String, true)
        f.b.setRole(wrapper, kAXPopUpButtonRole as String)
        f.b.setAttribute(wrapper, kAXParentAttribute as String, f.mixer)
        f.b.setAttribute(wrapper, kAXWindowAttribute as String, f.window)
        f.b.setRole(noOutput, kAXMenuItemRole as String)
        f.b.setAttribute(noOutput, kAXTitleAttribute as String, "No Output")
        f.b.setAttribute(noOutput, "AXMenuItemMarkChar", "✓")
        f.b.setChildren(noOutput, [])
        let readBranches = try f.logic.ax.childrenResult?(f.root).get()
        let branches = try #require(readBranches)
        f.b.setChildren(f.root, [noOutput] + branches)
        f.b.setAttribute(f.outputs[0], kAXDescriptionAttribute as String, "No Output")
        f.b.setAttribute(f.pair, kAXTitleAttribute as String, "Stereo Output")
        f.outputLeafLabel = "Stereo Output"
        f.b.setActionNames(f.outputs[0], [kAXPressAction as String])
        f.b.setFrame(f.root, x: 20, y: 100, width: 230, height: 175)
        f.outputMenuWrapper = wrapper
        f.popupFrame = CGRect(x: 20, y: 100, width: 230, height: 175)
        f.outputPressFailure = .init(raw: AXError.cannotComplete.rawValue)
        f.outputHitTest = { app, _ in
            #expect(CFEqual(app, f.app))
            return .success(noOutput)
        }
        if fault == "missing_press" { f.b.setActionNames(f.outputs[0], []) }
        if fault == "contradictory_check" { f.b.setAttribute(f.pair, "AXMenuItemMarkChar", "✓") }
        if fault == "label_changed_at_capability" {
            f.onActionNamesRead = { node in
                if CFEqual(node, f.outputs[0]) {
                    f.b.setAttribute(node, kAXDescriptionAttribute as String, "Bus 1")
                }
            }
        }
        f.onAttributeRead = { node, attribute in
            guard CFEqual(node, f.pair), attribute == kAXEnabledAttribute as String else { return }
            switch fault {
            case "late_source_label": f.b.setAttribute(f.outputs[0], kAXDescriptionAttribute as String, "Bus 1")
            case "late_document": f.b.setAttribute(f.window, kAXDocumentAttribute as String, "file:///wrong.logicx")
            case "late_transport": f.b.setAttribute(f.b.element(2_910_301), kAXValueAttribute as String, 1)
            case "late_popup": f.b.setAttribute(wrapper, kAXWindowAttribute as String, f.b.element(2_919_982))
            case "disabled_leaf": f.b.setAttribute(f.pair, kAXEnabledAttribute as String, false)
            case "late_slot":
                let slot = f.b.element(2_919_983)
                f.b.setButton(slot, description: "No Output", help: "Output slot.", x: 0, y: 150, width: 60, height: 20)
                f.b.setChildren(f.strips[0], f.logic.ax.children(f.strips[0]).map { CFEqual($0, f.outputs[0]) ? slot : $0 })
            default: break
            }
        }
        let binding = AXMixerStripBinding.Binding(window: f.window, mixer: f.mixer,
            strip: f.strips[0], document: f.bundle.absoluteString)
        let params = ["index": "0",
            "destination": fault == "other_destination" ? OutputAssignment.physical(3, 4).token : OutputAssignment.stereoOutput.token]
            .merging(fault == "missing_expected" ? [:] : ["expected_current": OutputAssignment.noOutput.token]) { _, value in value }
        let reading = await AXMixerStripBinding.$current.withValue(fault == "legacy" ? nil : binding) {
            await AccessibilityChannel.setOutputVerified(params: params, runtime: f.logic, timing: .immediate,
                popupCleaner: { _ in
                    Issue.record("A native popup must not use generic cleanup")
                    return .couldNotDismiss(initialPopupCount: 1, remainingPopupCount: 1)
                })
        }
        let body = try #require(sharedJSONObject(reading.message))
        let attempted = try #require(body["write_attempted"] as? Bool)
        if fault != "owned" {
            #expect(body["state"] as? String == "C")
            #expect(!attempted)
            #expect(f.mutations.allSatisfy { (CFEqual($0.0, f.outputs[0]) && $0.1 == kAXPressAction as String)
                || (CFEqual($0.0, f.root) && $0.1 == kAXCancelAction as String) })
            if ["legacy", "missing_expected", "other_destination", "missing_press", "label_changed_at_capability"].contains(fault) {
                #expect(f.mutations.isEmpty)
            }
            return
        }
        #expect(body["state"] as? String == "A")
        #expect((body["before"] as? [String: Any])?["kind"] as? String == "no_output")
        #expect((body["after"] as? [String: Any])?["kind"] as? String == "stereo_output")
        #expect(attempted)
        #expect(f.mutations.count == 2)
        let firstAction = try #require(f.mutations.first)
        let lastAction = try #require(f.mutations.last)
        #expect(CFEqual(firstAction.0, f.outputs[0]))
        #expect(CFEqual(lastAction.0, f.pair))
    }

    @Test("An explicit held Stereo Output source can choose the unique No Output leaf without legacy or canonical admission",
          arguments: ["owned", "legacy", "missing_expected", "wrong_before", "canonical", "missing_leaf", "duplicate_leaf", "disabled_leaf",
                      "late_leaf_retired", "late_second_popup", "late_root_owner"])
    func physicalNoOutputDestinationRequiresItsOwnSafeRecoveryContract(fault: String) async throws {
        let f = try Fixture()
        f.b.setAttribute(f.app, kAXFrontmostAttribute as String, true)
        let echo = f.b.element(2_919_984), stereo = f.b.element(2_919_985)
        let parent = f.b.element(2_910_202), submenu = f.b.element(2_910_203)
        for row in [echo, stereo] {
            f.b.setRole(row, kAXMenuItemRole as String)
            f.b.setAttribute(row, kAXTitleAttribute as String, "Stereo Output")
            f.b.setAttribute(row, "AXMenuItemMarkChar", "✓")
            f.b.setChildren(row, [])
        }
        f.b.setChildren(submenu, [stereo])
        f.b.setChildren(parent, [submenu])
        f.b.setAttribute(f.pair, kAXTitleAttribute as String, "No Output")
        f.b.setChildren(f.root, [echo, f.pair, parent])
        f.b.setActionNames(f.outputs[0], [kAXPressAction as String])
        f.outputLeafLabel = "No Output"
        if fault == "wrong_before" { f.b.setAttribute(f.outputs[0], kAXDescriptionAttribute as String, "Bus 1") }
        if fault == "missing_leaf" { f.b.setChildren(f.root, [echo, parent]) }
        if fault == "disabled_leaf" { f.b.setAttribute(f.pair, kAXEnabledAttribute as String, false) }
        if fault == "duplicate_leaf" {
            let duplicate = f.b.element(2_919_986)
            f.b.setRole(duplicate, kAXMenuItemRole as String)
            f.b.setAttribute(duplicate, kAXTitleAttribute as String, "No Output")
            f.b.setChildren(duplicate, [])
            f.b.setChildren(f.root, [echo, f.pair, duplicate, parent])
        }
        f.onAttributeRead = { element, attribute in
            guard CFEqual(element, f.pair), attribute == kAXEnabledAttribute as String else { return }
            f.onAttributeRead = nil
            if fault == "late_leaf_retired" {
                let replacement = f.b.element(2_919_987)
                f.b.setRole(replacement, kAXMenuItemRole as String)
                f.b.setAttribute(replacement, kAXTitleAttribute as String, "No Output")
                f.b.setAttribute(replacement, kAXEnabledAttribute as String, true)
                f.b.setChildren(replacement, [])
                f.b.setChildren(f.root, [echo, replacement, parent])
            } else if fault == "late_second_popup" {
                let foreign = f.b.element(2_919_988)
                f.b.setRole(foreign, kAXMenuRole as String)
                f.b.setChildren(foreign, [])
                f.b.setChildren(f.mixer, f.strips + [f.root, foreign])
            } else if fault == "late_root_owner" {
                f.b.setAttribute(f.root, kAXParentAttribute as String, f.b.element(2_919_989))
            }
        }
        let binding = AXMixerStripBinding.Binding(window: f.window, mixer: f.mixer,
            strip: f.strips[0], document: f.bundle.absoluteString)
        let params = ["index": "0", "destination": OutputAssignment.noOutput.token]
            .merging(fault == "missing_expected" ? [:] : ["expected_current": OutputAssignment.stereoOutput.token]) { _, value in value }
        let permission: (@Sendable (AXUIElement) -> Bool)?
        if fault == "canonical" { permission = { (_: AXUIElement) -> Bool in true } }
        else { permission = nil }
        let reading = await ApprovedSessionRepair.$outputLeafPermission.withValue(permission) {
            await AXMixerStripBinding.$current.withValue(fault == "legacy" ? nil : binding) {
                await AccessibilityChannel.setOutputVerified(params: params, runtime: f.logic, timing: .immediate,
                    popupCleaner: { runtime in
                        _ = AXHelpers.performActionResult(f.root, kAXCancelAction as String, runtime: runtime.ax)
                        return .dismissed
                    })
            }
        }
        let body = try #require(sharedJSONObject(reading.message))
        if fault != "owned" {
            #expect(body["state"] as? String == "C")
            if let attempted = body["write_attempted"] as? Bool { #expect(!attempted) }
            #expect(!f.mutations.contains { CFEqual($0.0, f.pair) })
            if ["legacy", "missing_expected", "wrong_before", "canonical"].contains(fault) { #expect(f.mutations.isEmpty) }
            return
        }
        #expect(body["state"] as? String == "A")
        #expect((body["before"] as? [String: Any])?["kind"] as? String == "stereo_output")
        #expect((body["after"] as? [String: Any])?["kind"] as? String == "no_output")
        #expect(body["menu_path"] as? [String] == ["No Output"])
        let attempted = try #require(body["write_attempted"] as? Bool)
        #expect(attempted)
        #expect(f.mutations.count == 2)
        let lastAction = try #require(f.mutations.last)
        #expect(CFEqual(lastAction.0, f.pair))
    }

    private func publish(_ fixture: Fixture, background: Bool = false, tracksFirst: Bool = false) async throws -> (StateCache, TargetRegistry, ChannelRouter, [[String: Any]]) {
        let cache = StateCache(); let registry = TargetRegistry(); let router = ChannelRouter()
        let channel = fixture.channel(); await router.register(channel)
        let poller = StatePoller(axChannel: channel, cache: cache,
            runtime: .init(hasVisibleWindow: { true }, dialogPresent: { false }, blockingDialogInfo: { nil },
                           projectFileReader: .unavailable, keyboardFocus: { .notTextEditing }))
        if background {
            #expect(await poller.refreshNow())
        } else {
            let gate = LogicMutationGate()
            let deps = HandlerDependencies(router: router, cache: cache, targetRegistry: registry, poller: poller,
                dialogPresent: { false }, supportBundleExporter: nil, mutationGate: gate,
                liveTrackNames: { [0: "A", 1: "B"] }, projectFileReader: .unavailable, verifiedGate: VerifiedOpGate())
            let handler = try #require(OperationHandlerRegistry.handler(tool: "logic_project", command: "inspect_session"))
            let params: [String: Value] = ["domains": .array([.string("tracks"), .string("strips")]), "allow_ui_navigation": .bool(false)]
            let result = await LogicProServer.runWithDeadline(tool: "logic_project", command: "inspect_session",
                commandParams: params, mutationGate: gate) { await handler(deps, params) }
            let isError = result.isError ?? false
            #expect(!isError)
            let object = try #require(sharedJSONObject(sharedToolText(result)))
            #expect((object["sources"] as? [String: Any])?["strips"] as? String == "ax_request_read")
            #expect((object["strips"] as? [String: Any])?["coverage"] as? String == "partial")
        }
        #expect(fixture.mutations.isEmpty)
        if tracksFirst {
            _ = try await ResourceHandlers.read(uri: "logic://tracks", cache: cache, router: router,
                                                targetRegistry: registry, fileReader: .unavailable)
        }
        let rows = try await resourceRows(cache, registry, router)
        return (cache, registry, router, rows)
    }

    private func resourceRows(_ cache: StateCache, _ registry: TargetRegistry, _ router: ChannelRouter) async throws -> [[String: Any]] {
        let result = try await ResourceHandlers.read(uri: "logic://mixer", cache: cache, router: router,
                                                   targetRegistry: registry, fileReader: .unavailable)
        return try #require(sharedJSONObject(sharedResourceText(result))?["strips"] as? [[String: Any]])
    }

    private func addTypeLabel(_ fixture: Fixture, strip: AXUIElement, id: Int, label: String) -> AXUIElement {
        let control = fixture.b.element(id)
        fixture.b.setRole(control, kAXStaticTextRole as String)
        fixture.b.setAttribute(control, kAXDescriptionAttribute as String, "label")
        fixture.b.setAttribute(control, kAXValueAttribute as String, label)
        fixture.b.setChildren(control, [])
        fixture.b.setChildren(strip, fixture.b.makeAXRuntime().children(strip) + [control])
        return control
    }

    private func inspectTypeLabels(_ fixture: Fixture) async throws -> (body: [String: Any], cache: StateCache,
        registry: TargetRegistry, router: ChannelRouter) {
        let cache = StateCache(), registry = TargetRegistry(), router = ChannelRouter()
        let channel = fixture.channel(); await router.register(channel)
        let poller = StatePoller(axChannel: channel, cache: cache,
            runtime: .init(hasVisibleWindow: { true }, dialogPresent: { false }, blockingDialogInfo: { nil },
                projectFileReader: .unavailable, keyboardFocus: { .notTextEditing }))
        let gate = LogicMutationGate()
        let dependencies = HandlerDependencies(router: router, cache: cache, targetRegistry: registry, poller: poller,
            dialogPresent: { false }, supportBundleExporter: nil, mutationGate: gate,
            liveTrackNames: { [0: "A", 1: "B"] }, projectFileReader: .unavailable, verifiedGate: VerifiedOpGate())
        let handler = try #require(OperationHandlerRegistry.handler(tool: "logic_project", command: "inspect_session"))
        let params: [String: Value] = ["domains": .array([.string("strips"), .string("routing")]),
            "allow_ui_navigation": .bool(false)]
        let result = await LogicProServer.runWithDeadline(tool: "logic_project", command: "inspect_session",
            commandParams: params, mutationGate: gate) { await handler(dependencies, params) }
        return (try #require(sharedJSONObject(sharedToolText(result))), cache, registry, router)
    }

    @Test(arguments: ["renamed_aux", "audio_named_aux", "hidden"])
    func registeredPhysicalTypeLabelDoesNotGuessFromTheMutableName(shape: String) async throws {
        try await FeatureFlags.withAdr002TargetRefForTests(true) {
            let fixture = try Fixture(aux: true)
            let strip = fixture.strips[2]
            let name = fixture.b.element(2_910_124)
            fixture.b.setAttribute(name, kAXValueAttribute as String,
                shape == "renamed_aux" ? "LPM Receiver Proof" : "Aux 1")
            if shape != "hidden" {
                _ = addTypeLabel(fixture, strip: strip, id: 2_919_100,
                    label: shape == "renamed_aux" ? "Aux 1" : "Audio 2")
            }
            let inspected = try await inspectTypeLabels(fixture)
            let rows = try #require((inspected.body["strips"] as? [String: Any])?["rows"] as? [[String: Any]])
            let graph = try #require(inspected.body["routing"] as? [String: Any])
            let nodes = try #require(graph["nodes"] as? [[String: Any]])
            let row = try #require(rows.first { $0["name"] as? String ==
                (shape == "renamed_aux" ? "LPM Receiver Proof" : "Aux 1") })
            let reference = try #require(row["mixer_strip_ref"] as? String)
            let node = try #require(nodes.first { $0["id"] as? String == reference })
            #expect(node["kind"] as? String == (shape == "renamed_aux" ? "aux" : "physical_strip"))
            #expect(node["busNumber"] == nil)
            let observed = node["observed_type_label"] as? [String: Any]
            let rowLabel = row["observed_type_label"] as? [String: Any]
            if shape == "hidden" { #expect(observed == nil && rowLabel == nil) }
            else {
                #expect(observed?["label"] as? String == (shape == "renamed_aux" ? "Aux 1" : "Audio 2"))
                #expect(observed?["source"] as? String == "ax_type_number_label")
                #expect(rowLabel?["label"] as? String == observed?["label"] as? String)
                #expect(rowLabel?["source"] as? String == "ax_type_number_label")
            }
            #expect(graph["coverage"] as? String == "partial")
            let coverage = try #require(graph["graph"] as? [String: Any])
            let receivers = try #require(coverage["bus_to_aux_input"] as? [String: Any])
            #expect(receivers["state"] as? String == "not_observed")
            let edges = try #require(graph["edges"] as? [[String: Any]])
            #expect(edges.isEmpty)
            let historical = try await inputGraph(inspected.cache, inspected.registry, inspected.router)
            #expect(historical.graph.nodes.allSatisfy { $0.kind == .physicalStrip })
            #expect(historical.graph.coverage.busToAuxInput.state == .notObserved)
            #expect(fixture.mutations.isEmpty)
        }
    }

    @Test(arguments: ["Aux 1️⃣", "Aux 1́", "Aux ١", "Aux １", "Aux 0", "Aux 01", "Aux1", "Aux 1 ", "Aux 1 Bus 1"])
    func fixedTypeLabelRequiresTheMeasuredASCIIDecimalForm(label: String) async throws {
        try await FeatureFlags.withAdr002TargetRefForTests(true) {
            let fixture = try Fixture(aux: true)
            _ = addTypeLabel(fixture, strip: fixture.strips[2], id: 2_919_110, label: label)
            let inspected = try await inspectTypeLabels(fixture)
            let nodes = try #require((inspected.body["routing"] as? [String: Any])?["nodes"] as? [[String: Any]])
            #expect(!nodes.contains { $0["kind"] as? String == "aux" })
            #expect(fixture.mutations.isEmpty)
        }
    }

    @Test(arguments: ["duplicate", "other_static_text", "lone_lookalike", "lone_lookalike_first", "wrong_role", "nonstring", "description_unread", "value_unread", "role_unread", "foreign_parent", "replaced_control"])
    func registeredTypeLabelRefusesIncompleteOrChangedOwnControl(fault: String) async throws {
        try await FeatureFlags.withAdr002TargetRefForTests(true) {
            let fixture = try Fixture(aux: true), b = fixture.b
            let strip = fixture.strips[2]
            let label = addTypeLabel(fixture, strip: strip, id: 2_919_120, label: "Aux 1")
            if fault == "duplicate" { _ = addTypeLabel(fixture, strip: strip, id: 2_919_121, label: "Audio 2") }
            if fault == "other_static_text" {
                let other = addTypeLabel(fixture, strip: strip, id: 2_919_121, label: "Aux 9")
                b.setAttribute(other, kAXDescriptionAttribute as String, "readout")
            }
            // #1688 ORG-01: the only static text on the strip, carrying a type-shaped value,
            // is not the type control unless it is identified as one.
            if fault == "lone_lookalike" { b.setAttribute(label, kAXDescriptionAttribute as String, "readout") }
            if fault == "lone_lookalike_first" {
                b.setAttribute(label, kAXDescriptionAttribute as String, "knob readout")
                b.setChildren(strip, [label] + b.makeAXRuntime().children(strip).filter { !CFEqual($0, label) })
            }
            if fault == "wrong_role" { b.setRole(label, kAXTextFieldRole as String) }
            if fault == "nonstring" { b.setAttribute(label, kAXValueAttribute as String, true) }
            if fault == "foreign_parent" { b.setAttribute(label, kAXParentAttribute as String, fixture.strips[0]) }
            fixture.attributeReadResult = { element, attribute in
                guard CFEqual(element, label) else { return nil }
                let refused: String? = fault == "description_unread" ? kAXDescriptionAttribute as String
                    : fault == "value_unread" ? kAXValueAttribute as String
                    : fault == "role_unread" ? kAXRoleAttribute as String : nil
                return attribute == refused ? .failure(.init(raw: AXError.cannotComplete.rawValue)) : nil
            }
            if fault == "replaced_control" {
                fixture.onAttributeRead = { element, attribute in
                    guard attribute == kAXValueAttribute as String,
                          b.attributeValue(element, kAXDescriptionAttribute as String) as? String == "label",
                          b.makeAXRuntime().children(strip).contains(where: { CFEqual($0, element) }) else { return }
                    fixture.typeLabelReplacementCount += 1
                    let replacement = b.element(2_919_800 + fixture.typeLabelReplacementCount)
                    b.setRole(replacement, kAXStaticTextRole as String)
                    b.setAttribute(replacement, kAXDescriptionAttribute as String, "label")
                    b.setAttribute(replacement, kAXValueAttribute as String, "Aux 1")
                    b.setChildren(replacement, [])
                    b.setChildren(strip, b.makeAXRuntime().children(strip).map { CFEqual($0, element) ? replacement : $0 })
                }
            }
            let inspected = try await inspectTypeLabels(fixture)
            let nodes = try #require((inspected.body["routing"] as? [String: Any])?["nodes"] as? [[String: Any]])
            #expect(!nodes.contains { $0["kind"] as? String == "aux" || $0["observed_type_label"] != nil })
            if fault == "replaced_control" { #expect(fixture.typeLabelReplacementCount > 0) }
            #expect(fixture.mutations.isEmpty)
        }
    }

    @Test(arguments: ["decoded", "foreign_owner"])
    func typeLabelDisplayCannotImportNativeAuxCustody(fault: String) async throws {
        try await FeatureFlags.withAdr002TargetRefForTests(true) {
            let fixture = try Fixture(aux: true)
            _ = addTypeLabel(fixture, strip: fixture.strips[2], id: 2_919_130, label: "Aux 1")
            let inspected = try await inspectTypeLabels(fixture)
            let native = await inspected.cache.getChannelStrips()
            var changed = fault == "decoded"
                ? try JSONDecoder().decode([ChannelStripState].self, from: JSONEncoder().encode(native)) : native
            if fault == "decoded" {
                for index in changed.indices { changed[index].physicalBinding = native[index].physicalBinding }
                #expect(changed[2].typeLabelObservation?.label == "Aux 1")
                #expect(changed[2].typeLabelBinding == nil)
            } else {
                changed[0].typeLabelObservation = changed[2].typeLabelObservation
                changed[0].typeLabelBinding = changed[2].typeLabelBinding
                changed[2].typeLabelObservation = nil; changed[2].typeLabelBinding = nil
            }
            await inspected.cache.updateChannelStrips(changed)
            let historical = try await inputGraph(inspected.cache, inspected.registry, inspected.router)
            #expect(historical.graph.nodes.allSatisfy { $0.kind == .physicalStrip && $0.observedTypeLabel == nil })
            #expect(fixture.mutations.isEmpty)
        }
    }

    @Test(arguments: ["fresh", "mixer_first", "tracks_first", "aux_only"])
    func physicalSourceNodesUseTheSameActualReferencesAsResourcesAndInspection(order: String) async throws {
        try await FeatureFlags.withAdr002TargetRefForTests(true) {
            let fixture = try Fixture(duplicateNames: true, secondAux: true)
            if order == "aux_only" {
                let rail = try #require(fixture.b.makeAXRuntime().children(fixture.window).first)
                fixture.b.setChildren(rail, [])
            }
            fixture.b.setAttribute(fixture.outputs[0], kAXDescriptionAttribute as String, "Bus 1")
            let cache = StateCache(); let registry = TargetRegistry(); let router = ChannelRouter()
            let channel = fixture.channel(); await router.register(channel)
            let poller = StatePoller(axChannel: channel, cache: cache,
                runtime: .init(hasVisibleWindow: { true }, dialogPresent: { false }, blockingDialogInfo: { nil },
                               projectFileReader: .unavailable, keyboardFocus: { .notTextEditing }))
            #expect(await poller.refreshNow())
            if order == "tracks_first" {
                _ = try await ResourceHandlers.read(uri: "logic://tracks", cache: cache, router: router,
                    targetRegistry: registry, fileReader: .unavailable)
            }
            // The individual resource is also a legitimate cold first reader.
            let individual = try await ResourceHandlers.read(uri: "logic://mixer/0", cache: cache, router: router,
                targetRegistry: registry, fileReader: .unavailable)
            let individualRef = try #require((sharedJSONObject(sharedResourceText(individual))?["strip"] as? [String: Any])?["mixer_strip_ref"] as? String)
            if order == "mixer_first" {
                _ = try await resourceRows(cache, registry, router)
            }
            let gate = LogicMutationGate()
            let deps = HandlerDependencies(router: router, cache: cache, targetRegistry: registry, poller: poller,
                dialogPresent: { false }, supportBundleExporter: nil, mutationGate: gate,
                liveTrackNames: { [0: "A", 1: "B"] }, projectFileReader: .unavailable, verifiedGate: VerifiedOpGate())
            let handler = try #require(OperationHandlerRegistry.handler(tool: "logic_project", command: "inspect_session"))
            let params: [String: Value] = ["domains": .array([.string("tracks"), .string("strips"), .string("routing")]), "allow_ui_navigation": .bool(false)]
            let result = await LogicProServer.runWithDeadline(tool: "logic_project", command: "inspect_session",
                commandParams: params, mutationGate: gate) { await handler(deps, params) }
            let isError = result.isError ?? false
            #expect(!isError)
            let report = try #require(sharedJSONObject(sharedToolText(result)))
            let inspectedRows = try #require((report["strips"] as? [String: Any])?["rows"] as? [[String: Any]])
            let resource = try await ResourceHandlers.read(uri: "logic://mixer", cache: cache, router: router,
                targetRegistry: registry, fileReader: .unavailable)
            let object = try #require(sharedJSONObject(sharedResourceText(resource)))
            let rows = try #require(object["strips"] as? [[String: Any]])
            let graph = try #require(object["routing_graph"] as? [String: Any])
            let nodes = try #require(graph["nodes"] as? [[String: Any]])
            let references = rows.compactMap { $0["mixer_strip_ref"] as? String }
            #expect(references.count == 4)
            #expect(Set(references).count == 4)
            #expect(references.first == individualRef)
            #expect(inspectedRows.compactMap { $0["mixer_strip_ref"] as? String } == references)
            #expect(Set(nodes.compactMap { $0["id"] as? String }) == Set(references))
            #expect(nodes.count == 4)
            #expect(nodes.allSatisfy { $0["kind"] as? String == "physical_strip" })
            #expect(nodes.allSatisfy { ($0["targetRef"] as? [String: Any])?["rawValue"] as? String == $0["id"] as? String })
            #expect(try #require(graph["edges"] as? [[String: Any]]).isEmpty)
            let complete = try #require(graph["complete"] as? Bool)
            #expect(!complete)
            let routing = try #require(report["routing"] as? [String: Any])
            #expect(Set((routing["nodes"] as? [[String: Any]] ?? []).compactMap { $0["id"] as? String }) == Set(references))
            #expect(NSDictionary(dictionary: try #require(routing["graph"] as? [String: Any]))
                .isEqual(to: try #require(graph["coverage"] as? [String: Any])))
            for reference in references {
                let binding = try #require(await registry.resolve(TargetReference(rawValue: reference)))
                #expect(binding.kind == .mixerStrip)
                #expect(binding.physicalMixerStrip != nil)
            }
            #expect(fixture.mutations.isEmpty)
        }
    }

    @Test(arguments: [false, true])
    func capturedPhysicalInputSlotsReachTheSameResourceAndInspectionNodes(background: Bool) async throws {
        try await FeatureFlags.withAdr002TargetRefForTests(true) {
            let fixture = try Fixture(duplicateNames: true, secondAux: true)
            let rail = try #require(fixture.b.makeAXRuntime().children(fixture.window).first)
            fixture.b.setChildren(rail, [])
            let sources = ["Bus 1", "Input 3"]
            for (offset, source) in sources.enumerated() {
                let receiver = fixture.strips[2 + offset]
                let input = fixture.b.element(2_911_000 + offset)
                fixture.b.setButton(input, description: source,
                    help: "Input slot. Choose the channel strip input source.",
                    x: 0, y: 0, width: 1, height: 1)
                fixture.b.setChildren(input, [])
                fixture.b.setChildren(receiver, fixture.b.makeAXRuntime().children(receiver) + [input])
            }
            let cache = StateCache(); let registry = TargetRegistry(); let router = ChannelRouter()
            let channel = fixture.channel(); await router.register(channel)
            let poller = StatePoller(axChannel: channel, cache: cache,
                runtime: .init(hasVisibleWindow: { true }, dialogPresent: { false }, blockingDialogInfo: { nil },
                               projectFileReader: .unavailable, keyboardFocus: { .notTextEditing }))
            if background { #expect(await poller.refreshNow()) }
            let gate = LogicMutationGate()
            let deps = HandlerDependencies(router: router, cache: cache, targetRegistry: registry, poller: poller,
                dialogPresent: { false }, supportBundleExporter: nil, mutationGate: gate,
                liveTrackNames: { [:] }, projectFileReader: .unavailable, verifiedGate: VerifiedOpGate())
            let handler = try #require(OperationHandlerRegistry.handler(tool: "logic_project", command: "inspect_session"))
            let params: [String: Value] = ["domains": .array([.string("strips"), .string("routing")]),
                                         "allow_ui_navigation": .bool(false)]
            let response = await LogicProServer.runWithDeadline(tool: "logic_project", command: "inspect_session",
                commandParams: params, mutationGate: gate) { await handler(deps, params) }
            let isError = response.isError ?? false
            #expect(!isError)
            let report = try #require(sharedJSONObject(sharedToolText(response)))
            let inspectedRows = try #require((report["strips"] as? [String: Any])?["rows"] as? [[String: Any]])
            let inspectedRouting = try #require(report["routing"] as? [String: Any])
            let inspectedNodes = try #require(inspectedRouting["nodes"] as? [[String: Any]])
            let resource = try await ResourceHandlers.read(uri: "logic://mixer", cache: cache, router: router,
                targetRegistry: registry, fileReader: .unavailable)
            let body = try #require(sharedJSONObject(sharedResourceText(resource)))
            let rows = try #require(body["strips"] as? [[String: Any]])
            let graph = try #require(body["routing_graph"] as? [String: Any])
            let nodes = try #require(graph["nodes"] as? [[String: Any]])
            try #require(rows.count == 4 && inspectedRows.count == 4)
            let references = try rows.map { try #require($0["mixer_strip_ref"] as? String) }
            #expect(Set(references).count == 4)
            #expect(inspectedRows.compactMap { $0["mixer_strip_ref"] as? String } == references)
            #expect(nodes.allSatisfy { $0["kind"] as? String == "physical_strip" })
            #expect(nodes.allSatisfy { $0["displayName"] as? String == "Same" })
            for (offset, source) in sources.enumerated() {
                let reference = references[2 + offset]
                let node = try #require(nodes.first { $0["id"] as? String == reference })
                let inspectedNode = try #require(inspectedNodes.first { $0["id"] as? String == reference })
                #expect((node["observed_input_slot"] as? [String: Any])?["state"] as? String == "observed_source")
                #expect((node["observed_input_slot"] as? [String: Any])?["source"] as? String == source)
                #expect((inspectedNode["observed_input_slot"] as? [String: Any])?["state"] as? String == "observed_source")
                #expect((inspectedNode["observed_input_slot"] as? [String: Any])?["source"] as? String == source)
                #expect(rows[2 + offset]["input"] as? String == source)
            }
            #expect(try #require(graph["edges"] as? [[String: Any]]).isEmpty)
            #expect(((graph["coverage"] as? [String: Any])?["bus_to_aux_input"] as? [String: Any])?["state"] as? String == "not_observed")
            #expect(fixture.mutations.isEmpty)
        }
    }

    @Test func sameLabelInputReplacementBetweenBookendsDoesNotAdoptNewSlotCustody() async throws {
        try await FeatureFlags.withAdr002TargetRefForTests(true) {
            let fixture = try Fixture(duplicateNames: true)
            let old = fixture.b.element(2_911_100)
            let replacement = fixture.b.element(2_911_101)
            let unaffected = fixture.b.element(2_911_102)
            for control in [old, replacement, unaffected] {
                fixture.b.setButton(control, description: "Bus 1",
                    help: "Input slot. Choose the channel strip input source.",
                    x: 0, y: 0, width: 1, height: 1)
                fixture.b.setChildren(control, [])
            }
            let originalChildren = fixture.b.makeAXRuntime().children(fixture.strips[0])
            fixture.b.setChildren(fixture.strips[0], originalChildren + [old])
            fixture.b.setChildren(fixture.strips[1], fixture.b.makeAXRuntime().children(fixture.strips[1]) + [unaffected])
            let sawOld = Once(); let sawReplacement = Once(); let changed = Once()
            fixture.onAttributeRead = { element, attribute in
                guard attribute == kAXDescriptionAttribute as String else { return }
                if CFEqual(element, old) { _ = sawOld.take() }
                if CFEqual(element, replacement) { _ = sawReplacement.take() }
            }
            defer { fixture.onAttributeRead = nil }
            let fileReader = LogicProjectFileReader.Runtime(currentDocumentPath: { nil }, now: Date.init,
                readPlistData: { _ in nil }, mtime: { _ in
                    if changed.take() {
                        #expect(!sawOld.take(), "the original input's deciding description read must precede this metadata gap")
                        fixture.b.setChildren(fixture.strips[0], originalChildren + [replacement])
                    }
                    return nil
                }, sleep: { _ in })
            let cache = StateCache(); let registry = TargetRegistry(); let router = ChannelRouter()
            let channel = fixture.channel(); await router.register(channel)
            let poller = StatePoller(axChannel: channel, cache: cache,
                runtime: .init(hasVisibleWindow: { true }, dialogPresent: { false }, blockingDialogInfo: { nil },
                               projectFileReader: fileReader, keyboardFocus: { .notTextEditing }))
            let gate = LogicMutationGate()
            let deps = HandlerDependencies(router: router, cache: cache, targetRegistry: registry, poller: poller,
                dialogPresent: { false }, supportBundleExporter: nil, mutationGate: gate,
                liveTrackNames: { [0: "Same", 1: "Same"] }, projectFileReader: fileReader, verifiedGate: VerifiedOpGate())
            let handler = try #require(OperationHandlerRegistry.handler(tool: "logic_project", command: "inspect_session"))
            let params: [String: Value] = ["domains": .array([.string("tracks"), .string("strips"), .string("routing")]),
                                         "allow_ui_navigation": .bool(false)]
            let result = await LogicProServer.runWithDeadline(tool: "logic_project", command: "inspect_session",
                commandParams: params, mutationGate: gate) { await handler(deps, params) }
            let isError = result.isError ?? false
            #expect(!isError)
            #expect(!changed.take() && !sawReplacement.take(), "the one replacement and its subsequent deciding read must both execute")
            let report = try #require(sharedJSONObject(sharedToolText(result)))
            #expect((report["strips"] as? [String: Any])?["coverage"] as? String == "partial")
            #expect((report["tracks"] as? [String: Any])?["coverage"] as? String == "partial")
            let inspected = try #require((report["strips"] as? [String: Any])?["rows"] as? [[String: Any]])
            #expect(inspected.count == 2)
            #expect(inspected[0]["input_status"] as? String == "unreadable")
            #expect(inspected[0]["input"] == nil)
            #expect(inspected[1]["input"] as? String == "Bus 1")
            let resource = try await ResourceHandlers.read(uri: "logic://mixer", cache: cache, router: router,
                targetRegistry: registry, fileReader: .unavailable)
            let body = try #require(sharedJSONObject(sharedResourceText(resource)))
            let rows = try #require(body["strips"] as? [[String: Any]])
            let nodes = try #require((body["routing_graph"] as? [String: Any])?["nodes"] as? [[String: Any]])
            let references = rows.compactMap { $0["mixer_strip_ref"] as? String }
            try #require(references.count == 2)
            let affectedNode = try #require(nodes.first { $0["id"] as? String == references[0] })
            let unaffectedNode = try #require(nodes.first { $0["id"] as? String == references[1] })
            #expect(affectedNode["observed_input_slot"] == nil)
            #expect((unaffectedNode["observed_input_slot"] as? [String: Any])?["source"] as? String == "Bus 1")
            #expect(fixture.mutations.isEmpty)
        }
    }

    private final class RetryInputTrace: @unchecked Sendable {
        private let lock = NSLock()
        private var events: [String] = []
        private var unreadArmed = false
        func record(_ event: String) -> Int {
            lock.withLock { events.append(event); return events.filter { $0 == event }.count }
        }
        func count(_ event: String) -> Int { lock.withLock { events.filter { $0 == event }.count } }
        func armUnread() { lock.withLock { unreadArmed = true } }
        func consumeUnread() -> Bool {
            lock.withLock { if !unreadArmed { return false }; unreadArmed = false; return true }
        }
    }

    @Test(arguments: ["title_retry", "unread_population_retry"])
    func earlierInputSampleCannotBeForgottenAcrossPopulationRetries(gap: String) async throws {
        try await FeatureFlags.withAdr002TargetRefForTests(true) {
            let fixture = try Fixture(duplicateNames: true)
            // The existing legacy-ID shape gives this fixture a decisive Mixer lookup, so
            // unread_population_retry fails the population enumeration, not an unrelated walk.
            fixture.b.setRole(fixture.mixer, kAXGroupRole as String)
            fixture.b.setAttribute(fixture.mixer, kAXIdentifierAttribute as String, "Mixer")
            let originalChildren = fixture.b.makeAXRuntime().children(fixture.strips[0])
            let old = addInput(fixture, strip: fixture.strips[0], id: 2_911_600)
            let replacement = fixture.b.element(2_911_601)
            fixture.b.setButton(replacement, description: "Bus 1",
                help: "Input slot. Choose the channel strip input source.", x: 0, y: 0, width: 1, height: 1)
            fixture.b.setChildren(replacement, [])
            _ = addInput(fixture, strip: fixture.strips[1], id: 2_911_602, source: "Input 3")
            let trace = RetryInputTrace(); let metadataGap = Once()
            fixture.onAttributeRead = { element, attribute in
                guard attribute == kAXDescriptionAttribute as String else { return }
                if CFEqual(element, old) {
                    let count = trace.record("old_deciding_read")
                    if gap == "title_retry", count == 2 {
                        #expect(trace.count("metadata_gap") == 1)
                        _ = trace.record("replacement")
                        // The current walk retained C1 and still reads its unchanged value;
                        // the next actual sample traverses the newly installed C2 instead.
                        fixture.b.setChildren(fixture.strips[0], originalChildren + [replacement])
                    }
                }
                if CFEqual(element, replacement) { _ = trace.record("replacement_deciding_read") }
            }
            fixture.childrenReadResult = { element in
                guard CFEqual(element, fixture.mixer), trace.consumeUnread() else { return nil }
                _ = trace.record("population_unread")
                #expect(trace.count("old_deciding_read") == 1)
                _ = trace.record("replacement")
                fixture.b.setChildren(fixture.strips[0], originalChildren + [replacement])
                return .failure(.init(raw: AXError.cannotComplete.rawValue))
            }
            defer { fixture.onAttributeRead = nil; fixture.childrenReadResult = nil }
            let fileReader = LogicProjectFileReader.Runtime(currentDocumentPath: { nil }, now: Date.init,
                readPlistData: { _ in nil }, mtime: { _ in
                    if metadataGap.take() {
                        _ = trace.record("metadata_gap")
                        #expect(trace.count("old_deciding_read") == 1)
                        if gap == "title_retry" {
                            fixture.b.setAttribute(fixture.window, kAXTitleAttribute as String, "Session - Tracks (retry)")
                        } else { trace.armUnread() }
                    }
                    return nil
                }, sleep: { _ in })
            let cache = StateCache(); let registry = TargetRegistry(); let router = ChannelRouter()
            let channel = fixture.channel(); await router.register(channel)
            let poller = StatePoller(axChannel: channel, cache: cache,
                runtime: .init(hasVisibleWindow: { true }, dialogPresent: { false }, blockingDialogInfo: { nil },
                               projectFileReader: fileReader, keyboardFocus: { .notTextEditing }))
            let gate = LogicMutationGate()
            let deps = HandlerDependencies(router: router, cache: cache, targetRegistry: registry, poller: poller,
                dialogPresent: { false }, supportBundleExporter: nil, mutationGate: gate,
                liveTrackNames: { [:] }, projectFileReader: fileReader, verifiedGate: VerifiedOpGate())
            let handler = try #require(OperationHandlerRegistry.handler(tool: "logic_project", command: "inspect_session"))
            let params: [String: Value] = ["domains": .array([.string("strips"), .string("routing")]),
                                         "allow_ui_navigation": .bool(false)]
            let result = await LogicProServer.runWithDeadline(tool: "logic_project", command: "inspect_session",
                commandParams: params, mutationGate: gate) { await handler(deps, params) }
            let isError = result.isError ?? false
            #expect(!isError)
            #expect(trace.count("metadata_gap") == 1 && trace.count("replacement") == 1)
            #expect(trace.count("old_deciding_read") == (gap == "title_retry" ? 2 : 1))
            #expect(trace.count("replacement_deciding_read") == 2, "the retry must actually sample C2 before and after")
            #expect(trace.count("population_unread") == (gap == "unread_population_retry" ? 1 : 0))
            #expect(fixture.b.attributeValue(fixture.window, kAXDocumentAttribute as String) as? String == fixture.bundle.absoluteString)
            let observedFocus = try #require(fixture.b.makeAXRuntime().attributeValue(fixture.app, kAXFocusedWindowAttribute as String))
            #expect(CFEqual(observedFocus, fixture.window))
            let report = try #require(sharedJSONObject(sharedToolText(result)))
            #expect((report["strips"] as? [String: Any])?["coverage"] as? String == "partial")
            let inspected = try #require((report["strips"] as? [String: Any])?["rows"] as? [[String: Any]])
            try #require(inspected.count == 2)
            #expect(inspected[0]["input_status"] as? String == "unreadable")
            #expect(inspected[0]["input"] == nil)
            #expect(inspected[1]["input"] as? String == "Input 3")
            let nodes = try #require((report["routing"] as? [String: Any])?["nodes"] as? [[String: Any]])
            let reference = try #require(inspected[0]["mixer_strip_ref"] as? String)
            #expect(try #require(nodes.first { $0["id"] as? String == reference })["observed_input_slot"] == nil)
            let resource = try await inputGraph(cache, registry, router)
            #expect(resource.rows.compactMap { $0["mixer_strip_ref"] as? String } == inspected.compactMap { $0["mixer_strip_ref"] as? String })
            #expect(try #require(resource.graph.nodes.first { $0.id == reference }).observedInputSlot == nil)
            let unaffectedRef = try #require(inspected[1]["mixer_strip_ref"] as? String)
            #expect(resource.graph.nodes.first { $0.id == unaffectedRef }?.observedInputSlot?.source == "Input 3")
            #expect(resource.graph.edges.isEmpty && resource.graph.coverage.busToAuxInput.state == .notObserved)
            #expect(fixture.mutations.isEmpty)
        }
    }

    private func addInput(_ fixture: Fixture, strip: AXUIElement, id: Int, source: String = "Bus 1") -> AXUIElement {
        let input = fixture.b.element(id)
        fixture.b.setButton(input, description: source,
            help: "Input slot. Choose the channel strip input source.", x: 0, y: 0, width: 1, height: 1)
        fixture.b.setChildren(input, [])
        fixture.b.setChildren(strip, fixture.b.makeAXRuntime().children(strip) + [input])
        return input
    }

    private func inputGraph(_ cache: StateCache, _ registry: TargetRegistry, _ router: ChannelRouter) async throws
        -> (rows: [[String: Any]], graph: RoutingGraph) {
        let resource = try await ResourceHandlers.read(uri: "logic://mixer", cache: cache, router: router,
            targetRegistry: registry, fileReader: .unavailable)
        let body = try #require(sharedJSONObject(sharedResourceText(resource)))
        let object = try #require(body["routing_graph"] as? [String: Any])
        return (try #require(body["strips"] as? [[String: Any]]),
                try JSONDecoder().decode(RoutingGraph.self, from: JSONSerialization.data(withJSONObject: object)))
    }

    @Test(arguments: ["no_slot", "blank", "description", "help", "role", "children", "duplicate", "unknown_bus", "depth", "cycle"])
    func incompleteOrAmbiguousInputReadsDoNotPublishPhysicalSlotCustody(shape: String) async throws {
        try await FeatureFlags.withAdr002TargetRefForTests(true) {
            let fixture = try Fixture()
            let strip = fixture.strips[0]
            let originalChildren = fixture.b.makeAXRuntime().children(strip)
            let input = addInput(fixture, strip: strip, id: 2_911_200, source: shape == "blank" ? "" : "Bus 1")
            if shape == "no_slot" { fixture.b.setChildren(strip, originalChildren) }
            if shape == "duplicate" || shape == "unknown_bus" {
                let competitor = addInput(fixture, strip: strip, id: 2_911_201, source: "Bus 2")
                if shape == "unknown_bus" {
                    fixture.b.setAttribute(competitor, kAXHelpAttribute as String, "Unidentified source control")
                }
            }
            if ["description", "help", "role"].contains(shape) {
                let deciding = shape == "description" ? kAXDescriptionAttribute as String
                    : (shape == "help" ? kAXHelpAttribute as String : kAXRoleAttribute as String)
                fixture.attributeReadResult = { element, attribute in
                    CFEqual(element, input) && attribute == deciding
                        ? .failure(.init(raw: AXError.cannotComplete.rawValue)) : nil
                }
            }
            if shape == "children" {
                fixture.childrenReadResult = { CFEqual($0, input) ? .failure(.init(raw: AXError.cannotComplete.rawValue)) : nil }
            }
            if shape == "depth" {
                var nested = input
                for offset in 0..<4 {
                    let group = fixture.b.element(2_911_210 + offset)
                    fixture.b.setRole(group, kAXGroupRole as String)
                    fixture.b.setChildren(group, [nested]); nested = group
                }
                fixture.b.setChildren(strip, originalChildren + [nested])
            }
            if shape == "cycle" { fixture.b.setChildren(input, [input]) }
            let (cache, registry, router, _) = try await publish(fixture, background: true)
            let state = try #require(await cache.getChannelStrips().first)
            #expect(state.inputSlotBinding == nil)
            #expect(state.inputObservation?.state == (shape == "no_slot" ? .noSlot : .unreadable))
            let (rows, graph) = try await inputGraph(cache, registry, router)
            let reference = try #require(rows.first?["mixer_strip_ref"] as? String)
            let node = try #require(graph.nodes.first { $0.id == reference })
            #expect(node.observedInputSlot == nil)
            #expect(graph.edges.isEmpty && graph.coverage.busToAuxInput.state == .notObserved)
            #expect(fixture.mutations.isEmpty)
        }
    }

    @Test(arguments: [false, true])
    func ordinaryAndScheduledTypedInputCustodyFollowsPhysicalReferencesThroughReorder(scheduled: Bool) async throws {
        try await FeatureFlags.withAdr002TargetRefForTests(true) {
            let fixture = try Fixture(duplicateNames: true)
            fixture.b.setChildren(fixture.b.element(2_910_003), [])
            _ = addInput(fixture, strip: fixture.strips[0], id: 2_911_300, source: "Bus 1")
            _ = addInput(fixture, strip: fixture.strips[1], id: 2_911_301, source: "Input 3")
            let cache = StateCache(); let registry = TargetRegistry(); let router = ChannelRouter()
            let channel = fixture.channel(); await router.register(channel)
            let (finished, completion) = AsyncStream<Void>.makeStream()
            let poller = StatePoller(axChannel: channel, cache: cache,
                runtime: .init(hasVisibleWindow: { true }, dialogPresent: { false }, sleep: { _ in
                    completion.finish(); throw CancellationError()
                }, blockingDialogInfo: { nil }, projectFileReader: .unavailable, keyboardFocus: { .notTextEditing }))
            if scheduled {
                await poller.start(); for await _ in finished {}; await poller.stop()
            } else { #expect(await poller.refreshNow()) }
            let first = try await inputGraph(cache, registry, router)
            let firstRef = try #require(first.rows[0]["mixer_strip_ref"] as? String)
            let secondRef = try #require(first.rows[1]["mixer_strip_ref"] as? String)
            #expect(firstRef != secondRef)
            #expect(first.graph.nodes.first { $0.id == firstRef }?.observedInputSlot?.source == "Bus 1")
            #expect(first.graph.nodes.first { $0.id == secondRef }?.observedInputSlot?.source == "Input 3")
            fixture.reorder([1, 0])
            // stop() intentionally leaves that scheduled poller stopped. A fresh ordinary
            // producer performs the next real refresh, rather than bypassing its stop latch.
            let ordinary = StatePoller(axChannel: channel, cache: cache,
                runtime: .init(hasVisibleWindow: { true }, projectFileReader: .unavailable, keyboardFocus: { .notTextEditing }))
            #expect(await ordinary.refreshNow())
            let reordered = try await inputGraph(cache, registry, router)
            #expect(reordered.rows.compactMap { $0["mixer_strip_ref"] as? String } == [secondRef, firstRef])
            #expect(reordered.graph.nodes.first { $0.id == firstRef }?.observedInputSlot?.source == "Bus 1")
            #expect(reordered.graph.nodes.first { $0.id == secondRef }?.observedInputSlot?.source == "Input 3")
            #expect(reordered.graph.edges.isEmpty && fixture.mutations.isEmpty)
        }
    }

    @Test func encodedInputDisplayCannotReconstructOwnControlCustody() async throws {
        try await FeatureFlags.withAdr002TargetRefForTests(true) {
            let fixture = try Fixture()
            _ = addInput(fixture, strip: fixture.strips[0], id: 2_911_400)
            let (cache, registry, router, _) = try await publish(fixture, background: true)
            let native = await cache.getChannelStrips()
            #expect(native[0].inputSlotBinding != nil)
            var imported = try JSONDecoder().decode([ChannelStripState].self, from: JSONEncoder().encode(native))
            #expect(imported[0].inputObservation?.source == "Bus 1")
            #expect(imported.allSatisfy { $0.physicalBinding == nil && $0.inputSlotBinding == nil })
            await cache.updateChannelStrips(imported)
            let display = try await inputGraph(cache, registry, router)
            #expect(display.rows.allSatisfy { $0["mixer_strip_ref"] == nil })
            #expect(display.graph.nodes.allSatisfy { $0.observedInputSlot == nil })
            // Even a separately legitimate physical strip owner does not authenticate imported
            // input display. Only the typed own-control observation may supply this node field.
            imported[0].physicalBinding = native[0].physicalBinding
            await cache.updateChannelStrips(imported)
            let physical = try await inputGraph(cache, registry, router)
            let reference = try #require(physical.rows[0]["mixer_strip_ref"] as? String)
            #expect(try #require(physical.graph.nodes.first { $0.id == reference }).observedInputSlot == nil)
            #expect(fixture.mutations.isEmpty)
        }
    }

    @Test(arguments: [false, true])
    func JSONFallbackAndUnreadTypedMixerCannotPublishInputControlCustody(typedUnread: Bool) async throws {
        try await FeatureFlags.withAdr002TargetRefForTests(true) {
            let fixture = try Fixture()
            _ = addInput(fixture, strip: fixture.strips[0], id: 2_911_500)
            let cache = StateCache(); let registry = TargetRegistry(); let router = ChannelRouter()
            let channel = fixture.channel(typedMixer: typedUnread, typedUnread: typedUnread)
            await router.register(channel)
            let poller = StatePoller(axChannel: channel, cache: cache,
                runtime: .init(hasVisibleWindow: { true }, projectFileReader: .unavailable, keyboardFocus: { .notTextEditing }))
            #expect(await poller.refreshNow())
            let states = await cache.getChannelStrips()
            if !typedUnread { #expect(states.first?.inputObservation?.source == "Bus 1") }
            #expect(states.allSatisfy { $0.inputSlotBinding == nil && $0.physicalBinding == nil })
            let display = try await inputGraph(cache, registry, router)
            #expect(display.graph.nodes.allSatisfy { $0.observedInputSlot == nil })
            #expect(fixture.mutations.isEmpty)
        }
    }

    @Test func MCUDisplayAndFaderCacheCannotSupplyPhysicalInputSlotCustody() async throws {
        try await FeatureFlags.withAdr002TargetRefForTests(true) {
            let fixture = try Fixture()
            let cache = StateCache(); let registry = TargetRegistry(); let router = ChannelRouter()
            await cache.updateProject(.init(name: "Session", filePath: fixture.bundle.path, source: "fixture"))
            await cache.updateDocumentState(true)
            await cache.updateMCUDisplayRow(upper: true, text: "Bus 1", offset: 0)
            await cache.updateFader(strip: 0, volume: 0.5)
            #expect(await cache.getMCUDisplay().upperRow.hasPrefix("Bus 1"))
            let strip = try #require(await cache.getChannelStrips().first)
            #expect(strip.physicalBinding == nil && strip.inputSlotBinding == nil && strip.inputObservation == nil)
            let display = try await inputGraph(cache, registry, router)
            #expect(display.rows.allSatisfy { $0["mixer_strip_ref"] == nil })
            #expect(display.graph.nodes.allSatisfy { $0.observedInputSlot == nil })
            #expect(fixture.mutations.isEmpty)
        }
    }

    @Test func scheduledPhysicalSourceNodePublicationNeedsNoArrangeOrPreliminaryResource() async throws {
        try await FeatureFlags.withAdr002TargetRefForTests(true) {
            let fixture = try Fixture(secondAux: true)
            fixture.b.setChildren(fixture.b.element(2_910_003), [])
            let cache = StateCache(); let registry = TargetRegistry(); let router = ChannelRouter()
            let channel = fixture.channel(); await router.register(channel)
            let (finished, completion) = AsyncStream<Void>.makeStream()
            let poller = StatePoller(axChannel: channel, cache: cache,
                runtime: .init(hasVisibleWindow: { true }, dialogPresent: { false }, sleep: { _ in
                    completion.finish(); throw CancellationError()
                }, blockingDialogInfo: { nil }, projectFileReader: .unavailable, keyboardFocus: { .notTextEditing }))
            await poller.start()
            for await _ in finished {}
            await poller.stop()
            #expect(await cache.getTracks().isEmpty)
            #expect(await registry.currentProjectIdentity == nil)
            let resource = try await ResourceHandlers.read(uri: "logic://mixer", cache: cache, router: router,
                targetRegistry: registry, fileReader: .unavailable)
            let object = try #require(sharedJSONObject(sharedResourceText(resource)))
            let rows = try #require(object["strips"] as? [[String: Any]])
            let graph = try #require(object["routing_graph"] as? [String: Any])
            let nodes = try #require(graph["nodes"] as? [[String: Any]])
            let references = rows.compactMap { $0["mixer_strip_ref"] as? String }
            #expect(Set(references).count == 4)
            #expect(Set(nodes.compactMap { $0["id"] as? String }) == Set(references))
            #expect(nodes.allSatisfy { $0["kind"] as? String == "physical_strip" })
            #expect(try #require(graph["edges"] as? [[String: Any]]).isEmpty)
            #expect(fixture.mutations.isEmpty)
        }
    }

    @Test func physicalSourceIdentityDoesNotUseNamesOrMixerOrdinalsAndNeverGrantsTrackWriteAuthority() async throws {
        try await FeatureFlags.withAdr002TargetRefForTests(true) {
            let fixture = try Fixture(duplicateNames: true, secondAux: true)
            let (cache, registry, router, original) = try await publish(fixture, background: true)
            let originalRefs = original.compactMap { $0["mixer_strip_ref"] as? String }
            var duplicateOrdinals = await cache.getChannelStrips()
            for i in duplicateOrdinals.indices { duplicateOrdinals[i].trackIndex = 0 }
            await cache.updateChannelStrips(duplicateOrdinals)
            let duplicateRows = try await resourceRows(cache, registry, router)
            #expect(duplicateRows.compactMap { $0["mixer_strip_ref"] as? String } == originalRefs)
            fixture.reorder([3, 1, 0, 2])
            let channel = fixture.channel()
            let poller = StatePoller(axChannel: channel, cache: cache,
                runtime: .init(hasVisibleWindow: { true }, dialogPresent: { false }, blockingDialogInfo: { nil },
                               projectFileReader: .unavailable, keyboardFocus: { .notTextEditing }))
            #expect(await poller.refreshNow())
            let resource = try await ResourceHandlers.read(uri: "logic://mixer", cache: cache, router: router,
                targetRegistry: registry, fileReader: .unavailable)
            let object = try #require(sharedJSONObject(sharedResourceText(resource)))
            let rows = try #require(object["strips"] as? [[String: Any]])
            #expect(rows.compactMap { $0["mixer_strip_ref"] as? String } == [3, 1, 0, 2].map { originalRefs[$0] })
            let graphObject = try #require(object["routing_graph"] as? [String: Any])
            let graph = try JSONDecoder().decode(RoutingGraph.self, from: JSONSerialization.data(withJSONObject: graphObject))
            #expect(Set(graph.nodes.map(\.id)) == Set(originalRefs))
            #expect(graph.edges.isEmpty)
            let decision = evaluate(.init(sourceTrackRef: TargetReference(rawValue: originalRefs[0]),
                physicalSlot: 0, destinationBusNumber: 1, destinationRef: nil,
                expectedProjectEpoch: graph.projectEpoch), against: graph)
            #expect(!decision.allowed)
            #expect(decision.rejections.contains(.sourceNotFound))
            #expect(fixture.mutations.isEmpty)
        }
    }

    @Test(arguments: ["json", "disabled", "duplicate_physical"])
    func physicalSourcePublicationCannotManufactureUniqueOwnership(loss: String) async throws {
        try await FeatureFlags.withAdr002TargetRefForTests(loss != "disabled") {
            let fixture = try Fixture()
            let (cache, registry, router, _) = try await publish(fixture, background: true)
            let typed = await cache.getChannelStrips()
            if loss == "json" {
                let data = try JSONEncoder().encode(typed)
                await cache.updateChannelStrips(try JSONDecoder().decode([ChannelStripState].self, from: data))
            } else if loss == "duplicate_physical" {
                await cache.updateChannelStrips([typed[0], typed[0]])
            }
            let resource = try await ResourceHandlers.read(uri: "logic://mixer", cache: cache, router: router,
                targetRegistry: registry, fileReader: .unavailable)
            let object = try #require(sharedJSONObject(sharedResourceText(resource)))
            let rows = try #require(object["strips"] as? [[String: Any]])
            let nodes = try #require((object["routing_graph"] as? [String: Any])?["nodes"] as? [[String: Any]])
            #expect(rows.allSatisfy { $0["mixer_strip_ref"] == nil })
            #expect(!nodes.contains { $0["kind"] as? String == "physical_strip" })
            #expect(fixture.mutations.isEmpty)
        }
    }

    @Test func stalePhysicalReferenceIssuanceMakesInspectionUnstableWithoutPublishingAuthority() async throws {
        try await FeatureFlags.withAdr002TargetRefForTests(true) {
            let fixture = try Fixture()
            fixture.reportedProjectPath = "/injected-other.logicx"
            let cache = StateCache(); let registry = TargetRegistry()
            let channel = fixture.channel()
            let poller = StatePoller(axChannel: channel, cache: cache,
                runtime: .init(hasVisibleWindow: { true }, dialogPresent: { false }, blockingDialogInfo: { nil },
                               projectFileReader: .unavailable, keyboardFocus: { .notTextEditing }))
            #expect(await poller.refreshNow())
            let capture = await SessionPopulationObservation.capture(cache: cache, targetRegistry: registry, fileReader: .unavailable)
            let report = SessionPopulationObservation.build(request: .init(domains: [.tracks, .strips, .routing]), capture: capture)
            #expect(report.tracks.coverage == .partial)
            #expect(!report.tracks.reasons.contains(.targetSnapshotStale))
            #expect(report.tracks.rows.allSatisfy { $0.trackRef != nil })
            #expect(report.strips.coverage == .unstable)
            #expect(report.strips.reasons.contains(.targetSnapshotStale))
            #expect(report.strips.rows.allSatisfy { $0.mixerStripRef == nil })
            #expect(SessionPopulationObservation.routingGraph(capture: capture).nodes.isEmpty)
            #expect(fixture.mutations.isEmpty)
        }
    }

    @Test func physicalSourceCaptureMovementAndCancellationNeverPublishCurrentAuthority() async throws {
        try await FeatureFlags.withAdr002TargetRefForTests(true) {
            let fixture = try Fixture()
            let (cache, registry, _, _) = try await publish(fixture, background: true)
            let fileReader = LogicProjectFileReader.Runtime(currentDocumentPath: {
                await cache.updateAXOccluded(true)
                return nil
            }, now: Date.init, readPlistData: { _ in nil }, mtime: { _ in nil }, sleep: { _ in })
            let moved = await SessionPopulationObservation.capture(cache: cache, targetRegistry: registry, fileReader: fileReader)
            #expect(moved.before != moved.after)
            let movedReport = SessionPopulationObservation.build(request: .init(domains: [.strips, .routing]), capture: moved)
            #expect(movedReport.strips.coverage == .unstable)
            #expect(movedReport.strips.rows.allSatisfy { $0.mixerStripRef == nil })
            #expect(SessionPopulationObservation.routingGraph(capture: moved).nodes.isEmpty)
            await cache.updateAXOccluded(false)
            let cancelled = await Task {
                withUnsafeCurrentTask { $0?.cancel() }
                return await SessionPopulationObservation.capture(cache: cache, targetRegistry: registry, fileReader: .unavailable)
            }.value
            #expect(cancelled.mixerReferences == nil)
            #expect(cancelled.referencesStale)
            #expect(SessionPopulationObservation.routingGraph(capture: cancelled).nodes.isEmpty)
            #expect(SessionPopulationObservation.build(request: .init(domains: [.strips]), capture: cancelled).strips.coverage == .unstable)
            #expect(fixture.mutations.isEmpty)
        }
    }

    @Test func physicalSourceReferencesReissueThroughTheSameCaptureAfterRegistryMovement() async throws {
        try await FeatureFlags.withAdr002TargetRefForTests(true) {
            let fixture = try Fixture()
            let (cache, registry, router, rows) = try await publish(fixture, background: true)
            let old = rows.compactMap { $0["mixer_strip_ref"] as? String }
            await registry.bumpTopologyGeneration()
            let resource = try await ResourceHandlers.read(uri: "logic://mixer", cache: cache, router: router,
                targetRegistry: registry, fileReader: .unavailable)
            let object = try #require(sharedJSONObject(sharedResourceText(resource)))
            let newRows = try #require(object["strips"] as? [[String: Any]])
            let references = newRows.compactMap { $0["mixer_strip_ref"] as? String }
            #expect(Set(references).count == 2)
            #expect(Set(references).isDisjoint(with: old))
            let nodes = try #require((object["routing_graph"] as? [String: Any])?["nodes"] as? [[String: Any]])
            #expect(Set(nodes.compactMap { $0["id"] as? String }) == Set(references))
            for reference in old { #expect(await registry.resolve(TargetReference(rawValue: reference)) == nil) }
            for reference in references { #expect(await registry.resolve(TargetReference(rawValue: reference))?.physicalMixerStrip != nil) }
            #expect(fixture.mutations.isEmpty)
        }
    }

    @Test(arguments: ["set_volume", "set_pan"], [false, true])
    func publishedReversedReferenceWritesOnlyPhysicalB(command: String, background: Bool) async throws {
        try await FeatureFlags.withAdr002TargetRefForTests(true) {
            let fixture = try Fixture()
            let (cache, registry, router, rows) = try await publish(fixture, background: background)
            #expect(rows.compactMap { $0["name"] as? String } == ["B", "A"])
            let reference = try #require(rows[0]["mixer_strip_ref"] as? String)
            let requested = command == "set_pan" ? 1.0 : AXValueExtractors.logicMixerFaderPositionToContract(110.0 / 233.0)
            let result = await MixerDispatcher.handle(command: command,
                params: ["target_ref": .string(reference), "value": .double(requested)], router: router, cache: cache,
                targetRegistry: registry, liveTrackName: { [0: "A", 1: "B"][$0] }, liveTrackNames: { [0: "A", 1: "B"] }, verifiedGate: VerifiedOpGate())
            let body = try #require(sharedJSONObject(sharedToolText(result)))
            #expect(body["state"] as? String == "A")
            #expect(body["target_ref"] as? String == reference)
            let target = command == "set_pan" ? fixture.pans[0] : fixture.volumes[0]
            #expect(fixture.value(target) == (command == "set_pan" ? 63 : 110))
            #expect(!fixture.mutations.isEmpty && fixture.mutations.allSatisfy { CFEqual($0.0, target) })
            #expect(fixture.headerVolumes.allSatisfy { fixture.value($0) == 100 })
            #expect(fixture.headerPans.allSatisfy { fixture.value($0) == 63.5 })
        }
    }

    /// MIXER-02: the final sample of a physical write is one value read. A strip that leaves the
    /// Mixer while that read is in flight still answers with its last value, so ownership is
    /// checked again after the read, without reading the value a second time.
    @Test func physicalVolumeThatLeavesTheMixerDuringTheDecidingSampleIsNotStateA() throws {
        final class Reads: @unchecked Sendable { var count = 0 }
        func run(leaveAtRead: Int?) throws -> (state: String?, reads: Int) {
            let fixture = try Fixture()
            // The callback holds the fixture; clear it on the way out so `deinit` can remove the
            // fixture's temporary projects.
            defer { fixture.onAttributeRead = nil }
            let reads = Reads()
            fixture.onAttributeRead = { element, attribute in
                guard CFEqual(element, fixture.volumes[0]), attribute == kAXValueAttribute as String else { return }
                reads.count += 1
                if reads.count == leaveAtRead { fixture.b.setChildren(fixture.mixer, [fixture.strips[1]]) }
            }
            let runtime = fixture.logic
            let binding = AXMixerStripBinding.Binding(
                window: fixture.window, mixer: fixture.mixer, strip: fixture.strips[0],
                document: fixture.bundle.absoluteString)
            let requested = AXValueExtractors.logicMixerFaderPositionToContract(110.0 / 233.0)
            let result = AXMixerStripBinding.$current.withValue(binding) {
                AccessibilityChannel.defaultSetMixerValue(
                    params: ["index": "0", "value": "\(requested)"], target: .volume, runtime: runtime)
            }
            let body = try #require(try JSONSerialization.jsonObject(with: Data(result.message.utf8)) as? [String: Any])
            return (body["state"] as? String, reads.count)
        }
        // Dry run: the strip stays, the write lands, and the number of value reads is known. The
        // last of them is the deciding sample.
        let dry = try run(leaveAtRead: nil)
        #expect(dry.state == "A", "the dry run must be State A for the next run to mean anything")
        #expect(dry.reads >= 3)
        let left = try run(leaveAtRead: dry.reads)
        #expect(left.reads == dry.reads, "the second run must follow the same reads")
        #expect(left.state != "A")
    }

    /// MIXER-03: a slider whose scale changes during the call. The write is computed against the
    /// range read before it; the final samples read the range again, and a different scale
    /// withholds State A and is reported through the live scale.
    private struct RangeRun {
        var body: [String: Any]
        var reads: Int
        var batchCalls: Int
        var sleeps: [UInt32]
        var state: String? { body["state"] as? String }
    }

    /// What the slider answers during a run. `separate` answers per-attribute reads (a runtime with
    /// no batch seam): from value read `from` on the range, and the raw value scaled by
    /// `rawFactor` (or replaced by `rawValue`), answer the new scale. `rescaleAfterFineWrite`
    /// rescales the slider (range and raw value, keeping the public value) from the first value
    /// read after the first fine write, and makes every later value read fail. `batch` installs the
    /// batched-read seam and answers the value, minimum and maximum of each final sample in one
    /// message.
    private enum SliderScript {
        case separate(from: Int?, min: Double, max: Double, rawFactor: Double, rawValue: Double?)
        case rescaleAfterFineWrite(min: Double, max: Double, rawFactor: Double)
        case batch(@Sendable (_ call: Int, _ raw: Double) -> MixerRangeTestSupport.BatchAnswer)

        static func separate(from: Int?, min: Double, max: Double, rawFactor: Double) -> SliderScript {
            .separate(from: from, min: min, max: max, rawFactor: rawFactor, rawValue: nil)
        }
    }

    private func rangeRun(
        physical: Bool, target: AccessibilityChannel.MixerTarget, value: Double, script: SliderScript,
        leaveAtRead: Int? = nil,
        onBatchCall: (@Sendable (_ call: Int, _ fixture: Fixture, _ clock: MixerRangeTestSupport.VirtualClock) -> Void)? = nil
    ) throws -> RangeRun {
        final class Reads: @unchecked Sendable { var count = 0; var fineWriteDone = false; var served = false }
        let fixture = try Fixture()
        defer { fixture.onAttributeRead = nil; fixture.attributeReadResult = nil }
        let slider: AXUIElement
        switch (physical, target) {
        case (true, .volume): slider = fixture.volumes[0]
        case (true, .pan): slider = fixture.pans[0]
        case (false, .volume): slider = fixture.headerVolumes[0]
        case (false, .pan): slider = fixture.headerPans[0]
        }
        let reads = Reads()
        let calls = MixerRangeTestSupport.BatchCalls()
        let clock = MixerRangeTestSupport.VirtualClock()
        fixture.onAttributeRead = { element, attribute in
            guard CFEqual(element, slider), attribute == kAXValueAttribute as String else { return }
            reads.count += 1
            if reads.count == leaveAtRead { fixture.b.setChildren(fixture.mixer, [fixture.strips[1]]) }
        }
        let runtime = fixture.logic
        var sliderBatch: (@Sendable (AXUIElement, [String]) -> Result<[AnyObject], AXHelpers.AXStatusError>)?
        switch script {
        case .separate(let from, let low, let high, let rawFactor, let rawValue):
            fixture.attributeReadResult = { element, attribute in
                guard CFEqual(element, slider), let from, reads.count >= from else { return nil }
                if attribute == kAXMinValueAttribute as String { return .success(NSNumber(value: low)) }
                if attribute == kAXMaxValueAttribute as String { return .success(NSNumber(value: high)) }
                if attribute == kAXValueAttribute as String {
                    if let rawValue { return .success(NSNumber(value: rawValue)) }
                    if rawFactor != 1, let raw = fixture.value(slider) { return .success(NSNumber(value: raw * rawFactor)) }
                }
                return nil
            }
        case .rescaleAfterFineWrite(let low, let high, let rawFactor):
            fixture.attributeReadResult = { element, attribute in
                guard CFEqual(element, slider) else { return nil }
                if !reads.fineWriteDone {
                    reads.fineWriteDone = fixture.mutations.contains { CFEqual($0.0, slider) && $0.1 == kAXValueAttribute as String }
                }
                guard reads.fineWriteDone else { return nil }
                if attribute == kAXMinValueAttribute as String { return .success(NSNumber(value: low)) }
                if attribute == kAXMaxValueAttribute as String { return .success(NSNumber(value: high)) }
                if attribute == kAXValueAttribute as String {
                    // The first value read after the fine write is the fine phase's own, on the new
                    // scale; every later one (the final samples) fails.
                    if !reads.served, let raw = fixture.value(slider) {
                        reads.served = true
                        return .success(NSNumber(value: raw * rawFactor))
                    }
                    return .failure(.init(raw: AXError.cannotComplete.rawValue))
                }
                return nil
            }
        case .batch(let answer):
            sliderBatch = { element, names in
                guard CFEqual(element, slider), names == MixerRangeTestSupport.sliderAttributes else {
                    return .failure(.init(raw: AXError.cannotComplete.rawValue))
                }
                calls.count += 1
                onBatchCall?(calls.count, fixture, clock)
                return MixerRangeTestSupport.batchResult(answer(calls.count, fixture.value(slider) ?? 0))
            }
        }
        let binding = AXMixerStripBinding.Binding(
            window: fixture.window, mixer: fixture.mixer, strip: fixture.strips[0],
            document: fixture.bundle.absoluteString)
        let finalBatch = sliderBatch
        let result: ChannelResult
        if physical {
            result = AXMixerStripBinding.$current.withValue(binding) {
                AccessibilityChannel.defaultSetMixerValue(
                    params: ["index": "0", "value": "\(value)"], target: target, runtime: runtime,
                    sliderBatch: finalBatch, sleep: { clock.sleep($0) }, uptime: { clock.now })
            }
        } else {
            result = AccessibilityChannel.defaultSetMixerValue(
                params: ["index": "0", "value": "\(value)"], target: target, runtime: runtime,
                sliderBatch: finalBatch, sleep: { clock.sleep($0) }, uptime: { clock.now })
        }
        let body = try #require(try JSONSerialization.jsonObject(with: Data(result.message.utf8)) as? [String: Any])
        return RangeRun(body: body, reads: reads.count, batchCalls: calls.count, sleeps: clock.sleeps)
    }

    /// Dry run (the scale never changes: State A), then the same run with the scale changing from
    /// the second-to-last value read on, which is where the two final samples are.
    private func expectRangeChangeWithholdsStateA(
        physical: Bool, target: AccessibilityChannel.MixerTarget, value: Double,
        liveRange: (min: Double, max: Double),
        expectedObserved: (_ raw: Double, _ live: AXValueExtractors.SliderRange) -> Double?
    ) throws {
        let dry = try rangeRun(physical: physical, target: target, value: value,
                               script: .separate(from: nil, min: 0, max: 0, rawFactor: 1))
        #expect(dry.state == "A", "the dry run must be State A for the next run to mean anything")
        let changed = try rangeRun(physical: physical, target: target, value: value,
                                   script: .separate(from: dry.reads - 1, min: liveRange.min, max: liveRange.max, rawFactor: 1))
        #expect(changed.reads == dry.reads, "the second run must follow the same reads")
        #expect(changed.state != "A")
        let raw = try #require(changed.body["observed_raw"] as? Double)
        let observed = try #require(changed.body["observed"] as? Double)
        let live = AXValueExtractors.SliderRange(min: liveRange.min, max: liveRange.max)
        let expected = try #require(expectedObserved(raw, live))
        #expect(abs(observed - expected) < 1e-9, "observed \(observed) must come from the live scale (\(expected))")
        // MIXER-RANGE-02: on another scale the old raw target says nothing about the write.
        let flagchangedbodyreachedtarget = try #require(changed.body["reached_target"] as? Bool)
        #expect(!flagchangedbodyreachedtarget)
        let flagchangedbodyreachedexact = try #require(changed.body["reached_exact"] as? Bool)
        #expect(!flagchangedbodyreachedexact)
        let flagchangedbodyrangechanged = try #require(changed.body["range_changed"] as? Bool)
        #expect(flagchangedbodyrangechanged)
    }

    @Test func physicalVolumeWhoseScaleChangesDuringTheCallIsNotStateA() throws {
        try expectRangeChangeWithholdsStateA(
            physical: true, target: .volume,
            value: AXValueExtractors.logicMixerFaderPositionToContract(110.0 / 233.0),
            liveRange: (min: 0, max: 200),
            expectedObserved: { raw, live in AXValueExtractors.logicMixerFaderValue(raw: raw, range: live) })
    }

    @Test func physicalPanWhoseScaleChangesDuringTheCallIsNotStateA() throws {
        try expectRangeChangeWithholdsStateA(
            physical: true, target: .pan, value: 1.0, liveRange: (min: -64, max: 126),
            expectedObserved: { raw, live in AXValueExtractors.centeredSliderValue(raw: raw, range: live) })
    }

    @Test func headerPanWhoseScaleChangesDuringTheCallIsNotStateA() throws {
        try expectRangeChangeWithholdsStateA(
            physical: false, target: .pan, value: 0.0, liveRange: (min: 0, max: 255),
            expectedObserved: { raw, live in AXValueExtractors.headerPanContract(raw: raw, range: live) })
    }

    // MARK: - MIXER-RANGE-01: one coherent read of value, minimum and maximum

    /// The slider's own per-attribute reads keep answering the scale of the write (a lagging view),
    /// while one batched message, which is what the verifier must use, answers what the slider is
    /// now: from the second final sample on its minimum is 32. Two matching tuples from separate
    /// reads showed State A with the pan of the old scale.
    @Test(arguments: [(false, AccessibilityChannel.MixerTarget.pan, 0.0, 63.5, 0.0, 127.0, 32.0, 127.0),
                      (true, AccessibilityChannel.MixerTarget.pan, 1.0, 63.0, -64.0, 63.0, -32.0, 63.0)])
    func anEndpointThatChangesWithinTheFinalSamplesIsNotStateA(
        physical: Bool, target: AccessibilityChannel.MixerTarget, value: Double,
        raw: Double, writeMin: Double, writeMax: Double, liveMin: Double, liveMax: Double
    ) throws {
        let dry = try rangeRun(physical: physical, target: target, value: value, script: .batch({ _, now in
            .snapshot(raw: now, min: writeMin, max: writeMax) }))
        #expect(dry.state == "A", "the dry run must be State A: \(dry.body)")
        #expect(dry.batchCalls >= 2, "\(dry.body)")
        let changed = try rangeRun(physical: physical, target: target, value: value, script: .batch({ call, now in
            .snapshot(raw: now, min: call >= 2 ? liveMin : writeMin, max: call >= 2 ? liveMax : writeMax) }))
        #expect(changed.state != "A", "\(changed.body)")
        let flagchangedbodyrangechanged = try #require(changed.body["range_changed"] as? Bool)
        #expect(flagchangedbodyrangechanged)
        let flagchangedbodyreachedtarget = try #require(changed.body["reached_target"] as? Bool)
        #expect(!flagchangedbodyreachedtarget)
    }

    /// The consecutive-range check: the final samples read the write's own scale every other time.
    /// Two samples of the same raw value on different scales are not one settled sample, so this
    /// is not State A (without the check, the second sample would settle on the write's scale).
    @Test(arguments: [(false, AccessibilityChannel.MixerTarget.pan, 0.0, 0.0, 127.0, 0.0, 255.0),
                      (true, AccessibilityChannel.MixerTarget.pan, 1.0, -64.0, 63.0, -64.0, 126.0)])
    func finalSamplesOnAlternatingScalesDoNotSettle(
        physical: Bool, target: AccessibilityChannel.MixerTarget, value: Double,
        writeMin: Double, writeMax: Double, otherMin: Double, otherMax: Double
    ) throws {
        // The first final sample is on the other scale and the next one on the write's own scale,
        // and so on; no two consecutive samples agree.
        let run = try rangeRun(physical: physical, target: target, value: value, script: .batch({ call, now in
            call % 2 == 1 ? .snapshot(raw: now, min: otherMin, max: otherMax)
                          : .snapshot(raw: now, min: writeMin, max: writeMax) }))
        #expect(run.state != "A", "\(run.body)")
        // MIXER-RANGE-02: no settled sample on the write's scale, so no attainment is claimed.
        let reachedTarget = try #require(run.body["reached_target"] as? Bool)
        #expect(!reachedTarget)
        let reachedExact = try #require(run.body["reached_exact"] as? Bool)
        #expect(!reachedExact)
        let settled = try #require(run.body["settled_sample"] as? Bool)
        #expect(!settled)
    }

    /// A batched read that cannot return all three values is not a usable sample.
    @Test(arguments: [false, true])
    func aBatchThatCannotReturnAllThreeValuesIsReadbackUnavailable(failureNotShort: Bool) throws {
        let run = try rangeRun(physical: false, target: .pan, value: 0.0, script: .batch({ _, now in
            failureNotShort ? .failure : .twoValuesOnly(raw: now, min: 0) }))
        #expect(run.state == "B", "\(run.body)")
        #expect(run.body["reason"] as? String == "readback_unavailable")
    }

    // MARK: - MIXER-RANGE-02: no attainment or movement claims across scales

    /// A fine write moves the slider toward the request; the slider is then rescaled so the public
    /// value is unchanged and the raw value doubles. Compared with the old raw target the doubled
    /// raw value looks like movement away from it; across scales nothing is claimed, and the
    /// receipt carries the scale details.
    @Test func aRescaleAfterAFineWriteIsNotReadAsMovingAwayFromTheTarget() throws {
        let value = 0.3
        let dry = try rangeRun(physical: false, target: .pan, value: value,
                               script: .separate(from: nil, min: 0, max: 0, rawFactor: 1))
        #expect(dry.state == "A", "the dry run must be State A: \(dry.body)")
        #expect((dry.body["fine_steps"] as? Int ?? 0) >= 1, "the run must contain a fine write: \(dry.body)")
        let rescaled = try rangeRun(physical: false, target: .pan, value: value,
                                    script: .separate(from: dry.reads - 1, min: 0, max: 254, rawFactor: 2))
        #expect(rescaled.reads == dry.reads)
        #expect(rescaled.state != "A")
        let rescaleFlag = try #require(rescaled.body["range_changed"] as? Bool, "\(rescaled.body)")
        #expect(rescaleFlag)
        #expect(rescaled.body["range_at_write"] != nil)
        #expect(rescaled.body["range_observed"] != nil)
        let flagrescaledbodyreachedtarget = try #require(rescaled.body["reached_target"] as? Bool)
        #expect(!flagrescaledbodyreachedtarget)
        let detail = rescaled.body["reason_detail"] as? String ?? ""
        #expect(!detail.contains("further from the target"), "no movement is attributed across scales: \(detail)")
    }

    /// The final reads all fail after a fine write and a rescale that kept the public value. The
    /// fine phase's own read is on the new scale; with no settled final sample it must not be read
    /// as the write moving away, and the range that still reads says the scale changed.
    @Test func aRescaleFollowedByFailingFinalReadsIsNotReadAsMovingAwayFromTheTarget() throws {
        let run = try rangeRun(physical: false, target: .pan, value: 0.3,
                               script: .rescaleAfterFineWrite(min: 0, max: 254, rawFactor: 2))
        #expect(run.state != "A", "\(run.body)")
        let fine = run.body["fine_steps"] as? Int ?? 0
        #expect(fine >= 1, "the run must contain a fine write: \(run.body)")
        let detail = run.body["reason_detail"] as? String ?? ""
        #expect(!detail.contains("further from the target"), "no movement is attributed across scales: \(detail)")
        let rangeChanged = try #require(run.body["range_changed"] as? Bool, "\(run.body)")
        #expect(rangeChanged)
        let reachedTarget = try #require(run.body["reached_target"] as? Bool)
        #expect(!reachedTarget)
    }

    // MARK: - ROUND1-ESCAPE-01: a stale sample from a control that left during the deciding read

    /// A physical control is removed during the deciding read and that read is the last one the
    /// settling window allows (the read itself takes 30 ms of virtual time). The sample still has a
    /// raw value, but it has no public value and was never settled, so neither attainment flag is
    /// true.
    @Test(arguments: [AccessibilityChannel.MixerTarget.volume, AccessibilityChannel.MixerTarget.pan])
    func aControlThatLeavesDuringTheDecidingReadClaimsNoAttainment(target: AccessibilityChannel.MixerTarget) throws {
        let value = target == .volume ? AXValueExtractors.logicMixerFaderPositionToContract(110.0 / 233.0) : 1.0
        let range: (min: Double, max: Double) = target == .volume ? (0, 233) : (-64, 63)
        let answer: @Sendable (Int, Double) -> MixerRangeTestSupport.BatchAnswer = { _, raw in
            .snapshot(raw: raw, min: range.min, max: range.max)
        }
        let dry = try rangeRun(physical: true, target: target, value: value, script: .batch(answer))
        #expect(dry.state == "A", "the dry run must be State A: \(dry.body)")
        let left = try rangeRun(physical: true, target: target, value: value, script: .batch(answer),
                                onBatchCall: { call, fixture, clock in
            if call == 2 {
                fixture.b.setChildren(fixture.mixer, [fixture.strips[1]])
                clock.now += 0.030
            }
        })
        #expect(left.state != "A", "\(left.body)")
        #expect(left.body["observed"] is NSNull, "\(left.body)")
        let reachedTarget = try #require(left.body["reached_target"] as? Bool)
        #expect(!reachedTarget)
        let reachedExact = try #require(left.body["reached_exact"] as? Bool)
        #expect(!reachedExact)
    }

    // MARK: - MIXER-RANGE-04: the retry of the final read

    /// A valid value with a maximum that is missing for two attempts: the read is retried with the
    /// same backoff as a dropped value read (25 ms, then 50 ms) and recovers, State A.
    @Test(arguments: [false, true])
    func aBoundThatIsTemporarilyMissingIsRetriedAndRecovers(physical: Bool) throws {
        let target = AccessibilityChannel.MixerTarget.pan
        let value = physical ? 1.0 : 0.0
        let range: (min: Double, max: Double) = physical ? (-64, 63) : (0, 127)
        let run = try rangeRun(physical: physical, target: target, value: value, script: .batch({ call, raw in
            call <= 2 ? .missingMaximum(raw: raw, min: range.min) : .snapshot(raw: raw, min: range.min, max: range.max) }))
        #expect(run.state == "A", "\(run.body)")
        #expect(Array(run.sleeps.prefix(2)) == [25_000, 50_000], "\(run.sleeps)")
    }

    /// A physical control that is already gone when the final read starts is not retried: no
    /// backoff sleep is taken, only the settle loop's own short steps (virtual time).
    @Test(arguments: [AccessibilityChannel.MixerTarget.volume, AccessibilityChannel.MixerTarget.pan])
    func aControlThatIsGoneIsNotRetried(target: AccessibilityChannel.MixerTarget) throws {
        let value = target == .volume ? AXValueExtractors.logicMixerFaderPositionToContract(110.0 / 233.0) : 1.0
        let dry = try rangeRun(physical: true, target: target, value: value,
                               script: .separate(from: nil, min: 0, max: 0, rawFactor: 1))
        #expect(dry.state == "A", "the dry run must be State A: \(dry.body)")
        // The strip leaves right after the last read before the two final samples.
        let gone = try rangeRun(physical: true, target: target, value: value,
                                script: .separate(from: nil, min: 0, max: 0, rawFactor: 1),
                                leaveAtRead: dry.reads - 2)
        #expect(gone.state != "A", "\(gone.body)")
        #expect(gone.reads == dry.reads - 2, "no value is read once the control is gone")
        #expect(gone.sleeps.allSatisfy { $0 == 2_000 }, "no retry backoff for a control that is gone: \(gone.sleeps)")
        #expect(gone.sleeps.reduce(0, { $0 + Int($1) }) <= 30_000)
    }

    // MARK: - MIXER-RANGE-03: a non-finite bound never reaches the receipt

    /// Finite endpoints can still make an unusable range: the span overflows, and normalization
    /// of a raw value at the upper bound comes out NaN. The conversion result is checked too.
    @Test func aRangeWhoseSpanOverflowsKeepsTheReceipt() throws {
        let value = AXValueExtractors.logicMixerFaderPositionToContract(110.0 / 233.0)
        let dry = try rangeRun(physical: true, target: .volume, value: value,
                               script: .separate(from: nil, min: 0, max: 0, rawFactor: 1))
        #expect(dry.state == "A", "the dry run must be State A: \(dry.body)")
        let broken = try rangeRun(
            physical: true, target: .volume, value: value,
            script: .separate(from: dry.reads - 1, min: -Double.greatestFiniteMagnitude,
                              max: Double.greatestFiniteMagnitude, rawFactor: 1,
                              rawValue: Double.greatestFiniteMagnitude))
        #expect(broken.body["error"] as? String != "honest_contract_encode_failed", "\(broken.body)")
        #expect(broken.state == "B")
        #expect(broken.body["reason"] as? String == "readback_unavailable")
        let unusable = try #require(broken.body["range_unusable"] as? Bool, "\(broken.body)")
        #expect(unusable)
        let reachedTarget = try #require(broken.body["reached_target"] as? Bool)
        #expect(!reachedTarget)
    }

    @Test(arguments: [(true, AccessibilityChannel.MixerTarget.volume), (false, AccessibilityChannel.MixerTarget.pan)])
    func aNonFiniteBoundAfterActuationKeepsTheReceipt(
        physical: Bool, target: AccessibilityChannel.MixerTarget
    ) throws {
        let value = target == .volume ? AXValueExtractors.logicMixerFaderPositionToContract(110.0 / 233.0) : 0.4
        let dry = try rangeRun(physical: physical, target: target, value: value,
                               script: .separate(from: nil, min: 0, max: 0, rawFactor: 1))
        #expect(dry.state == "A", "the dry run must be State A: \(dry.body)")
        let broken = try rangeRun(physical: physical, target: target, value: value,
                                  script: .separate(from: dry.reads - 1, min: 0, max: .infinity, rawFactor: 1))
        #expect(broken.body["error"] as? String != "honest_contract_encode_failed", "\(broken.body)")
        #expect(broken.state == "B")
        #expect(broken.body["reason"] as? String == "readback_unavailable")
        let flagbrokenbodyrangeunusable = try #require(broken.body["range_unusable"] as? Bool)
        #expect(flagbrokenbodyrangeunusable)
        #expect(broken.body["observed_raw"] is Double, "the write evidence that is available stays")
    }

    @Test func publishedReferenceSurvivesSamePhysicalStripReorderForOutput() async throws {
        try await FeatureFlags.withAdr002TargetRefForTests(true) {
            let fixture = try Fixture()
            let (cache, registry, router, rows) = try await publish(fixture)
            let reference = try #require(rows[0]["mixer_strip_ref"] as? String)
            fixture.reorder([1, 0])
            let result = await MixerDispatcher.handle(command: "set_output_verified",
                params: ["target_ref": .string(reference), "destination": .object(["kind": .string("physical"),
                         "ports": .array([.int(3), .int(4)])])], router: router, cache: cache,
                targetRegistry: registry, liveTrackName: { [0: "A", 1: "B"][$0] }, liveTrackNames: { [0: "A", 1: "B"] }, verifiedGate: VerifiedOpGate())
            let body = try #require(sharedJSONObject(sharedToolText(result)))
            #expect(body["state"] as? String == "A")
            #expect(body["target_ref"] as? String == reference)
            #expect(fixture.b.attributeValue(fixture.outputs[0], kAXDescriptionAttribute as String) as? String == "Output 3-4")
            #expect(fixture.b.attributeValue(fixture.outputs[1], kAXDescriptionAttribute as String) as? String == "Stereo Output")
            #expect(fixture.mutations.contains { CFEqual($0.0, fixture.outputs[0]) && $0.1 == kAXPressAction as String })
            #expect(!fixture.mutations.contains { CFEqual($0.0, fixture.outputs[1]) })
        }
    }

    @Test(arguments: [-1.0, 2.0, 0.9, Double.nan, Double.infinity, -Double.infinity], ["play", "record"])
    func malformedTransportDoesNotClaimPlayingOrRecording(value: Double, control: String) async throws {
        try await FeatureFlags.withAdr002TargetRefForTests(true) {
            let fixture = try Fixture()
            let (cache, registry, router, rows) = try await publish(fixture)
            let reference = try #require(rows[0]["mixer_strip_ref"] as? String)
            let checkbox = fixture.b.element(control == "play" ? 2_910_301 : 2_910_302)
            fixture.b.setAttribute(checkbox, kAXValueAttribute as String, NSNumber(value: value))
            let result = await MixerDispatcher.handle(command: "set_output_verified",
                params: ["target_ref": .string(reference), "destination": .object(["kind": .string("physical"),
                         "ports": .array([.int(3), .int(4)])])], router: router, cache: cache,
                targetRegistry: registry, liveTrackName: { [0: "A", 1: "B"][$0] }, liveTrackNames: { [0: "A", 1: "B"] }, verifiedGate: VerifiedOpGate())
            let body = try #require(sharedJSONObject(sharedToolText(result)))
            #expect(body["state"] as? String == "C")
            #expect(body["error"] as? String == "transport_state_unknown")
            #expect(body["transport"] == nil, "a nonbinary reading is not observed playing or recording")
            let playRead = try #require(body["transport_play_read"] as? Bool)
            let recordRead = try #require(body["transport_record_read"] as? Bool)
            if control == "play" {
                #expect(!playRead)
                #expect(recordRead)
            } else {
                #expect(playRead)
                #expect(!recordRead)
            }
            let attempted = try #require(body["write_attempted"] as? Bool)
            #expect(!attempted)
            #expect(fixture.mutations.isEmpty)
            #expect(fixture.b.attributeValue(fixture.outputs[0], kAXDescriptionAttribute as String) as? String == "Stereo Output")
        }
    }

    @Test(arguments: [false, true])
    func mixerOnlyAuxGetsIndependentUsableReference(background: Bool) async throws {
        try await FeatureFlags.withAdr002TargetRefForTests(true) {
            let fixture = try Fixture(aux: true)
            let (cache, registry, router, rows) = try await publish(fixture, background: background)
            let reference = try #require(rows[2]["mixer_strip_ref"] as? String)
            #expect(Set(rows.compactMap { $0["mixer_strip_ref"] as? String }).count == 3)
            let result = await MixerDispatcher.handle(command: "set_volume",
                params: ["target_ref": .string(reference), "value": .double(AXValueExtractors.logicMixerFaderPositionToContract(110.0 / 233.0))], router: router, cache: cache,
                targetRegistry: registry, liveTrackName: { [0: "A", 1: "B"][$0] }, liveTrackNames: { [0: "A", 1: "B"] }, verifiedGate: VerifiedOpGate())
            #expect(sharedJSONObject(sharedToolText(result))?["state"] as? String == "A")
            #expect(fixture.value(fixture.volumes[2]) == 110)
            #expect(!fixture.mutations.isEmpty && fixture.mutations.allSatisfy { CFEqual($0.0, fixture.volumes[2]) })
        }
    }

    @Test func mismatchedProjectMetadataCannotIssuePhysicalAuthority() async throws {
        try await FeatureFlags.withAdr002TargetRefForTests(true) {
            let fixture = try Fixture()
            fixture.reportedProjectPath = fixture.bundle.appendingPathComponent("other.logicx").path
            var refused = false
            do { _ = try await publish(fixture, background: true) }
            catch { refused = true }
            #expect(refused, "a physical B-document observation cannot be issued under another cached project")
            #expect(fixture.mutations.isEmpty)
        }
    }

    @Test(arguments: [false, true])
    func duplicateDisplayNamesAndResourceReadOrderRetainIndependentPhysicalReferences(tracksFirst: Bool) async throws {
        try await FeatureFlags.withAdr002TargetRefForTests(true) {
            let fixture = try Fixture(aux: true, duplicateNames: true)
            let (cache, registry, router, rows) = try await publish(fixture, background: true, tracksFirst: tracksFirst)
            let references = rows.compactMap { $0["mixer_strip_ref"] as? String }
            #expect(references.count == 3 && Set(references).count == 3)
            _ = try await ResourceHandlers.read(uri: "logic://tracks", cache: cache, router: router,
                                                targetRegistry: registry, fileReader: .unavailable)
            let again = try await resourceRows(cache, registry, router)
            #expect(again.compactMap { $0["mixer_strip_ref"] as? String } == references)
            let individual = try await ResourceHandlers.read(uri: "logic://mixer/1", cache: cache, router: router,
                                                            targetRegistry: registry, fileReader: .unavailable)
            #expect((sharedJSONObject(sharedResourceText(individual))?["strip"] as? [String: Any])?["mixer_strip_ref"] as? String == references[1])
            let result = await MixerDispatcher.handle(command: "set_pan", params: ["target_ref": .string(references[1]), "value": .double(-1)],
                router: router, cache: cache, targetRegistry: registry, liveTrackName: { [0: "Same", 1: "Same"][$0] },
                liveTrackNames: { [0: "Same", 1: "Same"] }, verifiedGate: VerifiedOpGate())
            #expect(sharedJSONObject(sharedToolText(result))?["state"] as? String == "A")
            #expect(fixture.value(fixture.pans[1]) == -64)
            #expect(fixture.mutations.allSatisfy { CFEqual($0.0, fixture.pans[1]) })
        }
    }

    @Test func physicalReferenceIsStableAcrossTypedRefreshAfterReorder() async throws {
        try await FeatureFlags.withAdr002TargetRefForTests(true) {
            let fixture = try Fixture(aux: true)
            let (cache, registry, router, before) = try await publish(fixture, background: true)
            let bReference = try #require(before[0]["mixer_strip_ref"] as? String)
            let auxReference = try #require(before[2]["mixer_strip_ref"] as? String)
            fixture.reorder([2, 1, 0])
            let poller = StatePoller(axChannel: fixture.channel(), cache: cache,
                runtime: .init(hasVisibleWindow: { true }, projectFileReader: .unavailable, keyboardFocus: { .notTextEditing }))
            #expect(await poller.refreshNow())
            let after = try await resourceRows(cache, registry, router)
            #expect(after[0]["mixer_strip_ref"] as? String == auxReference)
            #expect(after[2]["mixer_strip_ref"] as? String == bReference)
            let result = await MixerDispatcher.handle(command: "set_volume",
                params: ["target_ref": .string(auxReference), "value": .double(AXValueExtractors.logicMixerFaderPositionToContract(110.0 / 233.0))],
                router: router, cache: cache, targetRegistry: registry, liveTrackName: { [0: "A", 1: "B"][$0] }, liveTrackNames: { [0: "A", 1: "B"] }, verifiedGate: VerifiedOpGate())
            #expect(sharedJSONObject(sharedToolText(result))?["state"] as? String == "A")
            #expect(fixture.value(fixture.volumes[2]) == 110)
            #expect(fixture.mutations.allSatisfy { CFEqual($0.0, fixture.volumes[2]) })
        }
    }

    @Test(arguments: ["replaced", "removed", "document", "epoch", "topology"])
    func stalePhysicalOwnerOrMembershipNeverActs(change: String) async throws {
        try await FeatureFlags.withAdr002TargetRefForTests(true) {
            let fixture = try Fixture()
            let (cache, registry, router, rows) = try await publish(fixture)
            let reference = try #require(rows[0]["mixer_strip_ref"] as? String)
            switch change {
            case "replaced":
                let replacement = fixture.b.element(2_911_000)
                fixture.b.setRole(replacement, kAXLayoutItemRole as String)
                fixture.b.setChildren(replacement, fixture.b.makeAXRuntime().children(fixture.strips[0]))
                fixture.b.setChildren(fixture.mixer, [replacement, fixture.strips[1]])
            case "removed": fixture.reorder([1])
            case "document": fixture.b.setAttribute(fixture.window, kAXDocumentAttribute as String, fixture.bundle.appendingPathComponent("other.logicx").absoluteString)
            case "epoch": await registry.bumpProjectEpoch()
            default: await registry.bumpTopologyGeneration()
            }
            let result = await MixerDispatcher.handle(command: "set_volume", params: ["target_ref": .string(reference), "value": .double(0.6)],
                router: router, cache: cache, targetRegistry: registry, liveTrackName: { [0: "A", 1: "B"][$0] }, liveTrackNames: { [0: "A", 1: "B"] }, verifiedGate: VerifiedOpGate())
            #expect(sharedJSONObject(sharedToolText(result))?["error"] as? String == "stale_target_reference")
            #expect(fixture.mutations.isEmpty)
        }
    }

    @Test(arguments: [false, true])
    func trackReferenceAndExplicitIndexPreserveArrangeHeaderWrites(useReference: Bool) async throws {
        try await FeatureFlags.withAdr002TargetRefForTests(true) {
            let fixture = try Fixture()
            let (cache, registry, router, _) = try await publish(fixture)
            let resource = try await ResourceHandlers.read(uri: "logic://tracks", cache: cache, router: router,
                                                         targetRegistry: registry, fileReader: .unavailable)
            let first = try #require((sharedJSONObject(sharedResourceText(resource))?["data"] as? [[String: Any]])?.first)
            let reference = try #require(first["track_ref"] as? String)
            var params: [String: Value] = ["value": .double(AXValueExtractors.logicMixerFaderPositionToContract(110.0 / 233.0))]
            if useReference { params["target_ref"] = .string(reference) } else { params["track"] = .int(0) }
            let result = await MixerDispatcher.handle(command: "set_volume", params: params, router: router, cache: cache,
                targetRegistry: registry, liveTrackName: { [0: "A", 1: "B"][$0] }, liveTrackNames: { [0: "A", 1: "B"] }, verifiedGate: VerifiedOpGate())
            #expect(sharedJSONObject(sharedToolText(result))?["state"] as? String == "A")
            #expect(fixture.value(fixture.headerVolumes[0]) == 110)
            #expect(fixture.mutations.allSatisfy { CFEqual($0.0, fixture.headerVolumes[0]) })
            #expect(fixture.volumes.allSatisfy { fixture.value($0) == 100 })
        }
    }

    @Test func jsonRoundTripCannotManufacturePhysicalAuthority() async throws {
        try await FeatureFlags.withAdr002TargetRefForTests(true) {
            let fixture = try Fixture()
            let (cache, registry, router, _) = try await publish(fixture)
            let native = await cache.getChannelStrips()
            let imported = try JSONDecoder().decode([ChannelStripState].self, from: JSONEncoder().encode(native))
            #expect(imported.allSatisfy { $0.physicalBinding == nil })
            await cache.updateChannelStrips(imported)
            let rows = try await resourceRows(cache, registry, router)
            #expect(rows.allSatisfy { $0["mixer_strip_ref"] == nil })
            #expect(fixture.mutations.isEmpty)
        }
    }

    @Test(arguments: [false, true])
    func coldIndividualStripFirstBootstrapsTheSamePhysicalReference(auxOnly: Bool) async throws {
        try await FeatureFlags.withAdr002TargetRefForTests(true) {
            let fixture = try Fixture(aux: true)
            let cache = StateCache(); let registry = TargetRegistry(); let router = ChannelRouter()
            if auxOnly { fixture.b.setChildren(fixture.b.element(2_910_003), []) }
            let channel = fixture.channel(); await router.register(channel)
            let poller = StatePoller(axChannel: channel, cache: cache,
                runtime: .init(hasVisibleWindow: { true }, projectFileReader: .unavailable, keyboardFocus: { .notTextEditing }))
            #expect(await poller.refreshNow())
            if auxOnly { #expect(await cache.getTracks().isEmpty) }
            #expect(await registry.currentProjectIdentity == nil)
            let index = auxOnly ? 2 : 0
            let first = try await ResourceHandlers.read(uri: "logic://mixer/\(index)", cache: cache, router: router,
                                                      targetRegistry: registry, fileReader: .unavailable)
            let reference = try #require((sharedJSONObject(sharedResourceText(first))?["strip"] as? [String: Any])?["mixer_strip_ref"] as? String)
            let all = try await resourceRows(cache, registry, router)
            #expect(all[index]["mixer_strip_ref"] as? String == reference)
            _ = try await ResourceHandlers.read(uri: "logic://tracks", cache: cache, router: router,
                                                targetRegistry: registry, fileReader: .unavailable)
            let again = try await resourceRows(cache, registry, router)
            #expect(again[index]["mixer_strip_ref"] as? String == reference)
            let result = await MixerDispatcher.handle(command: "set_pan", params: ["target_ref": .string(reference), "value": .double(1)],
                router: router, cache: cache, targetRegistry: registry, liveTrackName: { [0: "A", 1: "B"][$0] }, liveTrackNames: { [0: "A", 1: "B"] }, verifiedGate: VerifiedOpGate())
            #expect(sharedJSONObject(sharedToolText(result))?["state"] as? String == "A")
            #expect(fixture.value(fixture.pans[index]) == 63)
            #expect(fixture.mutations.allSatisfy { CFEqual($0.0, fixture.pans[index]) })
        }
    }

    @Test(arguments: [false, true])
    func changedCurrentProjectCannotReviveAnOldPhysicalReference(publishProjectReference: Bool) async throws {
        try await FeatureFlags.withAdr002TargetRefForTests(true) {
            let fixture = try Fixture()
            let (cache, registry, router, rows) = try await publish(fixture, background: true)
            let reference = try #require(rows[0]["mixer_strip_ref"] as? String)
            let changedPath = fixture.bundle.appendingPathComponent("other.logicx").path
            fixture.reportedProjectPath = changedPath
            let poller = StatePoller(axChannel: fixture.channel(), cache: cache,
                runtime: .init(hasVisibleWindow: { true }, projectFileReader: .unavailable, keyboardFocus: { .notTextEditing }))
            #expect(await poller.refreshNow())
            if publishProjectReference {
                _ = try await ResourceHandlers.read(uri: "logic://project/info", cache: cache, router: router,
                                                    targetRegistry: registry, fileReader: .unavailable)
                #expect(await registry.currentProjectIdentity?.projectFilePath == changedPath)
            }
            let result = await MixerDispatcher.handle(command: "set_volume", params: ["target_ref": .string(reference), "value": .double(0.6)],
                router: router, cache: cache, targetRegistry: registry, liveTrackName: { [0: "A", 1: "B"][$0] }, liveTrackNames: { [0: "A", 1: "B"] }, verifiedGate: VerifiedOpGate())
            #expect(sharedJSONObject(sharedToolText(result))?["error"] as? String == "stale_target_reference")
            #expect(fixture.mutations.isEmpty)
        }
    }

    @Test func physicalControlReplacementImmediatelyBeforeActionIsStaleWithoutActuation() async throws {
        try await FeatureFlags.withAdr002TargetRefForTests(true) {
            let fixture = try Fixture()
            let (cache, registry, router, rows) = try await publish(fixture)
            let reference = try #require(rows[0]["mixer_strip_ref"] as? String)
            let replacement = fixture.b.element(2_912_000)
            for key in [kAXRoleAttribute, kAXDescriptionAttribute, kAXValueAttribute, kAXMinValueAttribute, kAXMaxValueAttribute] {
                fixture.b.setAttribute(replacement, key as String, try #require(fixture.b.attributeValue(fixture.volumes[0], key as String)))
            }
            fixture.b.setChildren(replacement, [])
            let once = Once()
            fixture.onAttributeRead = { element, attribute in
                if attribute == kAXValueAttribute as String, CFEqual(element, fixture.volumes[0]), once.take() {
                    let children = fixture.b.makeAXRuntime().children(fixture.strips[0])
                    fixture.b.setChildren(fixture.strips[0], children.map { CFEqual($0, element) ? replacement : $0 })
                }
            }
            defer { fixture.onAttributeRead = nil }
            let result = await MixerDispatcher.handle(command: "set_volume", params: ["target_ref": .string(reference), "value": .double(0.6)],
                router: router, cache: cache, targetRegistry: registry, liveTrackName: { [0: "A", 1: "B"][$0] }, liveTrackNames: { [0: "A", 1: "B"] }, verifiedGate: VerifiedOpGate())
            #expect(sharedJSONObject(sharedToolText(result))?["error"] as? String == "stale_target_reference")
            #expect(fixture.mutations.isEmpty)
            #expect(fixture.value(replacement) == 100)
        }
    }

    @Test(arguments: [false, true])
    func physicalPanNeverUsesControlOrderOrFirstDuplicate(duplicate: Bool) async throws {
        try await FeatureFlags.withAdr002TargetRefForTests(true) {
            let fixture = try Fixture()
            var children = fixture.b.makeAXRuntime().children(fixture.strips[0])
            if duplicate {
                fixture.b.setAttribute(fixture.pans[0], kAXDescriptionAttribute as String, "Pan")
                let second = fixture.b.element(2_913_000)
                fixture.b.setRole(second, kAXSliderRole as String)
                fixture.b.setAttribute(second, kAXDescriptionAttribute as String, "Pan")
                fixture.b.setAttribute(second, kAXValueAttribute as String, 0.0)
                fixture.b.setAttribute(second, kAXMinValueAttribute as String, -64.0)
                fixture.b.setAttribute(second, kAXMaxValueAttribute as String, 63.0)
                fixture.b.setChildren(second, [])
                children.append(second)
            } else {
                children.removeAll { CFEqual($0, fixture.volumes[0]) || CFEqual($0, fixture.pans[0]) }
                children += [fixture.pans[0], fixture.volumes[0]]
            }
            fixture.b.setChildren(fixture.strips[0], children)
            let (cache, registry, router, rows) = try await publish(fixture)
            let reference = try #require(rows[0]["mixer_strip_ref"] as? String)
            let result = await MixerDispatcher.handle(command: "set_pan", params: ["target_ref": .string(reference), "value": .double(1)],
                router: router, cache: cache, targetRegistry: registry, liveTrackName: { [0: "A", 1: "B"][$0] }, liveTrackNames: { [0: "A", 1: "B"] }, verifiedGate: VerifiedOpGate())
            if duplicate {
                #expect(sharedJSONObject(sharedToolText(result))?["state"] as? String == "C")
                #expect(fixture.mutations.isEmpty)
            } else {
                #expect(sharedJSONObject(sharedToolText(result))?["state"] as? String == "A")
                #expect(fixture.value(fixture.pans[0]) == 63)
                #expect(fixture.mutations.allSatisfy { CFEqual($0.0, fixture.pans[0]) })
            }
            #expect(fixture.value(fixture.volumes[0]) == 100)
        }
    }

    @Test func nativePhysicalRowsDoNotInventPositionalTrackRoutingEdges() async throws {
        try await FeatureFlags.withAdr002TargetRefForTests(true) {
            let fixture = try Fixture()
            fixture.b.setAttribute(fixture.outputs[0], kAXDescriptionAttribute as String, "Bus 1")
            let (cache, registry, router, rows) = try await publish(fixture, background: true)
            #expect(rows[0]["output"] as? String == "Bus 1")
            let resource = try await ResourceHandlers.read(uri: "logic://mixer", cache: cache, router: router,
                                                         targetRegistry: registry, fileReader: .unavailable)
            let graph = try #require(sharedJSONObject(sharedResourceText(resource))?["routing_graph"] as? [String: Any])
            #expect(try #require(graph["edges"] as? [[String: Any]]).isEmpty)
            let nodes = try #require(graph["nodes"] as? [[String: Any]])
            #expect(Set(nodes.compactMap { $0["id"] as? String }) == Set(rows.compactMap { $0["mixer_strip_ref"] as? String }))
            #expect(nodes.allSatisfy { $0["kind"] as? String == "physical_strip" },
                    "the B strip is not proven to belong to Arrange A merely because both have ordinal zero")
            #expect(fixture.mutations.isEmpty)
        }
    }

    @Test(arguments: ["late_role_absent", "late_help_failed", "late_children_failed", "depth_omitted_slider"])
    func physicalPanRequiresEveryPotentialCandidateExamined(shape: String) async throws {
        try await FeatureFlags.withAdr002TargetRefForTests(true) {
            let fixture = try Fixture()
            fixture.b.setAttribute(fixture.pans[0], kAXDescriptionAttribute as String, "Pan")
            let (cache, registry, router, rows) = try await publish(fixture)
            let reference = try #require(rows[0]["mixer_strip_ref"] as? String)
            let late = fixture.b.element(2_914_000)
            fixture.b.setRole(late, kAXSliderRole as String)
            fixture.b.setAttribute(late, kAXDescriptionAttribute as String, "Pan")
            fixture.b.setAttribute(late, kAXValueAttribute as String, 0.0)
            fixture.b.setAttribute(late, kAXMinValueAttribute as String, -64.0)
            fixture.b.setAttribute(late, kAXMaxValueAttribute as String, 63.0)
            fixture.b.setChildren(late, [])
            var tail = late
            if shape == "depth_omitted_slider" {
                // The extra candidate is at depth five. A depth-four walk must not
                // promote its unexamined subtree into proof of a unique named pan.
                for offset in 1...4 {
                    let group = fixture.b.element(2_914_000 + offset)
                    fixture.b.setRole(group, kAXGroupRole as String)
                    fixture.b.setChildren(group, [tail])
                    tail = group
                }
            }
            fixture.b.setChildren(fixture.strips[0], fixture.b.makeAXRuntime().children(fixture.strips[0]) + [tail])
            if shape == "late_role_absent" || shape == "late_help_failed" {
                fixture.attributeReadResult = { element, attribute in
                    guard CFEqual(element, late) else { return nil }
                    if shape == "late_role_absent", attribute == kAXRoleAttribute as String {
                        return .failure(.init(raw: AXError.noValue.rawValue))
                    }
                    if shape == "late_help_failed", attribute == kAXHelpAttribute as String {
                        return .failure(.init(raw: AXError.cannotComplete.rawValue))
                    }
                    return nil
                }
            } else if shape == "late_children_failed" {
                fixture.childrenReadResult = { CFEqual($0, late) ? .failure(.init(raw: AXError.cannotComplete.rawValue)) : nil }
            }
            let result = await MixerDispatcher.handle(command: "set_pan", params: ["target_ref": .string(reference), "value": .double(1)],
                router: router, cache: cache, targetRegistry: registry, liveTrackName: { [0: "A", 1: "B"][$0] }, liveTrackNames: { [0: "A", 1: "B"] }, verifiedGate: VerifiedOpGate())
            #expect(sharedJSONObject(sharedToolText(result))?["state"] as? String == "C")
            #expect(fixture.mutations.isEmpty)
            #expect(fixture.value(fixture.pans[0]) == 0)
            #expect(fixture.value(late) == 0)
            #expect(fixture.value(fixture.volumes[0]) == 100)
        }
    }

    @Test(arguments: ["duplicate_membership", "missing_window", "wrong_mixer_owner"])
    func physicalMembershipAndWindowOwnerMustRemainUnique(change: String) async throws {
        try await FeatureFlags.withAdr002TargetRefForTests(true) {
            let fixture = try Fixture()
            let (cache, registry, router, rows) = try await publish(fixture)
            let reference = try #require(rows[0]["mixer_strip_ref"] as? String)
            if change == "duplicate_membership" {
                fixture.b.setChildren(fixture.mixer, [fixture.strips[0], fixture.strips[1], fixture.strips[0]])
            } else if change == "missing_window" {
                fixture.b.setAttribute(fixture.app, kAXWindowsAttribute as String, [AXUIElement]())
            } else {
                fixture.b.setChildren(fixture.window, fixture.b.makeAXRuntime().children(fixture.window).filter { !CFEqual($0, fixture.mixer) })
            }
            let result = await MixerDispatcher.handle(command: "set_pan", params: ["target_ref": .string(reference), "value": .double(1)],
                router: router, cache: cache, targetRegistry: registry, liveTrackName: { [0: "A", 1: "B"][$0] }, liveTrackNames: { [0: "A", 1: "B"] }, verifiedGate: VerifiedOpGate())
            #expect(sharedJSONObject(sharedToolText(result))?["error"] as? String == "stale_target_reference")
            #expect(fixture.mutations.isEmpty)
        }
    }

    @Test func disablingReferencesDoesNotDisableLegacyTrackWritesOrIssuePhysicalRefs() async throws {
        let fixture = try Fixture()
        let (cache, registry, router, reference) = try await FeatureFlags.withAdr002TargetRefForTests(true) {
            let (cache, registry, router, rows) = try await publish(fixture, background: true)
            return (cache, registry, router, try #require(rows[0]["mixer_strip_ref"] as? String))
        }
        try await FeatureFlags.withAdr002TargetRefForTests(false) {
            let rows = try await resourceRows(cache, registry, router)
            #expect(rows.allSatisfy { $0["mixer_strip_ref"] == nil })
            let refused = await MixerDispatcher.handle(command: "set_volume", params: ["target_ref": .string(reference), "value": .double(0.6)],
                router: router, cache: cache, targetRegistry: registry, liveTrackName: { [0: "A", 1: "B"][$0] }, liveTrackNames: { [0: "A", 1: "B"] }, verifiedGate: VerifiedOpGate())
            #expect(sharedJSONObject(sharedToolText(refused))?["state"] as? String == "C")
            #expect(fixture.mutations.isEmpty)
            let legacy = await MixerDispatcher.handle(command: "set_volume",
                params: ["track": .int(0), "value": .double(AXValueExtractors.logicMixerFaderPositionToContract(110.0 / 233.0))],
                router: router, cache: cache, targetRegistry: registry, liveTrackName: { [0: "A", 1: "B"][$0] }, liveTrackNames: { [0: "A", 1: "B"] }, verifiedGate: VerifiedOpGate())
            #expect(sharedJSONObject(sharedToolText(legacy))?["state"] as? String == "A")
            #expect(fixture.value(fixture.headerVolumes[0]) == 110)
            #expect(fixture.volumes.allSatisfy { fixture.value($0) == 100 })
            #expect(fixture.mutations.allSatisfy { CFEqual($0.0, fixture.headerVolumes[0]) })
        }
    }

    @Test func scheduledBackgroundCycleRetainsIndependentPhysicalMixerAuthority() async throws {
        try await FeatureFlags.withAdr002TargetRefForTests(true) {
            let fixture = try Fixture(aux: true)
            fixture.b.setChildren(fixture.b.element(2_910_003), [])
            let cache = StateCache(); let registry = TargetRegistry(); let router = ChannelRouter()
            let channel = fixture.channel(); await router.register(channel)
            let (finished, completion) = AsyncStream<Void>.makeStream()
            let poller = StatePoller(axChannel: channel, cache: cache,
                runtime: .init(hasVisibleWindow: { true }, dialogPresent: { false }, sleep: { _ in
                    completion.finish(); throw CancellationError()
                }, blockingDialogInfo: { nil }, projectFileReader: .unavailable, keyboardFocus: { .notTextEditing }))
            await poller.start()
            for await _ in finished {}
            await poller.stop()
            #expect(await cache.getTracks().isEmpty)
            #expect(await registry.currentProjectIdentity == nil)
            let rows = try await resourceRows(cache, registry, router)
            let reference = try #require(rows[2]["mixer_strip_ref"] as? String)
            #expect(Set(rows.compactMap { $0["mixer_strip_ref"] as? String }).count == 3)
            let result = await MixerDispatcher.handle(command: "set_pan", params: ["target_ref": .string(reference), "value": .double(1)],
                router: router, cache: cache, targetRegistry: registry, liveTrackName: { _ in nil }, liveTrackNames: { [:] }, verifiedGate: VerifiedOpGate())
            #expect(sharedJSONObject(sharedToolText(result))?["state"] as? String == "A")
            #expect(fixture.value(fixture.pans[2]) == 63)
            #expect(fixture.mutations.allSatisfy { CFEqual($0.0, fixture.pans[2]) })
        }
    }

    @Test(arguments: [false, true])
    func JSONFallbackCannotManufacturePhysicalAuthorityAndTypedFailureNeverFallsBack(typedUnread: Bool) async throws {
        try await FeatureFlags.withAdr002TargetRefForTests(true) {
            let fixture = try Fixture()
            let jsonRead = Once()
            let cache = StateCache(); let registry = TargetRegistry(); let router = ChannelRouter()
            let channel = fixture.channel(typedMixer: typedUnread, typedUnread: typedUnread,
                onJSONMixerRead: { _ = jsonRead.take() })
            await router.register(channel)
            let poller = StatePoller(axChannel: channel, cache: cache,
                runtime: .init(hasVisibleWindow: { true }, projectFileReader: .unavailable, keyboardFocus: { .notTextEditing }))
            #expect(await poller.refreshNow())
            let cached = await cache.getChannelStrips()
            if typedUnread {
                #expect(cached.isEmpty)
                #expect(jsonRead.take(), "the unread typed provider must not cause a second JSON acquisition")
            } else {
                #expect(cached.count == 2)
                #expect(!jsonRead.take(), "the absent typed provider retains the existing JSON transport")
                #expect(cached.allSatisfy { $0.physicalBinding == nil })
                let rows = try await resourceRows(cache, registry, router)
                #expect(rows.allSatisfy { $0["mixer_strip_ref"] == nil })
            }
            #expect(fixture.mutations.isEmpty)
        }
    }

    @Test(arguments: ["set_volume", "set_pan", "set_output_verified"])
    func physicalWriteReceiptsDoNotClaimArrangeTrackAssociation(command: String) async throws {
        try await FeatureFlags.withAdr002TargetRefForTests(true) {
            let fixture = try Fixture(aux: true)
            let (cache, registry, router, rows) = try await publish(fixture, background: true)
            let reference = try #require(rows[0]["mixer_strip_ref"] as? String)
            fixture.reorder([2, 1, 0])
            let params: [String: Value] = command == "set_output_verified"
                ? ["target_ref": .string(reference), "destination": .object(["kind": .string("physical"), "ports": .array([.int(3), .int(4)])])]
                : ["target_ref": .string(reference), "value": .double(command == "set_pan" ? 1 : AXValueExtractors.logicMixerFaderPositionToContract(110.0 / 233.0))]
            let result = await MixerDispatcher.handle(command: command, params: params,
                router: router, cache: cache, targetRegistry: registry, liveTrackName: { [0: "A", 1: "B"][$0] }, liveTrackNames: { [0: "A", 1: "B"] }, verifiedGate: VerifiedOpGate())
            let receipt = try #require(sharedJSONObject(sharedToolText(result)))
            #expect(receipt["state"] as? String == "A")
            #expect(receipt["track"] == nil)
            #expect(receipt["mixer_strip_index"] as? Int == 2)
            if command == "set_output_verified" {
                #expect(fixture.b.attributeValue(fixture.outputs[0], kAXDescriptionAttribute as String) as? String == "Output 3-4")
                #expect(fixture.b.attributeValue(fixture.outputs[1], kAXDescriptionAttribute as String) as? String == "Stereo Output")
            } else {
                let identity = try #require(receipt["target_identity"] as? [String: Any])
                #expect(identity["track_index"] == nil)
                #expect(identity["mixer_strip_index"] as? Int == 2)
                #expect(fixture.mutations.allSatisfy { CFEqual($0.0, command == "set_pan" ? fixture.pans[0] : fixture.volumes[0]) })
            }
        }
    }

    @Test(arguments: ["late_role_absent", "late_help_failed", "late_children_failed", "depth_omitted_slider"])
    func physicalVolumeRequiresEveryPotentialCandidateExamined(shape: String) async throws {
        try await FeatureFlags.withAdr002TargetRefForTests(true) {
            let fixture = try Fixture()
            let (cache, registry, router, rows) = try await publish(fixture)
            let reference = try #require(rows[0]["mixer_strip_ref"] as? String)
            let late = fixture.b.element(2_915_000)
            fixture.b.setRole(late, kAXSliderRole as String)
            fixture.b.setAttribute(late, kAXDescriptionAttribute as String, shape == "late_help_failed" ? "" : "Volume")
            fixture.b.setAttribute(late, kAXHelpAttribute as String, "Volume fader")
            fixture.b.setAttribute(late, kAXValueAttribute as String, 100.0)
            fixture.b.setAttribute(late, kAXMinValueAttribute as String, 0.0)
            fixture.b.setAttribute(late, kAXMaxValueAttribute as String, 233.0)
            fixture.b.setChildren(late, [])
            var tail = late
            let levels = shape == "depth_omitted_slider" ? 4 : (shape == "late_children_failed" ? 1 : 0)
            for offset in 0..<levels {
                let group = fixture.b.element(2_915_001 + offset)
                fixture.b.setRole(group, kAXGroupRole as String)
                fixture.b.setChildren(group, [tail])
                tail = group
            }
            fixture.b.setChildren(fixture.strips[0], fixture.b.makeAXRuntime().children(fixture.strips[0]) + [tail])
            if shape == "late_role_absent" || shape == "late_help_failed" {
                fixture.attributeReadResult = { element, attribute in
                    guard CFEqual(element, late) else { return nil }
                    if shape == "late_role_absent", attribute == kAXRoleAttribute as String {
                        return .failure(.init(raw: AXError.noValue.rawValue))
                    }
                    if shape == "late_help_failed", attribute == kAXHelpAttribute as String {
                        return .failure(.init(raw: AXError.cannotComplete.rawValue))
                    }
                    return nil
                }
            } else if shape == "late_children_failed" {
                let blocked = tail
                fixture.childrenReadResult = { CFEqual($0, blocked) ? .failure(.init(raw: AXError.cannotComplete.rawValue)) : nil }
            }
            let observed = try #require(AccessibilityChannel.defaultGetMixerStates(runtime: fixture.logic, stoppingWhen: { false }).states)
            #expect(observed[0].volume == 0, "a failed unique fader selection must not supply a typed value")
            let result = await MixerDispatcher.handle(command: "set_volume",
                params: ["target_ref": .string(reference), "value": .double(AXValueExtractors.logicMixerFaderPositionToContract(110.0 / 233.0))],
                router: router, cache: cache, targetRegistry: registry, liveTrackName: { [0: "A", 1: "B"][$0] }, liveTrackNames: { [0: "A", 1: "B"] }, verifiedGate: VerifiedOpGate())
            #expect(sharedJSONObject(sharedToolText(result))?["state"] as? String == "C")
            #expect(fixture.mutations.isEmpty)
            #expect(fixture.value(fixture.volumes[0]) == 100)
            #expect(fixture.value(late) == 100)
        }
    }

    @Test(arguments: ["send", "zoom"])
    func physicalPanEliminationCannotReacceptAnExplicitNonPan(identity: String) async throws {
        try await FeatureFlags.withAdr002TargetRefForTests(true) {
            let fixture = try Fixture()
            let (cache, registry, router, rows) = try await publish(fixture)
            let reference = try #require(rows[0]["mixer_strip_ref"] as? String)
            fixture.b.setChildren(fixture.pans[0], [])
            fixture.b.setAttribute(fixture.pans[0], kAXDescriptionAttribute as String, identity == "send" ? "send knob" : "Zoom")
            fixture.b.setAttribute(fixture.pans[0], kAXHelpAttribute as String, identity == "send"
                ? "Send Level knob. Set the level of the signal sent to the aux channel strip." : "Zoom slider")
            let result = await MixerDispatcher.handle(command: "set_pan", params: ["target_ref": .string(reference), "value": .double(1)],
                router: router, cache: cache, targetRegistry: registry, liveTrackName: { [0: "A", 1: "B"][$0] }, liveTrackNames: { [0: "A", 1: "B"] }, verifiedGate: VerifiedOpGate())
            #expect(sharedJSONObject(sharedToolText(result))?["state"] as? String == "C")
            #expect(fixture.mutations.isEmpty)
            #expect(fixture.value(fixture.pans[0]) == 0)
            #expect(fixture.value(fixture.volumes[0]) == 100)
        }
    }

    @Test func physicalOutputCannotVerifyAnotherStripAfterPreReadReorder() async throws {
        try await FeatureFlags.withAdr002TargetRefForTests(true) {
            let fixture = try Fixture()
            // Existing legacy Mixer shape makes the first children read the physical membership
            // census, and the next the output operation's own census. Neither shape is a native claim.
            fixture.b.setRole(fixture.mixer, kAXGroupRole as String)
            fixture.b.setAttribute(fixture.mixer, kAXIdentifierAttribute as String, "Mixer")
            fixture.b.setAttribute(fixture.outputs[1], kAXDescriptionAttribute as String, "Output 3-4")
            let (cache, registry, router, rows) = try await publish(fixture)
            let reference = try #require(rows[0]["mixer_strip_ref"] as? String)
            let first = Once(); let second = Once()
            fixture.onChildrenResultRead = { element in
                guard CFEqual(element, fixture.mixer) else { return }
                if first.take() { return }
                if second.take() { fixture.reorder([1, 0]) }
            }
            defer { fixture.onChildrenResultRead = nil }
            let result = await MixerDispatcher.handle(command: "set_output_verified",
                params: ["target_ref": .string(reference), "destination": .object(["kind": .string("physical"), "ports": .array([.int(3), .int(4)])])],
                router: router, cache: cache, targetRegistry: registry, liveTrackName: { [0: "A", 1: "B"][$0] }, liveTrackNames: { [0: "A", 1: "B"] }, verifiedGate: VerifiedOpGate())
            let receipt = try #require(sharedJSONObject(sharedToolText(result)))
            #expect(receipt["state"] as? String == "A")
            let changed: Bool = try #require(receipt["changed"] as? Bool)
            #expect(changed, "already-at-destination Arrange A cannot verify referenced physical B")
            #expect(receipt["mixer_strip_index"] as? Int == 1)
            #expect(fixture.b.attributeValue(fixture.outputs[0], kAXDescriptionAttribute as String) as? String == "Output 3-4")
            #expect(!fixture.mutations.isEmpty)
            #expect(fixture.mutations.contains { CFEqual($0.0, fixture.outputs[0]) && $0.1 == kAXPressAction as String })
            #expect(!fixture.mutations.contains { CFEqual($0.0, fixture.outputs[1]) })
        }
    }

    @Test(arguments: ["slot_help", "mixer_membership"])
    func physicalOutputRenewsProjectAfterLastPopupSourceRead(boundary: String) async throws {
        let fixture = try Fixture()
        let original = AXMixerStripBinding.Binding(window: fixture.window, mixer: fixture.mixer,
            strip: fixture.strips[0], document: fixture.bundle.absoluteString)
        let firstCensus = Once(), drift = Once()
        @Sendable func popupOpenedWithoutDestination() -> Bool {
            fixture.mutations.contains { CFEqual($0.0, fixture.outputs[0]) && $0.1 == kAXPressAction as String }
                && !fixture.mutations.contains { CFEqual($0.0, fixture.pair) }
        }
        let changedDocument = fixture.bundle.appendingPathComponent("different-project.logicx").absoluteString
        if boundary == "slot_help" {
            fixture.onAttributeRead = { element, attribute in
                if CFEqual(element, fixture.outputs[0]), attribute == kAXHelpAttribute as String,
                   popupOpenedWithoutDestination(), drift.take() {
                    fixture.b.setAttribute(fixture.window, kAXDocumentAttribute as String, changedDocument)
                }
            }
        } else {
            fixture.onChildrenResultRead = { element in
                guard CFEqual(element, fixture.mixer), popupOpenedWithoutDestination() else { return }
                if firstCensus.take() { return }
                if drift.take() {
                    fixture.b.setAttribute(fixture.window, kAXDocumentAttribute as String, changedDocument)
                }
            }
        }
        defer { fixture.onAttributeRead = nil; fixture.onChildrenResultRead = nil }
        let result = await AXMixerStripBinding.$current.withValue(original) {
            await AccessibilityChannel.setOutputVerified(params: ["index": "0", "destination": "physical:3-4"],
                runtime: fixture.logic, timing: .immediate)
        }
        let receipt = try #require(sharedJSONObject(result.message))
        #expect(!drift.take(), "the deciding read must actually change the held document before the leaf press")
        #expect(receipt["state"] as? String == "C")
        let attempted: Bool = try #require(receipt["write_attempted"] as? Bool)
        #expect(!attempted)
        #expect(!fixture.mutations.contains { CFEqual($0.0, fixture.pair) })
        #expect(fixture.b.attributeValue(fixture.outputs[0], kAXDescriptionAttribute as String) as? String == "Stereo Output")
        #expect(!fixture.mutations.contains { $0.1 == kAXCancelAction as String },
            "lost project custody must not authorize cancelling a popup in the new scope")
    }

    @Test(arguments: ["source", "slot"])
    func physicalOutputRenewsControlsAfterFinalHelpRead(replacement: String) async throws {
        let fixture = try Fixture()
        let original = AXMixerStripBinding.Binding(window: fixture.window, mixer: fixture.mixer,
            strip: fixture.strips[0], document: fixture.bundle.absoluteString)
        let successor = fixture.b.element(2_916_000)
        if replacement == "source" {
            fixture.b.setRole(successor, kAXLayoutItemRole as String)
            fixture.b.setChildren(successor, fixture.b.makeAXRuntime().children(fixture.strips[0]))
        } else {
            fixture.b.setButton(successor, description: "Stereo Output", help: "Output slot. Choose the channel strip output.",
                x: 0, y: 150, width: 60, height: 20)
            fixture.b.setChildren(successor, [])
        }
        let drift = Once()
        fixture.onAttributeRead = { element, attribute in
            guard CFEqual(element, fixture.outputs[0]), attribute == kAXHelpAttribute as String,
                  fixture.mutations.contains(where: { CFEqual($0.0, fixture.outputs[0]) && $0.1 == kAXPressAction as String }),
                  !fixture.mutations.contains(where: { CFEqual($0.0, fixture.pair) }), drift.take() else { return }
            if replacement == "source" {
                fixture.b.setChildren(fixture.mixer, [successor, fixture.strips[1], fixture.root])
            } else {
                let children = fixture.b.makeAXRuntime().children(fixture.strips[0])
                fixture.b.setChildren(fixture.strips[0], children.map { CFEqual($0, fixture.outputs[0]) ? successor : $0 })
            }
        }
        defer { fixture.onAttributeRead = nil }
        let result = await AXMixerStripBinding.$current.withValue(original) {
            await AccessibilityChannel.setOutputVerified(params: ["index": "0", "destination": "physical:3-4"],
                runtime: fixture.logic, timing: .immediate)
        }
        let receipt = try #require(sharedJSONObject(result.message))
        #expect(!drift.take())
        #expect(receipt["state"] as? String == "C")
        let attempted: Bool = try #require(receipt["write_attempted"] as? Bool)
        #expect(!attempted)
        #expect(!fixture.mutations.contains { CFEqual($0.0, fixture.pair) })
        #expect(fixture.b.attributeValue(fixture.outputs[0], kAXDescriptionAttribute as String) as? String == "Stereo Output")
        #expect(!fixture.mutations.contains { $0.1 == kAXCancelAction as String })
    }
}
