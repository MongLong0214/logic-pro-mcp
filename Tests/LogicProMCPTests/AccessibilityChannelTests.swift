@preconcurrency import ApplicationServices
import Dispatch
import Foundation
import Testing
@testable import LogicProMCP

@Test("Creator Studio chooser requires one exact Empty Project and one enabled Choose button")
func creatorStudioChooserSelectionGate() {
    #expect(AccessibilityChannel.chooserSelectionIsUnambiguous(
        windowTitle: "Choose a Project",
        emptyProjectLabelCount: 1,
        chooseButtonCount: 1,
        chooseEnabled: true
    ))
    #expect(!AccessibilityChannel.chooserSelectionIsUnambiguous(
        windowTitle: "Choose a Project",
        emptyProjectLabelCount: 2,
        chooseButtonCount: 1,
        chooseEnabled: true
    ))
    #expect(!AccessibilityChannel.chooserSelectionIsUnambiguous(
        windowTitle: "Choose a Project",
        emptyProjectLabelCount: 1,
        chooseButtonCount: 1,
        chooseEnabled: false
    ))
    #expect(!AccessibilityChannel.chooserSelectionIsUnambiguous(
        windowTitle: "Tracks",
        emptyProjectLabelCount: 1,
        chooseButtonCount: 1,
        chooseEnabled: true
    ))
}

@Test("Project chooser probe rejects a normal project window before walking descendants")
func projectChooserProbeRejectsNonChooserTitleBeforeDescendantTraversal() {
    final class DescendantReads: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0

        func record() { lock.withLock { value += 1 } }
        var count: Int { lock.withLock { value } }
    }

    let builder = FakeAXRuntimeBuilder()
    let app = builder.element(9_100)
    let projectWindow = builder.element(9_101)
    let reads = DescendantReads()
    builder.setAttribute(app, kAXWindowsAttribute as String, [projectWindow])
    builder.setAttribute(projectWindow, kAXTitleAttribute as String, "ko-rerun2-logic13 - 트랙")

    let runtime = builder.makeLogicRuntime(
        appElement: app,
        childrenHandler: { element in
            if CFEqual(element, projectWindow) { reads.record() }
            return nil
        },
        childrenResultHandler: { element in
            if CFEqual(element, projectWindow) { reads.record() }
            return nil
        },
        setAttributeHandler: nil,
        performActionHandler: nil
    )

    #expect(!AccessibilityChannel.exactEmptyProjectChooserIsVisible(runtime: runtime))
    #expect(reads.count == 0)
}

@Test("Creator Studio Empty Project label accepts exact AXTitle or AXValue only")
func creatorStudioEmptyProjectLabelGate() {
    #expect(AccessibilityChannel.isExactEmptyProjectLabel(title: "Empty Project", value: nil))
    #expect(AccessibilityChannel.isExactEmptyProjectLabel(title: nil, value: "Empty Project"))
    #expect(!AccessibilityChannel.isExactEmptyProjectLabel(title: nil, value: "Live Loops"))
    #expect(!AccessibilityChannel.isExactEmptyProjectLabel(title: "Empty Project Copy", value: nil))
}

/// #885 -- the chooser branch matched three bare English literals, so it could never match on a
/// non-English Logic. Korean read live 2026-09-15 (record
/// `2026-09-15-the-korean-project-chooser-names-itself`); ja-JP and de-DE are deliberately NOT
/// asserted here, because they have not been measured and a translated guess is what #883 showed
/// looks right and matches nothing.
@Test("the Korean chooser is recognised by its measured strings, and near-misses still are not")
func koreanProjectChooserIsRecognised() {
    #expect(AccessibilityChannel.chooserSelectionIsUnambiguous(
        windowTitle: "프로젝트 선택",
        emptyProjectLabelCount: 1,
        chooseButtonCount: 1,
        chooseEnabled: true))
    #expect(AccessibilityChannel.isExactEmptyProjectLabel(title: "비어 있는 프로젝트", value: nil))
    #expect(AccessibilityChannel.isExactEmptyProjectLabel(title: nil, value: "비어 있는 프로젝트"))

    // The details panel reads `비어 있는 프로젝트 생성` when that tile is selected. It is a DIFFERENT
    // string and the tile matcher must not accept it, or the check that confirms WHICH tile is
    // selected would also satisfy the check for the tile itself.
    #expect(!AccessibilityChannel.isExactEmptyProjectLabel(title: "비어 있는 프로젝트 생성", value: nil))
    // A project a user named after the chooser must not be taken for the chooser.
    #expect(!AccessibilityChannel.chooserSelectionIsUnambiguous(
        windowTitle: "프로젝트 선택 - 트랙",
        emptyProjectLabelCount: 1,
        chooseButtonCount: 1,
        chooseEnabled: true))
    // This used to assert the opposite, under the comment "unmeasured locales gain nothing, and
    // saying so is the point". That was true while a LabelSet held only the languages somebody had
    // read off a running Logic. `projectChooserEmptyProjectLabel` now names the row Apple keys
    // this tile under (#892), so the Japanese is one of its ten values and the tile IS recognised
    // on a Japanese Logic. Nobody measured it; Apple supplied it.
    #expect(AccessibilityChannel.isExactEmptyProjectLabel(title: "空のプロジェクト", value: nil))
    // And this one still does not, which is the better half of the case: `Projekt auswählen` is a
    // plausible German rendering that Apple does NOT use -- the row says `Wähle ein Projekt aus`.
    // Derivation widens the set to what Apple ships and to nothing else, so a near miss stays a
    // near miss no matter how reasonable it looks.
    #expect(!AccessibilityChannel.chooserSelectionIsUnambiguous(
        windowTitle: "Projekt auswählen",
        emptyProjectLabelCount: 1,
        chooseButtonCount: 1,
        chooseEnabled: true))
    #expect(AccessibilityChannel.chooserSelectionIsUnambiguous(
        windowTitle: "Wähle ein Projekt aus",
        emptyProjectLabelCount: 1,
        chooseButtonCount: 1,
        chooseEnabled: true))
}

@Test("Creator Studio accepts a direct zero-track Project window after exact chooser selection")
func creatorStudioDirectEmptyProjectWindowGate() {
    #expect(AccessibilityChannel.isCreatedProjectWindowTitle("Untitled - Tracks"))
    #expect(AccessibilityChannel.isCreatedProjectWindowTitle("Qualification - Tracks"))
    #expect(!AccessibilityChannel.isCreatedProjectWindowTitle("Choose a Project"))
    #expect(!AccessibilityChannel.isCreatedProjectWindowTitle("Tracks"))
    #expect(!AccessibilityChannel.isCreatedProjectWindowTitle("Unexpected Window"))
    #expect(!AccessibilityChannel.isCreatedProjectWindowTitle("  "))
    #expect(!AccessibilityChannel.isCreatedProjectWindowTitle(nil))
}

@Test("Creator Studio created Project witness requires one exact standard window")
func creatorStudioCreatedProjectWindowStructureGate() {
    #expect(AccessibilityChannel.createdProjectWindowSelectionIsUnambiguous(
        windowTitle: "Untitled - Tracks",
        windowRole: kAXWindowRole as String,
        windowSubrole: kAXStandardWindowSubrole as String
    ))
    #expect(!AccessibilityChannel.createdProjectWindowSelectionIsUnambiguous(
        windowTitle: "Untitled - Tracks",
        windowRole: kAXWindowRole as String,
        windowSubrole: kAXDialogSubrole as String
    ))
    #expect(!AccessibilityChannel.createdProjectWindowSelectionIsUnambiguous(
        windowTitle: "Choose a Project",
        windowRole: kAXWindowRole as String,
        windowSubrole: kAXStandardWindowSubrole as String
    ))
}

@Test("Creator Studio delayed Project witness stays State B and never authorizes retry")
func creatorStudioDelayedProjectWindowIsHonestStateB() throws {
    let body = decodeAccessibilityJSON(
        AccessibilityChannel.projectNewPendingReadbackEnvelope(
            mandatoryTrackCreated: false,
            observedWindowTitles: ["Untitled"],
            observationBudgetMs: 20_000
        )
    )
    #expect(body["state"] as? String == "B")
    let verified = try #require(body["verified"] as? Bool)
    let writeAttempted = try #require(body["write_attempted"] as? Bool)
    let safeToRetry = try #require(body["safe_to_retry"] as? Bool)
    #expect(!verified)
    #expect(writeAttempted)
    #expect(!safeToRetry)
    #expect(body["phase"] as? String == "created_project_window_pending")
    #expect(body["observation_budget_ms"] as? Int == 20_000)
    #expect(body["observed_window_titles"] as? [String] == ["Untitled"])
    #expect(body["observed_window_titles_unread"] == nil)
}

@Test("Creator Studio delayed Project witness says the window list was unread instead of claiming it empty")
func creatorStudioDelayedProjectWindowNamesAnUnreadWindowList() throws {
    // `AXWindows` failing to read is not the same fact as the app vending zero windows. Collapsing
    // both into an empty array made this pending receipt claim it had seen a clean window list when
    // the read never happened at all.
    let body = decodeAccessibilityJSON(
        AccessibilityChannel.projectNewPendingReadbackEnvelope(
            mandatoryTrackCreated: false,
            observedWindowTitles: nil,
            observationBudgetMs: 20_000
        )
    )
    #expect(body["state"] as? String == "B")
    #expect(body["observed_window_titles"] == nil)
    // Mutation `unread-window-titles-as-empty-array`: pass `observedWindowTitles ?? []` through
    // instead of omitting the key. `observed_window_titles` would then be `[]`, which is
    // indistinguishable from a caller that saw zero windows on a successful read.
    let unread = try #require(body["observed_window_titles_unread"] as? Bool)
    #expect(unread)
}

@Test("Creator Studio chooser transition observes one exact created Project window")
func creatorStudioChooserToCreatedProjectTransition() async throws {
    let builder = FakeAXRuntimeBuilder()
    let app = builder.element(40)
    let chooser = builder.element(41)
    let emptyProject = builder.element(42)
    let choose = builder.element(43)
    let arrange = builder.element(44)

    builder.setAttribute(app, kAXWindowsAttribute as String, [chooser])
    builder.setAttribute(chooser, kAXTitleAttribute as String, "Choose a Project")
    builder.setChildren(chooser, [emptyProject, choose])
    builder.setAttribute(emptyProject, kAXRoleAttribute as String, kAXStaticTextRole as String)
    builder.setAttribute(emptyProject, kAXValueAttribute as String, "Empty Project")
    builder.setAttribute(choose, kAXRoleAttribute as String, kAXButtonRole as String)
    builder.setAttribute(choose, kAXTitleAttribute as String, "Choose")
    builder.setAttribute(choose, kAXEnabledAttribute as String, true)
    builder.setAttribute(arrange, kAXRoleAttribute as String, kAXWindowRole as String)
    builder.setAttribute(arrange, kAXSubroleAttribute as String, kAXStandardWindowSubrole as String)
    // This post-chooser top-level window has explicitly answered the AXModal
    // question. Missing AXModal is intentionally no longer treated as false.
    builder.setAttribute(arrange, kAXModalAttribute as String, false)
    builder.setAttribute(arrange, kAXTitleAttribute as String, "Untitled - Tracks")

    let runtime = builder.makeLogicRuntime(
        appElement: app,
        setAttributeHandler: nil,
        performActionHandler: { element, action in
            if builder.elementID(element) == builder.elementID(choose),
               action == (kAXPressAction as String) {
                builder.setAttribute(app, kAXWindowsAttribute as String, [arrange])
            }
            return true
        }
    )
    let result = await AccessibilityChannel.createEmptyProjectFromChooser(
        runtime: runtime,
        observationAttempts: 1,
        observationDelayNanoseconds: 0
    )
    let body = decodeAccessibilityJSON(result.message)

    // Mutation `creator-project-window-explicit-axmodal`: remove the explicit
    // false above. The successor window must then be unreadable rather than
    // silently certified as non-modal.
    #expect(result.isSuccess)
    #expect(body["state"] as? String == "B")
    #expect(body["phase"] as? String == "created_project_window_observed")
    #expect(body["window_title"] as? String == "Untitled - Tracks")
    let safeToRetry = try #require(body["safe_to_retry"] as? Bool)
    #expect(!safeToRetry)
}

@Test("Creator Studio chooser transition with delayed AX publication stays pending State B")
func creatorStudioChooserToDelayedProjectTransition() async throws {
    let builder = FakeAXRuntimeBuilder()
    let app = builder.element(50)
    let chooser = builder.element(51)
    let emptyProject = builder.element(52)
    let choose = builder.element(53)

    builder.setAttribute(app, kAXWindowsAttribute as String, [chooser])
    builder.setAttribute(chooser, kAXTitleAttribute as String, "Choose a Project")
    builder.setChildren(chooser, [emptyProject, choose])
    builder.setAttribute(emptyProject, kAXRoleAttribute as String, kAXStaticTextRole as String)
    builder.setAttribute(emptyProject, kAXValueAttribute as String, "Empty Project")
    builder.setAttribute(choose, kAXRoleAttribute as String, kAXButtonRole as String)
    builder.setAttribute(choose, kAXTitleAttribute as String, "Choose")
    builder.setAttribute(choose, kAXEnabledAttribute as String, true)

    let runtime = builder.makeLogicRuntime(
        appElement: app,
        setAttributeHandler: nil,
        performActionHandler: { element, action in
            if builder.elementID(element) == builder.elementID(choose),
               action == (kAXPressAction as String) {
                builder.setAttribute(app, kAXWindowsAttribute as String, [AXUIElement]())
            }
            return true
        }
    )
    let result = await AccessibilityChannel.createEmptyProjectFromChooser(
        runtime: runtime,
        observationAttempts: 1,
        observationDelayNanoseconds: 0
    )
    let body = decodeAccessibilityJSON(result.message)

    #expect(result.isSuccess)
    #expect(body["state"] as? String == "B")
    #expect(body["phase"] as? String == "created_project_window_pending")
    let safeToRetry = try #require(body["safe_to_retry"] as? Bool)
    #expect(!safeToRetry)
}

@Test("Creator Studio Save As requires the exact top-level dialog structure")
func creatorStudioSaveAsDialogGate() {
    #expect(AccessibilityChannel.saveAsDialogSelectionIsUnambiguous(
        containerRole: kAXWindowRole as String,
        containerSubrole: kAXDialogSubrole as String,
        windowTitle: "Save",
        filenameFieldCount: 1,
        saveButtonCount: 1,
        saveEnabled: true,
        cancelButtonCount: 1,
        packageRadioCount: 1,
        folderRadioCount: 1
    ))
    #expect(!AccessibilityChannel.saveAsDialogSelectionIsUnambiguous(
        containerRole: kAXWindowRole as String,
        containerSubrole: kAXStandardWindowSubrole as String,
        windowTitle: "Save",
        filenameFieldCount: 1,
        saveButtonCount: 1,
        saveEnabled: true,
        cancelButtonCount: 1,
        packageRadioCount: 1,
        folderRadioCount: 1
    ))
    #expect(!AccessibilityChannel.saveAsDialogSelectionIsUnambiguous(
        containerRole: kAXWindowRole as String,
        containerSubrole: kAXDialogSubrole as String,
        windowTitle: "Save",
        filenameFieldCount: 2,
        saveButtonCount: 1,
        saveEnabled: true,
        cancelButtonCount: 1,
        packageRadioCount: 1,
        folderRadioCount: 1
    ))
}

@Test("project.save_as has no partial-write AppleScript fallback")
func projectSaveAsUsesOnlyExactAccessibilityRoute() {
    #expect(ChannelRouter.v2RoutingTable["project.save_as"] == [.accessibility])
}

@Test("Creator Studio blank-app reveal requires an exact zero AX-window count")
func creatorStudioBlankApplicationGate() {
    #expect(AccessibilityChannel.blankApplicationCanRevealChooser(windowCount: 0))
    #expect(!AccessibilityChannel.blankApplicationCanRevealChooser(windowCount: nil))
    #expect(!AccessibilityChannel.blankApplicationCanRevealChooser(windowCount: 1))
}

private func decodeAccessibilityJSON(_ s: String) -> [String: Any] {
    (try? JSONSerialization.jsonObject(with: Data(s.utf8))) as? [String: Any] ?? [:]
}

private final class MIDIRegionReadbackSequence: @unchecked Sendable {
    private var values: [AccessibilityChannel.MIDIImportRegionReadback]
    private let lock = NSLock()

    init(_ values: [AccessibilityChannel.MIDIImportRegionReadback]) {
        self.values = values
    }

    func next() -> AccessibilityChannel.MIDIImportRegionReadback {
        lock.lock()
        defer { lock.unlock() }
        guard !values.isEmpty else { return .success([], complete: false) }
        if values.count == 1 { return values[0] }
        return values.removeFirst()
    }
}

private func midiRegionForImport(trackIndex: Int) -> RegionInfo {
    RegionInfo(
        name: "Imported MIDI",
        trackIndex: trackIndex,
        startBar: 1,
        endBar: 2,
        kind: "midi",
        rawHelp: nil
    )
}

private final class AccessibilityRuntimeRecorder: @unchecked Sendable {
    var transportButtons: [String] = []
    var tempoParams: [[String: String]] = []
    var cycleRangeParams: [[String: String]] = []
    var selectParams: [[String: String]] = []
    var trackToggleCalls: [([String: String], String)] = []
    var renameParams: [[String: String]] = []
    var channelStripParams: [[String: String]] = []
    var mixerValueCalls: [([String: String], AccessibilityChannel.MixerTarget)] = []
    var importedMIDIPaths: [String] = []
    var markerListOpenCount = 0
    var createMarkerParams: [[String: String]] = []
}

private final class ControlBarMouseRecorder: @unchecked Sendable {
    var mouseEvents: [(type: CGEventType, point: CGPoint, clickCount: Int64)] = []
    var keyEvents: [CGKeyCode] = []
    var unicodeEvents: [UniChar] = []
    var sleeps: [useconds_t] = []
    var onMouseEvent: ((CGEventType, CGPoint, Int64) -> Void)?
    var onKeyEvent: ((CGKeyCode) -> Void)?
    var onUnicodeScalar: ((UniChar) -> Void)?

    func runtime(canPost: Bool = true) -> AXMouseHelper.Runtime {
        AXMouseHelper.Runtime(
            postMouseEvent: { type, point, clickCount in
                self.mouseEvents.append((type, point, clickCount))
                self.onMouseEvent?(type, point, clickCount)
                return true
            },
            postKeyEvent: { keyCode in
                self.keyEvents.append(keyCode)
                self.onKeyEvent?(keyCode)
                return true
            },
            postUnicodeScalar: { scalar in
                self.unicodeEvents.append(scalar)
                self.onUnicodeScalar?(scalar)
                return true
            },
            sleepMicros: { micros in
                self.sleeps.append(micros)
            },
            canPost: { canPost }
        )
    }
}

private final class TrackRenameSession: @unchecked Sendable {
    var editing = false
    var typed = ""
    var renamePressed = false
    var selectionCommitted = false
}

private final class DeleteTrackSession: @unchecked Sendable {
    var pressedTitles: [String] = []
}

private func makeDeleteTrackFixture(
    menuTitle: String,
    itemTitles: [String]
) -> (runtime: AXLogicProElements.Runtime, session: DeleteTrackSession) {
    let builder = FakeAXRuntimeBuilder()
    let app = builder.element(380)
    let window = builder.element(381)
    let menuBar = builder.element(382)
    let trackMenu = builder.element(383)
    let trackList = builder.element(384)
    let trackHeader = builder.element(385)
    let itemElements = itemTitles.indices.map { builder.element(390 + $0) }
    let session = DeleteTrackSession()

    // Mutation `delete-track-clean-modal-fixture`: remove the complete clean
    // top-level state below. The verified delete cases must then stay State B,
    // because an omitted AXModal/selected/menu-window observation is not clean.
    builder.setAttribute(app, kAXMainWindowAttribute as String, window)
    builder.setAttribute(app, kAXWindowsAttribute as String, [window])
    // A clean top-level window must say it is non-modal; AXModal is recommended
    // rather than required, so absent is deliberately not equivalent to false.
    builder.setAttribute(window, kAXModalAttribute as String, false)
    builder.setAttribute(app, kAXMenuBarAttribute as String, menuBar)
    builder.setChildren(window, [trackList])
    builder.setAttribute(trackList, kAXRoleAttribute as String, kAXListRole as String)
    builder.setAttribute(trackList, kAXIdentifierAttribute as String, "Track Headers")
    builder.setChildren(trackList, [trackHeader])
    builder.setAttribute(trackHeader, kAXRoleAttribute as String, kAXLayoutItemRole as String)
    builder.setAttribute(trackHeader, kAXTitleAttribute as String, "Audio 1")
    builder.setAttribute(trackHeader, kAXSelectedAttribute as String, true)
    builder.setChildren(menuBar, [trackMenu])
    builder.setAttribute(trackMenu, kAXTitleAttribute as String, menuTitle)
    builder.setAttribute(trackMenu, kAXSelectedAttribute as String, false)
    builder.setChildren(trackMenu, itemElements)
    builder.setMenuRoles(bar: menuBar, menu: trackMenu, items: itemElements)
    for (element, title) in zip(itemElements, itemTitles) {
        builder.setAttribute(element, kAXTitleAttribute as String, title)
        builder.setAttribute(element, kAXEnabledAttribute as String, true)
    }

    let titlesByID = Dictionary(uniqueKeysWithValues: zip(itemElements, itemTitles).map {
        (builder.elementID($0.0), $0.1)
    })
    let runtime = builder.makeLogicRuntime(
        appElement: app,
        setAttributeHandler: nil,
        performActionHandler: { element, action in
            guard action == kAXPressAction as String,
                  let title = titlesByID[builder.elementID(element)] else { return true }
            session.pressedTitles.append(title)
            if title == "Delete Track" || title == "트랙 삭제" {
                builder.setChildren(trackList, [])
            }
            return true
        }
    )
    return (runtime, session)
}

private final class BlockingExecuteProbe: @unchecked Sendable {
    private let entered = DispatchSemaphore(value: 0)
    private let release = DispatchSemaphore(value: 0)

    func waitUntilEntered(timeout: DispatchTimeInterval = .seconds(5)) -> Bool {
        entered.wait(timeout: .now() + timeout) == .success
    }

    func unblock() {
        release.signal()
    }

    func block() {
        entered.signal()
        release.wait()
    }
}

private final class HealthCheckCompletion: @unchecked Sendable {
    private let lock = NSLock()
    private var value: ChannelHealth?

    func set(_ value: ChannelHealth) {
        lock.lock()
        defer { lock.unlock() }
        self.value = value
    }

    func isReady() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return value != nil
    }

    func get() -> ChannelHealth? {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
}

private func waitUntilHealthCheckReady(
    _ completion: HealthCheckCompletion,
    timeoutNanoseconds: UInt64 = 500_000_000,
    pollIntervalNanoseconds: UInt64 = 10_000_000
) async -> Bool {
    let deadline = ContinuousClock.now + .nanoseconds(Int64(timeoutNanoseconds))
    while ContinuousClock.now < deadline {
        if completion.isReady() {
            return true
        }
        try? await Task.sleep(nanoseconds: pollIntervalNanoseconds)
    }
    return completion.isReady()
}

private func makeProcessRuntime(isRunning: Bool = true) -> ProcessUtils.Runtime {
    ProcessUtils.Runtime(
        logicProPID: { 4242 },
        fallbackLogicProPID: { 4242 },
        logicProRunning: { isRunning },
        activateLogicPro: { true },
        logicIsFrontmost: { true },
        logicProBundleURL: { nil }
    )
}

private func makeAccessibilityRuntime(
    recorder: AccessibilityRuntimeRecorder = AccessibilityRuntimeRecorder(),
    isTrusted: Bool = true,
    isRunning: Bool = true,
    appRoot: AXUIElement? = AXUIElementCreateApplication(42)
) -> AccessibilityChannel.Runtime {
    .init(
        isTrusted: { isTrusted },
        isLogicProRunning: { isRunning },
        appRoot: { appRoot },
        transportState: { .success("{\"transport\":true}") },
        toggleTransportButton: { name in
            recorder.transportButtons.append(name)
            return .success("{\"toggled\":\"\(name)\"}")
        },
        setTempo: { params in
            recorder.tempoParams.append(params)
            return .success("{\"tempo\":true}")
        },
        setCycleRange: { params in
            recorder.cycleRangeParams.append(params)
            return .success("{\"cycle\":true}")
        },
        tracks: { .success("{\"tracks\":true}") },
        selectedTrack: { .success("{\"selected\":true}") },
        selectTrack: { params in
            recorder.selectParams.append(params)
            return .success("{\"select\":true}")
        },
        setTrackToggle: { params, button in
            recorder.trackToggleCalls.append((params, button))
            return .success("{\"toggle\":\"\(button)\"}")
        },
        renameTrack: { params in
            recorder.renameParams.append(params)
            return .success("{\"rename\":true}")
        },
        mixerState: { .success("{\"mixer\":true}") },
        channelStrip: { params in
            recorder.channelStripParams.append(params)
            return .success("{\"strip\":true}")
        },
        setMixerValue: { params, target in
            recorder.mixerValueCalls.append((params, target))
            return .success("{\"mixerValue\":true}")
        },
        projectInfo: { .success("{\"project\":true}") },
        markers: { .success("[{\"name\":\"Intro\"}]") },
        openMarkerList: {
            recorder.markerListOpenCount += 1
            return .success("{\"opened\":true}")
        },
        createMarker: { params in
            recorder.createMarkerParams.append(params)
            return .success("{\"created\":true}")
        },
        importMIDIFile: { path in
            recorder.importedMIDIPaths.append(path)
            return .success("{\"imported\":\"\(path)\"}")
        }
    )
}

private func makeAXBackedAccessibilityChannel(
    builder: FakeAXRuntimeBuilder,
    app: AXUIElement,
    logicRuntime: AXLogicProElements.Runtime? = nil,
    isTrusted: Bool = true,
    isRunning: Bool = true,
    controlBarMouseRuntime: AXMouseHelper.Runtime = AXMouseHelper.Runtime(
        postMouseEvent: { _, _, _ in false },
        postKeyEvent: { _ in false },
        postUnicodeScalar: { _ in false },
        sleepMicros: { _ in }
    ),
    trackRenameMouseRuntime: AXMouseHelper.Runtime = AXMouseHelper.Runtime(
        postMouseEvent: { _, _, _ in false },
        postKeyEvent: { _ in false },
        postUnicodeScalar: { _ in false },
        sleepMicros: { _ in }
    ),
    trackToggleKeyRuntime: AXMouseHelper.Runtime = AXMouseHelper.Runtime(
        postMouseEvent: { _, _, _ in false },
        postKeyEvent: { _ in false },
        postUnicodeScalar: { _ in false },
        sleepMicros: { _ in }
    ),
    processRuntime: ProcessUtils.Runtime = makeProcessRuntime(),
    confirmNewTrackDialog: @escaping @Sendable () -> Void = {},
    canPostEvents: @escaping @Sendable () -> Bool = { true }
) -> AccessibilityChannel {
    let runtime = AccessibilityChannel.Runtime.axBacked(
        isTrusted: { isTrusted },
        isLogicProRunning: { isRunning },
        logicRuntime: logicRuntime ?? builder.makeLogicRuntime(appElement: app),
        controlBarMouseRuntime: controlBarMouseRuntime,
        trackRenameMouseRuntime: trackRenameMouseRuntime,
        trackToggleKeyRuntime: trackToggleKeyRuntime,
        processRuntime: processRuntime,
        confirmNewTrackDialog: confirmNewTrackDialog,
        canPostEvents: canPostEvents
    )
    return AccessibilityChannel(runtime: runtime)
}

/// #107: a logic runtime whose AXIncrement/AXDecrement move a slider by one
/// ~10-raw-unit detent (clamped to AXMin/AXMax), so the closed-loop nudge
/// writer (`mixer.set_volume`/`set_pan`) converges against a fake AX tree.
/// #685: counts reads so a fixture can drop every Nth one, which is what the AX layer was measured
/// doing on the first call of a fresh process.
private final class ReadDropper: @unchecked Sendable {
    private let lock = NSLock()
    private var seen = 0
    private let every: Int
    init(every: Int) { self.every = every }
    func shouldDrop() -> Bool {
        lock.lock(); defer { lock.unlock() }
        seen += 1
        return every > 0 && seen % every == 0
    }
}

/// #973: what an `AXValue` write on a header slider does. Measured on Logic 12.3.1 through the
/// direct AX API, it moves the control exactly one raw unit toward the written value, whatever
/// the distance; `.ignored` is the older observation that it does nothing, kept so the fine phase
/// is shown to leave the detent result alone where writes do not move.
private enum FakeSliderValueWrite: Sendable {
    case oneRawTowardWritten
    case ignored
    case tenRawTowardWritten
}

/// #973 review: lets through the one slider read that follows the first value write, which is the
/// fine phase reading its own write, and fails every read after it, so the verdict read is lost.
private final class ReadsAfterValueWrite: @unchecked Sendable {
    private let lock = NSLock()
    private var readsSinceWrite: Int?
    func noteWrite() {
        lock.lock(); defer { lock.unlock() }
        if readsSinceWrite == nil { readsSinceWrite = 0 }
    }
    func shouldFail() -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard let seen = readsSinceWrite else { return false }
        readsSinceWrite = seen + 1
        return seen >= 1
    }
}

/// Script the first readbacks. The first nudge can either move the actual
/// slider or have no effect. Subsequent nudges always move it normally.
private final class FirstNudgeReadback: @unchecked Sendable {
    private let lock = NSLock()
    private var armed = false
    private var values: [Double?]

    private let firstNudgeMoves: Bool
    let fineWrites = CallCounter()

    init(_ values: [Double?], firstNudgeMoves: Bool = false) {
        self.values = values
        self.firstNudgeMoves = firstNudgeMoves
    }

    func interceptNudge() -> Bool {
        lock.withLock {
            guard !armed else { return false }
            armed = true
            return !firstNudgeMoves
        }
    }

    func read() -> AnyObject?? {
        lock.withLock {
            guard armed, !values.isEmpty else { return nil }
            return .some(values.removeFirst().map { NSNumber(value: $0) })
        }
    }
}

private func nudgeResponsiveLogicRuntime(
    _ builder: FakeAXRuntimeBuilder,
    app: AXUIElement,
    dropEveryNthSliderRead: Int = 0,
    valueWrites: FakeSliderValueWrite = .oneRawTowardWritten,
    sliderReadsFailAfterValueWrite: Bool = false,
    transient: FirstNudgeReadback? = nil
) -> AXLogicProElements.Runtime {
    let dropper = ReadDropper(every: dropEveryNthSliderRead)
    let afterWrite = ReadsAfterValueWrite()
    let recordAction = builder.makeAXRuntime().performAction
    let handler: @Sendable (AXUIElement, String) -> AnyObject?? = { element, attribute in
            guard attribute == (kAXValueAttribute as String),
                  (builder.attributeValue(element, kAXRoleAttribute as String) as? String)
                      == (kAXSliderRole as String) else { return AnyObject??.none }
            // `.some(nil)` is "handled, and the answer is nil" — an AX read that failed, not an
            // element without a value.
            if let scripted = transient?.read() { return .some(scripted) }
            if sliderReadsFailAfterValueWrite, afterWrite.shouldFail() { return .some(nil) }
            return dropper.shouldDrop() ? .some(nil) : AnyObject??.none
    }
    let dropReads: (@Sendable (AXUIElement, String) -> AnyObject??)? =
        dropEveryNthSliderRead == 0 && !sliderReadsFailAfterValueWrite && transient == nil ? nil : handler
    return builder.makeLogicRuntime(
        appElement: app,
        attributeValueHandler: dropReads,
        setAttributeHandler: { element, attribute, value in
            let isSlider = (builder.attributeValue(element, kAXRoleAttribute as String) as? String)
                == (kAXSliderRole as String)
            guard isSlider, attribute == (kAXValueAttribute as String) else {
                builder.setAttribute(element, attribute, value)
                return true
            }
            afterWrite.noteWrite()
            transient?.fineWrites.inc()
            guard valueWrites != .ignored,
                  let written = (value as? NSNumber)?.doubleValue,
                  let cur = (builder.attributeValue(element, attribute) as? NSNumber)?.doubleValue
                      ?? (builder.attributeValue(element, attribute) as? Double) else { return true }
            let size: Double = valueWrites == .tenRawTowardWritten ? 10 : 1
            let step: Double = written > cur ? size : (written < cur ? -size : 0)
            builder.setAttribute(element, attribute, cur + step)
            return true
        },
        performActionHandler: { element, action in
            _ = recordAction(element, action)
            let number: @Sendable (String) -> Double? = { attr in
                if let n = builder.attributeValue(element, attr) as? NSNumber { return n.doubleValue }
                return builder.attributeValue(element, attr) as? Double
            }
            let delta: Double = (action == (kAXIncrementAction as String)) ? 10
                : ((action == (kAXDecrementAction as String)) ? -10 : 0)
            guard delta != 0, let cur = number(kAXValueAttribute as String) else { return true }
            if transient?.interceptNudge() == true { return true }
            let lo = number(kAXMinValueAttribute as String) ?? -1e9
            let hi = number(kAXMaxValueAttribute as String) ?? 1e9
            builder.setAttribute(element, kAXValueAttribute as String, Swift.min(Swift.max(cur + delta, lo), hi))
            return true
        }
    )
}

/// #107: build a Logic-12-style track-header rail (AXList id="Track Headers")
/// with one header carrying a "Volume" fader (range/value) and a pan slider
/// (empty desc, "0 Pan" value-indicator child). Returns the fader + pan.
@discardableResult
private func attachTrackHeaderRail(
    _ builder: FakeAXRuntimeBuilder,
    window: AXUIElement,
    siblings: [AXUIElement],
    baseID: Int,
    volume: (value: Double, min: Double, max: Double),
    pan: (value: Double, min: Double, max: Double)
) -> (volume: AXUIElement, pan: AXUIElement) {
    let rail = builder.element(baseID)
    builder.setAttribute(rail, kAXRoleAttribute as String, kAXListRole as String)
    builder.setAttribute(rail, kAXIdentifierAttribute as String, "Track Headers")
    let header = builder.element(baseID + 1)
    builder.setAttribute(header, kAXRoleAttribute as String, kAXLayoutItemRole as String)
    let volumeSlider = builder.element(baseID + 2)
    builder.setAttribute(volumeSlider, kAXRoleAttribute as String, kAXSliderRole as String)
    builder.setAttribute(volumeSlider, kAXDescriptionAttribute as String, "Volume")
    builder.setAttribute(volumeSlider, kAXValueAttribute as String, volume.value)
    builder.setAttribute(volumeSlider, kAXMinValueAttribute as String, volume.min)
    builder.setAttribute(volumeSlider, kAXMaxValueAttribute as String, volume.max)
    let panSlider = builder.element(baseID + 3)
    builder.setAttribute(panSlider, kAXRoleAttribute as String, kAXSliderRole as String)
    builder.setAttribute(panSlider, kAXDescriptionAttribute as String, "")
    builder.setAttribute(panSlider, kAXValueAttribute as String, pan.value)
    builder.setAttribute(panSlider, kAXMinValueAttribute as String, pan.min)
    builder.setAttribute(panSlider, kAXMaxValueAttribute as String, pan.max)
    let panIndicator = builder.element(baseID + 4)
    builder.setAttribute(panIndicator, kAXRoleAttribute as String, "AXValueIndicator")
    builder.setAttribute(panIndicator, kAXDescriptionAttribute as String, "0 Pan")
    builder.setChildren(panSlider, [panIndicator])
    builder.setChildren(header, [volumeSlider, panSlider])
    builder.setChildren(rail, [header])
    builder.setChildren(window, siblings + [rail])
    return (volumeSlider, panSlider)
}

private func makeSetInstrumentFixture() -> (
    builder: FakeAXRuntimeBuilder,
    app: AXUIElement,
    firstHeader: AXUIElement,
    secondHeader: AXUIElement,
    category: AXUIElement,
    preset: AXUIElement
) {
    let builder = FakeAXRuntimeBuilder()
    let app = builder.element(20_000)
    let window = builder.element(20_001)
    let trackList = builder.element(20_002)
    let firstHeader = builder.element(20_003)
    let firstName = builder.element(20_004)
    let secondHeader = builder.element(20_005)
    let secondName = builder.element(20_006)
    let browser = builder.element(20_007)
    let categoryList = builder.element(20_008)
    let presetList = builder.element(20_009)
    let category = builder.element(20_010)
    let preset = builder.element(20_011)

    builder.setAttribute(app, kAXMainWindowAttribute as String, window)
    builder.setChildren(window, [trackList, browser])

    builder.setAttribute(trackList, kAXRoleAttribute as String, kAXListRole as String)
    builder.setAttribute(trackList, kAXIdentifierAttribute as String, "Track Headers")
    builder.setChildren(trackList, [firstHeader, secondHeader])

    builder.setAttribute(firstHeader, kAXRoleAttribute as String, kAXLayoutItemRole as String)
    builder.setAttribute(firstHeader, kAXTitleAttribute as String, "Kick")
    builder.setAttribute(firstHeader, kAXSelectedAttribute as String, true)
    builder.setChildren(firstHeader, [firstName])
    builder.setAttribute(firstName, kAXRoleAttribute as String, kAXStaticTextRole as String)
    builder.setAttribute(firstName, kAXValueAttribute as String, "Kick")

    builder.setAttribute(secondHeader, kAXRoleAttribute as String, kAXLayoutItemRole as String)
    builder.setAttribute(secondHeader, kAXTitleAttribute as String, "Bass Track")
    builder.setAttribute(secondHeader, kAXSelectedAttribute as String, false)
    builder.setChildren(secondHeader, [secondName])
    builder.setAttribute(secondName, kAXRoleAttribute as String, kAXStaticTextRole as String)
    builder.setAttribute(secondName, kAXValueAttribute as String, "Bass Track")

    builder.setAttribute(browser, kAXRoleAttribute as String, kAXBrowserRole as String)
    builder.setAttribute(browser, kAXDescriptionAttribute as String, "Library")
    builder.setChildren(browser, [categoryList, presetList])

    builder.setAttribute(categoryList, kAXRoleAttribute as String, kAXListRole as String)
    builder.setChildren(categoryList, [category])
    builder.setAttribute(presetList, kAXRoleAttribute as String, kAXListRole as String)
    builder.setChildren(presetList, [preset])

    builder.setAttribute(category, kAXRoleAttribute as String, kAXStaticTextRole as String)
    builder.setAttribute(category, kAXValueAttribute as String, "Bass")
    builder.setAttribute(category, kAXPositionAttribute as String, axPoint(120, 120))
    builder.setAttribute(category, kAXSizeAttribute as String, axSize(90, 22))
    builder.setAttribute(category, kAXParentAttribute as String, categoryList)

    builder.setAttribute(preset, kAXRoleAttribute as String, kAXStaticTextRole as String)
    builder.setAttribute(preset, kAXValueAttribute as String, "Sub Bass")
    builder.setAttribute(preset, kAXPositionAttribute as String, axPoint(300, 120))
    builder.setAttribute(preset, kAXSizeAttribute as String, axSize(120, 22))
    builder.setAttribute(preset, kAXParentAttribute as String, presetList)

    builder.setAttribute(categoryList, kAXSelectedChildrenAttribute as String, [category])
    builder.setAttribute(presetList, kAXSelectedChildrenAttribute as String, [preset])

    return (builder, app, firstHeader, secondHeader, category, preset)
}

private func makeInstrumentCacheRoot(preset: String) -> LibraryRoot {
    let leaf = LibraryNode(name: preset, path: "Bass/\(preset)", kind: .leaf, children: [])
    let bass = LibraryNode(name: "Bass", path: "Bass", kind: .folder, children: [leaf])
    let root = LibraryNode(name: "(library-root)", path: "", kind: .folder, children: [bass])
    return LibraryRoot(
        generatedAt: "2026-09-02T00:00:00Z",
        scanDurationMs: 0,
        measuredSettleDelayMs: 0,
        selectionRestored: false,
        truncatedBranches: 0,
        probeTimeouts: 0,
        cycleCount: 0,
        nodeCount: 3,
        leafCount: 1,
        folderCount: 2,
        root: root,
        categories: ["Bass"],
        presetsByCategory: ["Bass": [preset]]
    )
}

@Test func testAccessibilityChannelStartRequiresTrustAndAllowsMissingLogic() async throws {
    let untrusted = AccessibilityChannel(runtime: makeAccessibilityRuntime(isTrusted: false))
    await #expect(throws: AccessibilityError.notTrusted) {
        try await untrusted.start()
    }

    let notRunning = AccessibilityChannel(runtime: makeAccessibilityRuntime(isTrusted: true, isRunning: false))
    try await notRunning.start()
}

@Test func testAccessibilityChannelHealthReflectsTrustRunningAndAppRoot() async {
    let untrusted = AccessibilityChannel(runtime: makeAccessibilityRuntime(isTrusted: false))
    let notRunning = AccessibilityChannel(runtime: makeAccessibilityRuntime(isTrusted: true, isRunning: false))
    let missingRoot = AccessibilityChannel(runtime: makeAccessibilityRuntime(isTrusted: true, isRunning: true, appRoot: nil))
    let healthy = AccessibilityChannel(runtime: makeAccessibilityRuntime())

    #expect(!(await untrusted.healthCheck().available))
    #expect(await untrusted.healthCheck().detail.contains("Accessibility not trusted"))

    #expect(!(await notRunning.healthCheck().available))
    #expect(await notRunning.healthCheck().detail.contains("Logic Pro is not running"))

    #expect(!(await missingRoot.healthCheck().available))
    #expect(await missingRoot.healthCheck().detail.contains("Cannot access Logic Pro AX element"))

    let healthyState = await healthy.healthCheck()
    #expect(healthyState.available)
    #expect(healthyState.detail.contains("AX connected"))
}

@Test func testAccessibilityHealthCheckDoesNotWaitBehindBlockingExecute() async {
    let probe = BlockingExecuteProbe()
    let base = makeAccessibilityRuntime()
    let runtime = AccessibilityChannel.Runtime(
        isTrusted: base.isTrusted,
        isLogicProRunning: base.isLogicProRunning,
        appRoot: base.appRoot,
        transportState: base.transportState,
        toggleTransportButton: base.toggleTransportButton,
        setTempo: base.setTempo,
        setCycleRange: base.setCycleRange,
        tracks: {
            probe.block()
            return .success("[]")
        },
        selectedTrack: base.selectedTrack,
        selectTrack: base.selectTrack,
        setTrackToggle: base.setTrackToggle,
        renameTrack: base.renameTrack,
        mixerState: base.mixerState,
        channelStrip: base.channelStrip,
        setMixerValue: base.setMixerValue,
        projectInfo: base.projectInfo,
        markers: base.markers,
        importMIDIFile: base.importMIDIFile,
        logicRuntime: base.logicRuntime
    )
    let channel = AccessibilityChannel(runtime: runtime)
    let healthCompletion = HealthCheckCompletion()

    let executeTask = Task.detached(priority: .userInitiated) {
        await channel.execute(operation: "track.get_tracks", params: [:])
    }
    #expect(probe.waitUntilEntered())

    let healthTask = Task.detached(priority: .userInitiated) {
        healthCompletion.set(await channel.healthCheck())
    }

    let finishedWhileExecuteBlocked = await waitUntilHealthCheckReady(healthCompletion)
    probe.unblock()
    _ = await executeTask.value
    _ = await healthTask.value

    #expect(finishedWhileExecuteBlocked)
    let health = healthCompletion.get()
    #expect(health!.available)
    #expect(health!.detail.contains("AX connected"))
}

@Test func testAccessibilityChannelExecuteRejectsWhenLogicNotRunning() async {
    let channel = AccessibilityChannel(runtime: makeAccessibilityRuntime(isRunning: false))

    let result = await channel.execute(operation: "transport.get_state", params: [:])

    #expect(!result.isSuccess)
    #expect(result.message.contains("Logic Pro is not running"))
}

@Test func testAccessibilityChannelRoutesImplementedOperationsThroughRuntime() async {
    let recorder = AccessibilityRuntimeRecorder()
    let channel = AccessibilityChannel(runtime: makeAccessibilityRuntime(recorder: recorder))

    let operations: [(String, [String: String])] = [
        ("transport.get_state", [:]),
        ("transport.toggle_cycle", [:]),
        ("transport.toggle_metronome", [:]),
        ("transport.toggle_count_in", [:]),
        ("transport.toggle_autopunch", [:]),
        ("transport.play", [:]),
        ("transport.stop", [:]),
        ("transport.record", [:]),
        ("transport.set_tempo", ["tempo": "128"]),
        ("transport.set_cycle_range", ["start": "1.1.1.1", "end": "9.1.1.1"]),
        ("track.get_tracks", [:]),
        ("track.get_selected", [:]),
        ("track.select", ["index": "4"]),
        ("track.set_mute", ["index": "1", "enabled": "true"]),
        ("track.set_solo", ["index": "2", "enabled": "false"]),
        ("track.set_arm", ["index": "3", "enabled": "true"]),
        ("track.rename", ["index": "5", "name": "Bass"]),
        ("mixer.get_state", [:]),
        ("mixer.get_channel_strip", ["index": "2"]),
        ("mixer.set_volume", ["index": "2", "value": "0.75"]),
        ("mixer.set_pan", ["index": "2", "value": "-0.2"]),
        ("nav.get_markers", [:]),
        ("nav.open_marker_list", [:]),
        ("nav.create_marker", ["name": "Intro"]),
        ("project.get_info", [:]),
    ]

    for (operation, params) in operations {
        let result = await channel.execute(operation: operation, params: params)
        #expect(result.isSuccess, "Expected \(operation) to route through runtime")
    }

    #expect(recorder.transportButtons == ["Cycle", "Metronome", "CountIn", "AutoPunch", "Play", "Stop", "Record"])
    #expect(recorder.tempoParams == [["tempo": "128"]])
    #expect(recorder.cycleRangeParams == [["start": "1.1.1.1", "end": "9.1.1.1"]])
    #expect(recorder.selectParams == [["index": "4"]])
    #expect(recorder.renameParams == [["index": "5", "name": "Bass"]])
    #expect(recorder.channelStripParams == [["index": "2"]])
    #expect(recorder.markerListOpenCount == 1)
    #expect(recorder.createMarkerParams == [["name": "Intro"]])

    #expect(recorder.trackToggleCalls.count == 3)
    #expect(recorder.trackToggleCalls[0].1 == "Mute")
    #expect(recorder.trackToggleCalls[1].1 == "Solo")
    #expect(recorder.trackToggleCalls[2].1 == "Record")

    #expect(recorder.mixerValueCalls.count == 2)
    #expect(recorder.mixerValueCalls[0].1 == .volume)
    #expect(recorder.mixerValueCalls[1].1 == .pan)
}

@Test func testAccessibilityChannelMIDIImportValidatesManagedTempPathBeforeRuntimeImport() async throws {
    let recorder = AccessibilityRuntimeRecorder()
    let channel = AccessibilityChannel(runtime: makeAccessibilityRuntime(recorder: recorder))
    let tempFile = try SMFWriter.temporaryMIDIFile()
    try Data([0x4d, 0x54, 0x68, 0x64]).write(to: tempFile.fileURL)
    defer { SMFWriter.cleanupTemporaryMIDIFile(tempFile) }

    let missing = await channel.execute(operation: "midi.import_file", params: [:])
    let invalid = await channel.execute(operation: "midi.import_file", params: ["path": "/tmp/not-managed.mid"])
    let valid = await channel.execute(operation: "midi.import_file", params: ["path": tempFile.fileURL.path])

    #expect(!missing.isSuccess)
    #expect(missing.message.contains("requires 'path'"))
    #expect(!invalid.isSuccess)
    #expect(invalid.message.contains("server-managed LogicProMCP temp .mid"))
    #expect(valid.isSuccess)
    #expect(recorder.importedMIDIPaths == [tempFile.fileURL.path])
}

@Test func testAccessibilityChannelFastValidationErrorsCoverDeepOperationsWithoutTouchingUI() async {
    let channel = AccessibilityChannel(runtime: makeAccessibilityRuntime())
    let cases: [(String, [String: String], String)] = [
        ("transport.goto_position", [:], "goto_position requires"),
        ("transport.goto_position", ["position": "01:02:03:04"], "cannot handle timecode"),
        ("project.save_as", [:], "Missing 'path'"),
        ("project.save_as", ["path": "relative.logicx"], "absolute .logicx"),
        ("track.set_instrument", [:], "Missing path"),
        ("track.set_instrument", ["path": "Bass"], "at least 2 segments"),
        ("plugin.insert", [:], "explicit 'track'"),
        ("plugin.insert", ["track": "0"], "measured canon"),
        ("plugin.insert", ["track": "0", "slot": "x"], "'slot' must be"),
        ("plugin.insert", ["track": "0", "slot": "1"], "unsupported plugin"),
    ]

    // Source mutation applied once: replace `result.message.contains(expected)` with `false`.
    // The per-row binding must make that validation assertion fail for every table row.
    for (operation, params, expected) in cases {
        let result = await channel.execute(operation: operation, params: params)
        #expect(!result.isSuccess, "Expected \(operation) to fail validation")
        #expect(result.message.contains(expected), "Expected \(result.message) to contain \(expected)")
    }
}

@Test func testAccessibilityChannelReturnsExpectedUnimplementedAndUnsupportedErrors() async {
    let channel = AccessibilityChannel(runtime: makeAccessibilityRuntime())

    let expectations: [(String, String)] = [
        // v3.1.2 P2-1: track.set_color now returns a State C envelope with
        // `error:"not_implemented"` instead of a plain free-form string.
        ("track.set_color", "\"error\":\"not_implemented\""),
        // #592: these six had accessibility arms that only ever refused, and their table rows are
        // gone with them. `mixer.set_send` and `automation.set_mode` are NOT in this list because
        // they are implemented elsewhere — MCU and the key-command channel — and their accessibility
        // arms were unreachable code that made the operations look unbuilt to anyone grepping.
        ("mixer.set_input", "Unsupported AX operation"),
        ("mixer.set_output", "Unsupported AX operation"),
        ("mixer.toggle_eq", "Unsupported AX operation"),
        ("mixer.reset_strip", "Unsupported AX operation"),
        // #575: the five unimplemented region operations lost both their routing rows and their
        // channel arm. An operation nothing implements now answers the same way any unknown one
        // does, instead of a sentence that reads as a promise.
        ("region.select", "Unsupported AX operation"),
        ("region.loop", "Unsupported AX operation"),
        ("region.set_name", "Unsupported AX operation"),
        ("region.move", "Unsupported AX operation"),
        ("region.resize", "Unsupported AX operation"),
        ("plugin.list", "Unsupported AX operation"),
        ("automation.get_mode", "Unsupported AX operation"),
        ("unknown.operation", "Unsupported AX operation"),
    ]

    for (operation, message) in expectations {
        let result = await channel.execute(operation: operation, params: [:])
        #expect(!result.isSuccess)
        #expect(result.message.contains(message), "Expected \(operation) to return '\(message)'")
    }
}

@Test func testRenameMarkerRejectsInvalidDirectChannelParams() async {
    let channel = AccessibilityChannel(runtime: makeAccessibilityRuntime())

    let result = await channel.execute(
        operation: "nav.rename_marker",
        params: [:]
    )

    #expect(!result.isSuccess)
    let obj = decodeAccessibilityJSON(result.message)
    #expect(!((obj["success"] as? Bool)!))
    #expect(obj["error"] as? String == "invalid_params")
}

private final class MarkerRenameSurface: @unchecked Sendable {
    let builder = FakeAXRuntimeBuilder()
    let app: AXUIElement
    let arrange: AXUIElement
    let window: AXUIElement
    private let table: AXUIElement
    private let rows: [AXUIElement]
    private let nameTexts: [AXUIElement]
    private let editButton: AXUIElement
    let editor: AXUIElement
    private let textWindow: AXUIElement
    private let closeButton: AXUIElement
    private let openTextItem: AXUIElement
    private let commitTarget: Int
    private let postCommitOrder: [Int]
    private let dropReadbackAfterCommit: Bool
    private let postCommitArrangeDocument: String?
    private var stagedName: String?
    private(set) var editPressCount = 0
    private(set) var targetNameWhenStaged: String?

    init(
        commitTarget: Int,
        postCommitOrder: [Int] = [0, 1],
        dropReadbackAfterCommit: Bool = false,
        initialNames: [String] = ["Old Target", "Other Marker"],
        positions: [String] = ["1 1 1 1", "5 1 1 1"],
        projectTitle: String = "Fixture",
        arrangeDocument: String = "/projects/Fixture.logicx",
        markerDocument: String = "/projects/Fixture.logicx",
        postCommitArrangeDocument: String? = nil
    ) {
        self.commitTarget = commitTarget
        self.postCommitOrder = postCommitOrder
        self.dropReadbackAfterCommit = dropReadbackAfterCommit
        self.postCommitArrangeDocument = postCommitArrangeDocument
        app = builder.element(7_100)
        arrange = builder.element(7_101)
        window = builder.element(7_102)
        table = builder.element(7_103)
        editButton = builder.element(7_104)
        editor = builder.element(7_105)
        textWindow = builder.element(7_106)
        closeButton = builder.element(7_108)
        let catching = builder.element(7_107)
        let menuBar = builder.element(7_150), navigate = builder.element(7_151), menu = builder.element(7_152)
        openTextItem = builder.element(7_153)

        builder.setAttribute(app, kAXMainWindowAttribute as String, arrange)
        builder.setAttribute(app, kAXWindowsAttribute as String, [arrange, window])
        builder.setAttribute(arrange, kAXRoleAttribute as String, kAXWindowRole as String)
        builder.setAttribute(arrange, kAXTitleAttribute as String, "\(projectTitle) - Tracks")
        builder.setAttribute(arrange, kAXDocumentAttribute as String, arrangeDocument)
        builder.setAttribute(window, kAXRoleAttribute as String, kAXWindowRole as String)
        builder.setAttribute(window, kAXTitleAttribute as String, "\(projectTitle) - Marker List")
        builder.setAttribute(window, kAXDocumentAttribute as String, markerDocument)
        builder.setAttribute(table, kAXRoleAttribute as String, kAXTableRole as String)
        // Logic titles the Marker Text window as it titles the Marker List.
        builder.setAttribute(textWindow, kAXRoleAttribute as String, kAXWindowRole as String)
        builder.setAttribute(textWindow, kAXTitleAttribute as String, "\(projectTitle) - Marker List")
        builder.setAttribute(textWindow, kAXCloseButtonAttribute as String, closeButton)
        builder.setAttribute(catching, kAXRoleAttribute as String, kAXCheckBoxRole as String)
        builder.setAttribute(catching, kAXDescriptionAttribute as String, "Catch Playhead")
        builder.setAttribute(catching, kAXValueAttribute as String, 0)
        builder.setAttribute(app, kAXMenuBarAttribute as String, menuBar)
        for (element, role) in [(menuBar, kAXMenuBarRole), (navigate, kAXMenuBarItemRole),
                                (menu, kAXMenuRole), (openTextItem, kAXMenuItemRole)] {
            builder.setAttribute(element, kAXRoleAttribute as String, role as String)
        }
        builder.setAttribute(navigate, kAXTitleAttribute as String, AXLocalePolicy.navigateMenuBar.canonical)
        builder.setAttribute(openTextItem, kAXTitleAttribute as String, AXLocalePolicy.openMarkerTextMenuItem.canonical)
        builder.setAttribute(openTextItem, kAXEnabledAttribute as String, true)
        builder.setChildren(menuBar, [navigate])
        builder.setChildren(navigate, [menu])
        builder.setChildren(menu, [openTextItem])
        builder.setAttribute(editButton, kAXRoleAttribute as String, kAXCheckBoxRole as String)
        builder.setAttribute(editButton, kAXValueAttribute as String, 0)
        builder.setAttribute(editButton, kAXDescriptionAttribute as String, "Edit")
        builder.setAttribute(editor, kAXRoleAttribute as String, kAXTextAreaRole as String)
        builder.setAttribute(editor, kAXValueAttribute as String, initialNames[0])
        builder.setChildren(arrange, [FakeControlBar(builder, base: 7_110).bar])

        var builtRows: [AXUIElement] = []
        var builtNameTexts: [AXUIElement] = []
        let values = [(positions[0], initialNames[0]), (positions[1], initialNames[1])]
        for (index, value) in values.enumerated() {
            let base = 7_120 + index * 10
            let row = builder.element(base)
            let lockCell = builder.element(base + 1)
            let positionCell = builder.element(base + 2)
            let positionText = builder.element(base + 3)
            let nameCell = builder.element(base + 4)
            let nameText = builder.element(base + 5)
            builder.setAttribute(row, kAXRoleAttribute as String, kAXRowRole as String)
            for cell in [lockCell, positionCell, nameCell] {
                builder.setAttribute(cell, kAXRoleAttribute as String, kAXCellRole as String)
            }
            builder.setAttribute(positionText, kAXDescriptionAttribute as String, value.0)
            builder.setAttribute(nameText, kAXDescriptionAttribute as String, value.1)
            builder.setChildren(positionCell, [positionText])
            builder.setChildren(nameCell, [nameText])
            builder.setChildren(row, [lockCell, positionCell, nameCell])
            builtRows.append(row)
            builtNameTexts.append(nameText)
        }
        rows = builtRows
        nameTexts = builtNameTexts
        builder.setAttribute(table, "AXRows", builtRows)
        builder.setChildren(table, builtRows)
        builder.setChildren(window, [table])
        builder.setChildren(textWindow, [catching, editButton, editor])
    }

    func makeRuntime(
        attributeValueHandler: (@Sendable (AXUIElement, String) -> AnyObject??)? = nil
    ) -> AXLogicProElements.Runtime {
        builder.makeLogicRuntime(
            appElement: app,
            attributeValueHandler: attributeValueHandler,
            setAttributeHandler: { [self] element, attribute, value in
                builder.setAttribute(element, attribute, value)
                if builder.elementID(element) == builder.elementID(editor),
                   attribute == (kAXValueAttribute as String),
                   let name = value as? String {
                    targetNameWhenStaged = builder.attributeValue(
                        nameTexts[0],
                        kAXDescriptionAttribute as String
                    ) as? String
                    stagedName = name
                }
                return true
            },
            performActionHandler: { [self] element, action in
                if CFEqual(element, openTextItem) {
                    builder.setAttribute(app, kAXWindowsAttribute as String, [arrange, window, textWindow])
                } else if CFEqual(element, closeButton) {
                    builder.setAttribute(app, kAXWindowsAttribute as String, [arrange, window])
                }
                guard builder.elementID(element) == builder.elementID(editButton),
                      action == (kAXPressAction as String) else { return true }
                editPressCount += 1
                builder.setAttribute(editButton, kAXValueAttribute as String, editPressCount % 2)
                guard editPressCount == 2, let stagedName else { return true }
                builder.setAttribute(
                    nameTexts[commitTarget],
                    kAXDescriptionAttribute as String,
                    stagedName
                )
                if dropReadbackAfterCommit {
                    builder.setAttribute(table, "AXRows", [AXUIElement]())
                    builder.setChildren(table, [])
                } else {
                    let reordered = postCommitOrder.map { rows[$0] }
                    builder.setAttribute(table, "AXRows", reordered)
                    builder.setChildren(table, reordered)
                }
                if let postCommitArrangeDocument {
                    builder.setAttribute(
                        arrange,
                        kAXDocumentAttribute as String,
                        postCommitArrangeDocument
                    )
                }
                return true
            }
        )
    }

    func channel(runtime: AXLogicProElements.Runtime) -> AccessibilityChannel {
        makeAXBackedAccessibilityChannel(builder: builder, app: app, logicRuntime: runtime)
    }

    func markers(runtime: AXLogicProElements.Runtime) -> [MarkerState] {
        switch AXLogicProElements.enumerateMarkersFromListWindow(window, runtime: runtime.ax) {
        case .success(let markers): return markers
        case .failure: return []
        }
    }
}

private final class MarkerWindowReadSequence: @unchecked Sendable {
    private let app: AXUIElement
    private let snapshots: [[AXUIElement]]
    private var reads = 0

    init(app: AXUIElement, snapshots: [[AXUIElement]]) {
        self.app = app
        self.snapshots = snapshots
    }

    func read(element: AXUIElement, attribute: String) -> AnyObject?? {
        guard CFEqual(element, app), attribute == (kAXWindowsAttribute as String) else {
            return nil
        }
        reads += 1
        let windows = snapshots[min(reads - 1, snapshots.count - 1)]
        return .some(windows as NSArray)
    }
}

@Test func renameMarkerTracksStablePositionAcrossRowReorder() async {
    let surface = MarkerRenameSurface(commitTarget: 0, postCommitOrder: [1, 0])
    let runtime = surface.makeRuntime()
    let result = await surface.channel(runtime: runtime).execute(
        operation: "nav.rename_marker",
        params: ["index": "0", "name": "Zulu Target"]
    )
    let body = decodeAccessibilityJSON(result.message)
    let markers = surface.markers(runtime: runtime)

    #expect(body["state"] as? String == "A")
    #expect(body["observed_name"] as? String == "Zulu Target")
    #expect(body["target_position"] == nil)
    #expect(body["observed_position"] == nil)
    #expect(body["identity_match_count"] == nil)
    #expect(body["observed_index"] == nil)
    #expect(body["write_source"] == nil)
    #expect(body["verification_source"] == nil)
    #expect(markers.first { $0.position == "1.1.1.1" }?.name == "Zulu Target")
    #expect(markers.first { $0.position == "5.1.1.1" }?.name == "Other Marker")
    #expect(surface.targetNameWhenStaged == "Old Target")
    #expect(surface.editPressCount == 2)
}

@Test func renameMarkerNeverVerifiesAReplacementOrdinal() async {
    let surface = MarkerRenameSurface(commitTarget: 1, postCommitOrder: [1, 0])
    let runtime = surface.makeRuntime()
    let result = await surface.channel(runtime: runtime).execute(
        operation: "nav.rename_marker",
        params: ["index": "0", "name": "Wrongly Applied"]
    )
    let body = decodeAccessibilityJSON(result.message)
    let markers = surface.markers(runtime: runtime)

    #expect(body["state"] as? String == "B")
    guard body["state"] as? String == "B" else { return }
    #expect(!((body["verified"] as? Bool)!))
    #expect(markers.first { $0.position == "1.1.1.1" }?.name == "Old Target")
    #expect(markers.first { $0.position == "5.1.1.1" }?.name == "Wrongly Applied")
}

@Test func renameMarkerAttemptedWriteWithoutReadbackIsStateB() async {
    let surface = MarkerRenameSurface(commitTarget: 0, dropReadbackAfterCommit: true)
    let runtime = surface.makeRuntime()
    let result = await surface.channel(runtime: runtime).execute(
        operation: "nav.rename_marker",
        params: ["index": "0", "name": "Committed But Hidden"]
    )
    let body = decodeAccessibilityJSON(result.message)

    #expect(body["state"] as? String == "B")
    guard body["state"] as? String == "B" else { return }
    #expect(!((body["verified"] as? Bool)!))
    #expect((body["write_attempted"] as? Bool)!)
    #expect(surface.editPressCount == 2)
}

@Test func renameMarkerDuplicateCanonicalPositionCannotReachStateA() async {
    let surface = MarkerRenameSurface(
        commitTarget: 0,
        positions: ["1 1 1 1", "1 1 1 1"]
    )
    let runtime = surface.makeRuntime()
    let result = await surface.channel(runtime: runtime).execute(
        operation: "nav.rename_marker",
        params: ["index": "0", "name": "Ambiguous Target"]
    )
    let body = decodeAccessibilityJSON(result.message)

    #expect(body["state"] as? String == "C")
    #expect(!((body["write_attempted"] as? Bool)!))
    #expect(surface.editPressCount == 0)
}

@Test func renameMarkerAlreadyMatchingAmbiguousIdentityCannotReachStateA() async {
    let surface = MarkerRenameSurface(
        commitTarget: 0,
        initialNames: ["Already Named", "Other Marker"],
        positions: ["1 1 1 1", "1 1 1 1"]
    )
    let runtime = surface.makeRuntime()
    let result = await surface.channel(runtime: runtime).execute(
        operation: "nav.rename_marker",
        params: ["index": "0", "name": "Already Named"]
    )
    let body = decodeAccessibilityJSON(result.message)

    #expect(body["state"] as? String == "B")
    #expect(!((body["verified"] as? Bool)!))
    #expect(!((body["write_attempted"] as? Bool)!))
    #expect(surface.editPressCount == 0)
}

@Test func renameMarkerRejectsSameBasenameForeignProjectWindow() async {
    let surface = MarkerRenameSurface(
        commitTarget: 0,
        projectTitle: "Song",
        arrangeDocument: "/A/Song.logicx",
        markerDocument: "/B/Song.logicx"
    )
    let runtime = surface.makeRuntime()
    let result = await surface.channel(runtime: runtime).execute(
        operation: "nav.rename_marker",
        params: ["index": "0", "name": "Must Stay In A"]
    )
    let body = decodeAccessibilityJSON(result.message)

    #expect(body["state"] as? String == "C")
    #expect(body["operation"] as? String == "nav.rename_marker")
    #expect(body["hint"] as? String == "The requested marker target could not be verified.")
    #expect(!((body["write_attempted"] as? Bool)!))
    #expect(surface.editPressCount == 0)
}

@Test func renameMarkerProjectSwitchAfterWriteCannotReachStateA() async {
    let surface = MarkerRenameSurface(
        commitTarget: 0,
        postCommitArrangeDocument: "/projects/Other.logicx"
    )
    let runtime = surface.makeRuntime()
    let result = await surface.channel(runtime: runtime).execute(
        operation: "nav.rename_marker",
        params: ["index": "0", "name": "Written Before Switch"]
    )
    let body = decodeAccessibilityJSON(result.message)

    #expect(body["state"] as? String == "B")
    #expect(!((body["verified"] as? Bool)!))
    #expect((body["write_attempted"] as? Bool)!)
}

@Test func renameMarkerDoesNotReuseOpenResultWhenWindowDisappears() async {
    let surface = MarkerRenameSurface(commitTarget: 0)
    let sequence = MarkerWindowReadSequence(
        app: surface.app,
        snapshots: [
            [surface.arrange],
            [surface.arrange, surface.window],
            [surface.arrange],
        ]
    )
    let runtime = surface.makeRuntime(attributeValueHandler: sequence.read)
    let result = await surface.channel(runtime: runtime).execute(
        operation: "nav.rename_marker",
        params: ["index": "0", "name": "Never Attempted"]
    )
    let body = decodeAccessibilityJSON(result.message)

    #expect(body["state"] as? String == "C")
    #expect(body["operation"] as? String == "nav.rename_marker")
    #expect(body["error"] as? String == "readback_unavailable")
    #expect(body["hint"] as? String == "The requested marker target could not be verified after opening.")
    #expect(surface.editPressCount == 0)
}

@Test func testAccessibilityChannelAXBackedRegionReadReturnsParsedRegions() async throws {
    let builder = FakeAXRuntimeBuilder()
    let app = builder.element(800)
    let window = builder.element(801)
    let headerRail = builder.element(802)
    let trackHeader = builder.element(803)
    let contentGroup = builder.element(804)
    let region = builder.element(805)

    builder.setAttribute(app, kAXMainWindowAttribute as String, window)
    builder.setChildren(window, [headerRail, contentGroup])

    builder.setAttribute(headerRail, kAXRoleAttribute as String, kAXGroupRole as String)
    builder.setAttribute(headerRail, kAXDescriptionAttribute as String, "트랙 헤더")
    builder.setChildren(headerRail, [trackHeader])

    builder.setAttribute(trackHeader, kAXRoleAttribute as String, kAXLayoutItemRole as String)
    builder.setAttribute(trackHeader, kAXPositionAttribute as String, axPoint(0, 100))
    builder.setAttribute(trackHeader, kAXSizeAttribute as String, axSize(200, 40))

    builder.setAttribute(contentGroup, kAXRoleAttribute as String, kAXGroupRole as String)
    builder.setAttribute(contentGroup, kAXDescriptionAttribute as String, "트랙 콘텐츠")
    builder.setChildren(contentGroup, [region])

    builder.setAttribute(region, kAXRoleAttribute as String, kAXLayoutItemRole as String)
    builder.setAttribute(region, kAXDescriptionAttribute as String, "Deluxe Classic")
    builder.setAttribute(region, kAXHelpAttribute as String, "리전은 1 마디 에서 시작하여 3 마디 에서 끝납니다., MIDI 리전.")
    builder.setAttribute(region, kAXPositionAttribute as String, axPoint(240, 108))
    builder.setAttribute(region, kAXSizeAttribute as String, axSize(320, 24))

    let channel = makeAXBackedAccessibilityChannel(builder: builder, app: app)
    let result = await channel.execute(operation: "region.get_regions", params: [:])

    #expect(result.isSuccess)

    let regions = try RegionInfo.decodeToolPayload(result.message)
    #expect(regions.count == 1)
    #expect(regions[0].name == "Deluxe Classic")
    #expect(regions[0].trackIndex == 0)
    #expect(regions[0].startBar == 1)
    #expect(regions[0].endBar == 3)
    #expect(regions[0].kind == "midi")
}

@Test func testAccessibilityChannelAXBackedRegionsMarkViewportSubsetIncomplete() async throws {
    let builder = FakeAXRuntimeBuilder()
    let app = builder.element(900)
    let window = builder.element(901)
    let headerRail = builder.element(902)
    let header0 = builder.element(903)
    let header1 = builder.element(904)
    let contentGroup = builder.element(905)
    let visibleMIDI = builder.element(906)
    let offscreenAudio = builder.element(907)
    let visibleDrummer = builder.element(908)

    builder.setAttribute(app, kAXMainWindowAttribute as String, window)
    builder.setChildren(window, [headerRail, contentGroup])
    builder.setAttribute(window, kAXPositionAttribute as String, axPoint(0, 0))
    builder.setAttribute(window, kAXSizeAttribute as String, axSize(1_200, 400))

    builder.setAttribute(headerRail, kAXRoleAttribute as String, kAXGroupRole as String)
    builder.setAttribute(headerRail, kAXDescriptionAttribute as String, "Tracks header")
    builder.setChildren(headerRail, [header0, header1])

    builder.setAttribute(header0, kAXRoleAttribute as String, kAXLayoutItemRole as String)
    builder.setAttribute(header0, kAXPositionAttribute as String, axPoint(0, 100))
    builder.setAttribute(header0, kAXSizeAttribute as String, axSize(200, 40))

    builder.setAttribute(header1, kAXRoleAttribute as String, kAXLayoutItemRole as String)
    builder.setAttribute(header1, kAXPositionAttribute as String, axPoint(0, 160))
    builder.setAttribute(header1, kAXSizeAttribute as String, axSize(200, 40))

    builder.setAttribute(contentGroup, kAXRoleAttribute as String, kAXGroupRole as String)
    builder.setAttribute(contentGroup, kAXDescriptionAttribute as String, "Tracks contents")
    builder.setChildren(contentGroup, [visibleMIDI, offscreenAudio, visibleDrummer])

    builder.setAttribute(visibleMIDI, kAXRoleAttribute as String, kAXLayoutItemRole as String)
    builder.setAttribute(visibleMIDI, kAXDescriptionAttribute as String, "MIDI Region")
    builder.setAttribute(visibleMIDI, kAXHelpAttribute as String, "Region starts at 1 bars and ends at 2 bars, MIDI region.")
    builder.setAttribute(visibleMIDI, kAXPositionAttribute as String, axPoint(240, 108))
    builder.setAttribute(visibleMIDI, kAXSizeAttribute as String, axSize(320, 24))

    builder.setAttribute(offscreenAudio, kAXRoleAttribute as String, kAXLayoutItemRole as String)
    builder.setAttribute(offscreenAudio, kAXDescriptionAttribute as String, "Audio Region")
    builder.setAttribute(offscreenAudio, kAXHelpAttribute as String, "Region starts at 33 bars and ends at 34 bars, audio region.")
    builder.setAttribute(offscreenAudio, kAXPositionAttribute as String, axPoint(2_500, 108))
    builder.setAttribute(offscreenAudio, kAXSizeAttribute as String, axSize(320, 24))

    builder.setAttribute(visibleDrummer, kAXRoleAttribute as String, kAXLayoutItemRole as String)
    builder.setAttribute(visibleDrummer, kAXDescriptionAttribute as String, "Session Player Region")
    builder.setAttribute(visibleDrummer, kAXHelpAttribute as String, "Region starts at 9 bars and ends at 13 bars, Session Player region.")
    builder.setAttribute(visibleDrummer, kAXPositionAttribute as String, axPoint(260, 168))
    builder.setAttribute(visibleDrummer, kAXSizeAttribute as String, axSize(360, 24))

    let channel = makeAXBackedAccessibilityChannel(builder: builder, app: app)
    let result = await channel.execute(operation: "region.get_regions", params: [:])

    #expect(result.isSuccess)

    let payload = try #require(
        JSONSerialization.jsonObject(with: Data(result.message.utf8)) as? [String: Any]
    )
    #expect(!((payload["complete"] as? Bool)!))
    #expect(payload["scope"] as? String == "visible_arrange_area")
    #expect(payload["reason"] as? String == "logic_ax_viewport_only")
    #expect(payload["returned_count"] as? Int == 2)
    let regionValue = try #require(payload["regions"])
    let regionData = try JSONSerialization.data(withJSONObject: regionValue)
    let regions = try JSONDecoder().decode([RegionInfo].self, from: regionData)
    #expect(regions.count == 2)
    #expect(regions[0].name == "MIDI Region")
    #expect(regions[0].trackIndex == 0)
    #expect(regions[0].startBar == 1)
    #expect(regions[0].endBar == 2)
    #expect(regions[0].kind == "midi")
    #expect(regions[1].name == "Session Player Region")
    #expect(regions[1].trackIndex == 1)
    #expect(regions[1].startBar == 9)
    #expect(regions[1].endBar == 13)
    #expect(regions[1].kind == "drummer")
}

@Test func testAccessibilityChannelAXBackedRegionsMissingContentGroupIncludesHint() async {
    let builder = FakeAXRuntimeBuilder()
    let app = builder.element(950)
    let window = builder.element(951)
    let headerRail = builder.element(952)
    let projectGroup = builder.element(953)

    builder.setAttribute(app, kAXMainWindowAttribute as String, window)
    builder.setChildren(window, [headerRail, projectGroup])

    builder.setAttribute(headerRail, kAXRoleAttribute as String, kAXGroupRole as String)
    builder.setAttribute(headerRail, kAXDescriptionAttribute as String, "Tracks header")

    builder.setAttribute(projectGroup, kAXRoleAttribute as String, kAXGroupRole as String)
    builder.setAttribute(projectGroup, kAXDescriptionAttribute as String, "Project")

    let channel = makeAXBackedAccessibilityChannel(builder: builder, app: app)
    let result = await channel.execute(operation: "region.get_regions", params: [:])

    #expect(!result.isSuccess)
    #expect(result.message.contains("Track Content group not found"))
    #expect(result.message.contains("Tracks header"))
    #expect(result.message.contains("Recovery hint"))
}

@Test func testAccessibilityChannelAXBackedRegionReadAcceptsPluralTracksContentsLabel() async throws {
    let builder = FakeAXRuntimeBuilder()
    let app = builder.element(70)
    let window = builder.element(71)
    let headerRail = builder.element(72)
    let trackHeader = builder.element(73)
    let contentGroup = builder.element(74)
    let region = builder.element(75)

    builder.setAttribute(app, kAXMainWindowAttribute as String, window)
    builder.setChildren(window, [headerRail, contentGroup])

    builder.setAttribute(headerRail, kAXRoleAttribute as String, kAXGroupRole as String)
    builder.setAttribute(headerRail, kAXDescriptionAttribute as String, "Tracks header")
    builder.setChildren(headerRail, [trackHeader])

    builder.setAttribute(trackHeader, kAXRoleAttribute as String, kAXLayoutItemRole as String)
    builder.setAttribute(trackHeader, kAXPositionAttribute as String, axPoint(0, 100))
    builder.setAttribute(trackHeader, kAXSizeAttribute as String, axSize(200, 40))

    builder.setAttribute(contentGroup, kAXRoleAttribute as String, kAXGroupRole as String)
    builder.setAttribute(contentGroup, kAXDescriptionAttribute as String, "Tracks contents")
    builder.setChildren(contentGroup, [region])

    builder.setAttribute(region, kAXRoleAttribute as String, kAXLayoutItemRole as String)
    builder.setAttribute(region, kAXDescriptionAttribute as String, "Imported Idea")
    builder.setAttribute(region, kAXHelpAttribute as String, "Region starts at bar 1 and ends at bar 2, MIDI region.")
    builder.setAttribute(region, kAXPositionAttribute as String, axPoint(240, 108))
    builder.setAttribute(region, kAXSizeAttribute as String, axSize(320, 24))

    let channel = makeAXBackedAccessibilityChannel(builder: builder, app: app)
    let result = await channel.execute(operation: "region.get_regions", params: [:])

    #expect(result.isSuccess)

    let regions = try RegionInfo.decodeToolPayload(result.message)
    #expect(regions.count == 1)
    #expect(regions[0].name == "Imported Idea")
    #expect(regions[0].trackIndex == 0)
    #expect(regions[0].startBar == 1)
    #expect(regions[0].endBar == 2)
    #expect(regions[0].kind == "midi")
}

@Test func testAccessibilityChannelAXBackedRegionReadAcceptsNumericBeforeBarEnglishHelp() async throws {
    let builder = FakeAXRuntimeBuilder()
    let app = builder.element(76)
    let window = builder.element(77)
    let headerRail = builder.element(78)
    let trackHeader = builder.element(79)
    let contentGroup = builder.element(80)
    let region = builder.element(81)

    builder.setAttribute(app, kAXMainWindowAttribute as String, window)
    builder.setChildren(window, [headerRail, contentGroup])

    builder.setAttribute(headerRail, kAXRoleAttribute as String, kAXGroupRole as String)
    builder.setAttribute(headerRail, kAXDescriptionAttribute as String, "Tracks header")
    builder.setChildren(headerRail, [trackHeader])

    builder.setAttribute(trackHeader, kAXRoleAttribute as String, kAXLayoutItemRole as String)
    builder.setAttribute(trackHeader, kAXPositionAttribute as String, axPoint(0, 100))
    builder.setAttribute(trackHeader, kAXSizeAttribute as String, axSize(200, 40))

    builder.setAttribute(contentGroup, kAXRoleAttribute as String, kAXGroupRole as String)
    builder.setAttribute(contentGroup, kAXDescriptionAttribute as String, "Tracks contents")
    builder.setChildren(contentGroup, [region])

    builder.setAttribute(region, kAXRoleAttribute as String, kAXLayoutItemRole as String)
    builder.setAttribute(region, kAXDescriptionAttribute as String, "Imported Idea")
    builder.setAttribute(
        region,
        kAXHelpAttribute as String,
        "Region starts at 1 bar  and ends at 2 bars , MIDI region."
    )
    builder.setAttribute(region, kAXPositionAttribute as String, axPoint(240, 108))
    builder.setAttribute(region, kAXSizeAttribute as String, axSize(320, 24))

    let channel = makeAXBackedAccessibilityChannel(builder: builder, app: app)
    let result = await channel.execute(operation: "region.get_regions", params: [:])

    #expect(result.isSuccess)

    let regions = try RegionInfo.decodeToolPayload(result.message)
    #expect(regions.count == 1)
    #expect(regions[0].name == "Imported Idea")
    #expect(regions[0].trackIndex == 0)
    #expect(regions[0].startBar == 1)
    #expect(regions[0].endBar == 2)
    #expect(regions[0].kind == "midi")
}

@Test func testAccessibilityChannelAXBackedTransportDefaultsUseFakeAXTree() async throws {
    let builder = FakeAXRuntimeBuilder()
    let app = builder.element(100)
    let window = builder.element(101)
    let transport = builder.element(102)
    let play = builder.element(103)
    let cycle = builder.element(104)
    let tempoText = builder.element(105)
    let positionText = builder.element(106)
    let timeText = builder.element(107)
    let tempoField = builder.element(108)

    builder.setAttribute(app, kAXMainWindowAttribute as String, window)
    builder.setChildren(window, [transport])
    builder.setAttribute(transport, kAXRoleAttribute as String, kAXGroupRole as String)
    builder.setAttribute(transport, kAXIdentifierAttribute as String, "Transport")
    builder.setChildren(transport, [play, cycle, tempoText, positionText, timeText, tempoField])

    builder.setAttribute(play, kAXRoleAttribute as String, kAXButtonRole as String)
    builder.setAttribute(play, kAXDescriptionAttribute as String, "Play")
    builder.setAttribute(play, kAXValueAttribute as String, 1)

    builder.setAttribute(cycle, kAXRoleAttribute as String, kAXButtonRole as String)
    builder.setAttribute(cycle, kAXDescriptionAttribute as String, "Cycle")
    builder.setAttribute(cycle, kAXValueAttribute as String, 0)

    builder.setAttribute(tempoText, kAXRoleAttribute as String, kAXStaticTextRole as String)
    builder.setAttribute(tempoText, kAXDescriptionAttribute as String, "Tempo")
    builder.setAttribute(tempoText, kAXValueAttribute as String, "128.5 BPM")

    builder.setAttribute(positionText, kAXRoleAttribute as String, kAXStaticTextRole as String)
    builder.setAttribute(positionText, kAXDescriptionAttribute as String, "Position")
    builder.setAttribute(positionText, kAXValueAttribute as String, "9.1.1.1")

    builder.setAttribute(timeText, kAXRoleAttribute as String, kAXStaticTextRole as String)
    builder.setAttribute(timeText, kAXDescriptionAttribute as String, "Time")
    builder.setAttribute(timeText, kAXValueAttribute as String, "00:01:02.003")

    // v3.0.2+: tempo is an AXSlider ("템포" / "Tempo"), not a text field.
    builder.setAttribute(tempoField, kAXRoleAttribute as String, kAXSliderRole as String)
    builder.setAttribute(tempoField, kAXDescriptionAttribute as String, "템포")
    builder.setAttribute(tempoField, kAXValueAttribute as String, NSNumber(value: 120.0))

    let channel = makeAXBackedAccessibilityChannel(builder: builder, app: app)

    let transportResult = await channel.execute(operation: "transport.get_state", params: [:])
    #expect(transportResult.isSuccess)
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601
    let transportState = try decoder.decode(TransportState.self, from: Data(transportResult.message.utf8))
    #expect(transportState.isPlaying)
    // Tempo field (AXTextField, "120.0") is now included alongside static text ("128.5 BPM");
    // the text field value overrides because it appears later in the combined list.
    #expect(transportState.tempo == 120.0)
    #expect(transportState.position == "9.1.1.1")

    let toggleResult = await channel.execute(operation: "transport.toggle_cycle", params: [:])
    #expect(toggleResult.isSuccess)
    #expect(builder.actionCalls.contains { $0.elementID == builder.elementID(cycle) && $0.action == kAXPressAction as String })

    let cycleMissing = await channel.execute(operation: "transport.set_cycle_range", params: [:])
    #expect(!cycleMissing.isSuccess)
    #expect(cycleMissing.message.contains("\"error\":\"invalid_params\""))

    let cycleUnsupported = await channel.execute(
        operation: "transport.set_cycle_range",
        params: ["start": "1.1.1.1", "end": "9.1.1.1"]
    )
    // With the fake AX tree (no transport bar cycle fields) and osascript
    // fallback unavailable in unit tests, the handler must fail closed with a
    // specific structured envelope rather than a free-form string.
    #expect(!cycleUnsupported.isSuccess)
    #expect(cycleUnsupported.message.contains("\"error\":\"not_implemented\""))
    #expect(cycleUnsupported.message.contains("\"requested\""))
    #expect(cycleUnsupported.message.contains("\"observed\""))
    #expect(cycleUnsupported.message.contains("\"scanned_landmarks\""))
}

@Test func testAccessibilityChannelTransportStatePrefersLiveControlBarOverStaleTransportGroup() async throws {
    let builder = FakeAXRuntimeBuilder()
    let app = builder.element(110)
    let window = builder.element(111)
    let staleTransport = builder.element(112)
    let staleCycle = builder.element(113)
    let controlBar = builder.element(114)
    let liveCycle = builder.element(115)
    let liveMetronome = builder.element(116)
    let tempoSlider = builder.element(117)
    let staleCycleDuplicate = builder.element(118)
    let livePlay = builder.element(119), liveRecord = builder.element(120)

    builder.setAttribute(app, kAXMainWindowAttribute as String, window)
    builder.setChildren(window, [staleTransport, controlBar])

    builder.setAttribute(staleTransport, kAXRoleAttribute as String, kAXGroupRole as String)
    builder.setAttribute(staleTransport, kAXIdentifierAttribute as String, "Transport")
    builder.setChildren(staleTransport, [staleCycle])
    builder.setAttribute(staleCycle, kAXRoleAttribute as String, kAXButtonRole as String)
    builder.setAttribute(staleCycle, kAXDescriptionAttribute as String, "Cycle")
    builder.setAttribute(staleCycle, kAXValueAttribute as String, NSNumber(value: false))

    builder.setAttribute(controlBar, kAXRoleAttribute as String, kAXGroupRole as String)
    builder.setAttribute(controlBar, kAXDescriptionAttribute as String, "Control Bar")
    builder.setChildren(controlBar, [liveCycle, liveMetronome, tempoSlider, staleCycleDuplicate,
                                     livePlay, liveRecord])
    for (box, label) in [(livePlay, "Play"), (liveRecord, "Record")] {
        builder.setAttribute(box, kAXRoleAttribute as String, kAXCheckBoxRole as String)
        builder.setAttribute(box, kAXTitleAttribute as String, label)
        builder.setAttribute(box, kAXValueAttribute as String, NSNumber(value: false))
    }
    builder.setAttribute(liveCycle, kAXRoleAttribute as String, kAXCheckBoxRole as String)
    builder.setAttribute(liveCycle, kAXTitleAttribute as String, "Cycle")
    builder.setAttribute(liveCycle, kAXValueAttribute as String, NSNumber(value: true))
    builder.setAttribute(liveMetronome, kAXRoleAttribute as String, kAXCheckBoxRole as String)
    builder.setAttribute(liveMetronome, kAXTitleAttribute as String, "Metronome")
    builder.setAttribute(liveMetronome, kAXValueAttribute as String, NSNumber(value: true))
    builder.setAttribute(tempoSlider, kAXRoleAttribute as String, kAXSliderRole as String)
    builder.setAttribute(tempoSlider, kAXDescriptionAttribute as String, "Tempo")
    builder.setAttribute(tempoSlider, kAXValueAttribute as String, NSNumber(value: 127.0))
    builder.setAttribute(staleCycleDuplicate, kAXRoleAttribute as String, kAXCheckBoxRole as String)
    builder.setAttribute(staleCycleDuplicate, kAXDescriptionAttribute as String, "Cycle")
    builder.setAttribute(staleCycleDuplicate, kAXValueAttribute as String, NSNumber(value: false))

    let channel = makeAXBackedAccessibilityChannel(builder: builder, app: app)

    let result = await channel.execute(operation: "transport.get_state", params: [:])

    #expect(result.isSuccess)
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601
    let state = try decoder.decode(TransportState.self, from: Data(result.message.utf8))
    #expect(state.isCycleEnabled)
    let metronomeEnabled = try #require(state.isMetronomeEnabled)
    #expect(metronomeEnabled)
    #expect(state.tempo == 127.0)
}

@Test func issue1058MetronomeReadDistinguishesAbsentUnreadableAndObservedValues() async throws {
    for (hasCheckbox, value, expected) in [
        (false, nil, nil),
        (true, nil, nil),
        (true, NSNumber(value: false), false),
        (true, NSNumber(value: true), true),
    ] as [(Bool, NSNumber?, Bool?)] {
        let builder = FakeAXRuntimeBuilder()
        let app = builder.element(10_580)
        let window = builder.element(10_581)
        let controlBar = builder.element(10_582)
        let checkbox = builder.element(10_583)
        let play = builder.element(10_584)
        let record = builder.element(10_585)
        builder.setAttribute(app, kAXMainWindowAttribute as String, window)
        builder.setChildren(window, [controlBar])
        builder.setAttribute(controlBar, kAXRoleAttribute as String, kAXGroupRole as String)
        builder.setAttribute(controlBar, kAXDescriptionAttribute as String, "Control Bar")
        builder.setChildren(controlBar, [play, record] + (hasCheckbox ? [checkbox] : []))
        for (control, title) in [(play, "Play"), (record, "Record")] {
            builder.setAttribute(control, kAXRoleAttribute as String, kAXCheckBoxRole as String)
            builder.setAttribute(control, kAXTitleAttribute as String, title)
            builder.setAttribute(control, kAXValueAttribute as String, NSNumber(value: false))
        }
        if hasCheckbox {
            builder.setAttribute(checkbox, kAXRoleAttribute as String, kAXCheckBoxRole as String)
            builder.setAttribute(checkbox, kAXTitleAttribute as String, "Metronome")
            if let value {
                builder.setAttribute(checkbox, kAXValueAttribute as String, value)
            }
        }

        let channel = makeAXBackedAccessibilityChannel(builder: builder, app: app)
        let result = await channel.execute(operation: "transport.get_state", params: [:])
        #expect(result.isSuccess)
        let body = decodeAccessibilityJSON(result.message)
        if let expected {
            let observed = try #require(body["isMetronomeEnabled"] as? Bool)
            if expected {
                #expect(observed)
            } else {
                #expect(!observed)
            }
        } else {
            #expect(!body.keys.contains("isMetronomeEnabled"))
        }

        let router = ChannelRouter()
        await router.register(channel)
        let resource = try await ResourceHandlers.read(
            uri: "logic://transport/state", cache: StateCache(), router: router
        )
        let text = try #require(resource.contents.first?.text)
        let envelope = try #require(JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
        let data = try #require(envelope["data"] as? [String: Any])
        let state = try #require(data["state"] as? [String: Any])
        if let expected {
            let observed = try #require(state["isMetronomeEnabled"] as? Bool)
            if expected {
                #expect(observed)
            } else {
                #expect(!observed)
            }
        } else {
            #expect(!state.keys.contains("isMetronomeEnabled"))
        }
    }
}

@Test func testAccessibilityChannelControlBarToggleUsesAXPressAndPostsNoMouseEvents() async throws {
    // ADR-001 coordinate ban: control-bar toggles are actuated by AXPress only.
    // Even with a fully wired mouse runtime available, a clear-win toggle must
    // post ZERO mouse events (the element-derived mouse-click rung was removed)
    // and still verify its read-back via the AX path.
    let builder = FakeAXRuntimeBuilder()
    let app = builder.element(120)
    let window = builder.element(121)
    let controlBar = builder.element(122)
    let cycle = builder.element(123)

    builder.setAttribute(app, kAXMainWindowAttribute as String, window)
    builder.setChildren(window, [controlBar])
    builder.setAttribute(controlBar, kAXRoleAttribute as String, kAXGroupRole as String)
    builder.setAttribute(controlBar, kAXDescriptionAttribute as String, "Control Bar")
    builder.setChildren(controlBar, [cycle])

    builder.setAttribute(cycle, kAXRoleAttribute as String, kAXCheckBoxRole as String)
    builder.setAttribute(cycle, kAXTitleAttribute as String, "Cycle")
    builder.setAttribute(cycle, kAXValueAttribute as String, NSNumber(value: false))
    // Position/size ARE present: a re-introduced mouse-click rung would fire
    // here, so `mouse.mouseEvents.isEmpty` is a real regression guard.
    builder.setAttribute(cycle, kAXPositionAttribute as String, axPoint(100, 200))
    builder.setAttribute(cycle, kAXSizeAttribute as String, axSize(24, 18))

    // Real Logic control-bar checkboxes flip on AXPress (unlike track-header M/S/R).
    let logicRuntime = builder.makeLogicRuntime(
        appElement: app,
        setAttributeHandler: nil,
        performActionHandler: { element, action in
            if element == cycle && action == kAXPressAction as String {
                builder.setAttribute(cycle, kAXValueAttribute as String, NSNumber(value: true))
                return true
            }
            return true
        }
    )
    let mouse = ControlBarMouseRecorder()
    let channel = makeAXBackedAccessibilityChannel(
        builder: builder,
        app: app,
        logicRuntime: logicRuntime,
        controlBarMouseRuntime: mouse.runtime()
    )

    let result = await channel.execute(operation: "transport.toggle_cycle", params: [:])
    let object = decodeAccessibilityJSON(result.message)

    #expect(result.isSuccess)
    #expect(try #require(object["verified"] as? Bool))
    // The successful strategy was AXPress (not "mouse-click"), and the checkbox
    // actually flipped — together proving the AX path actuated the control.
    #expect(try #require(object["action"] as? String) == "axpress")
    #expect(try #require(builder.attributeValue(cycle, kAXValueAttribute as String) as? NSNumber).boolValue)
    // Load-bearing (ADR-001): the coordinate rung is gone — zero mouse events,
    // even though a live mouse runtime and a clickable frame were available.
    #expect(mouse.mouseEvents.isEmpty)
}

@Test func testAccessibilityChannelCountInToggleUsesAXPressAndPostsNoMouseEvents() async throws {
    // ADR-001: Count-In is actuated by AXPress (native toggle, #255). Its route is
    // [.accessibility, .midiKeyCommands, .cgEvent] — midiKeyCommands carries CC99
    // as a fallback; only the cgEvent channel lacks a key mapping. This proves the
    // AX path carries the toggle with ZERO mouse events even when a live mouse
    // runtime and a clickable frame are present.
    let builder = FakeAXRuntimeBuilder()
    let app = builder.element(150)
    let window = builder.element(151)
    let controlBar = builder.element(152)
    let countIn = builder.element(153)

    builder.setAttribute(app, kAXMainWindowAttribute as String, window)
    builder.setChildren(window, [controlBar])
    builder.setAttribute(controlBar, kAXRoleAttribute as String, kAXGroupRole as String)
    builder.setAttribute(controlBar, kAXDescriptionAttribute as String, "Control Bar")
    builder.setChildren(controlBar, [countIn])

    builder.setAttribute(countIn, kAXRoleAttribute as String, kAXCheckBoxRole as String)
    builder.setAttribute(countIn, kAXTitleAttribute as String, "Count In")
    builder.setAttribute(countIn, kAXValueAttribute as String, NSNumber(value: false))
    builder.setAttribute(countIn, kAXPositionAttribute as String, axPoint(140, 200))
    builder.setAttribute(countIn, kAXSizeAttribute as String, axSize(24, 18))

    let logicRuntime = builder.makeLogicRuntime(
        appElement: app,
        setAttributeHandler: nil,
        performActionHandler: { element, action in
            if element == countIn && action == kAXPressAction as String {
                builder.setAttribute(countIn, kAXValueAttribute as String, NSNumber(value: true))
                return true
            }
            return true
        }
    )
    let mouse = ControlBarMouseRecorder()
    let channel = makeAXBackedAccessibilityChannel(
        builder: builder,
        app: app,
        logicRuntime: logicRuntime,
        controlBarMouseRuntime: mouse.runtime()
    )

    let result = await channel.execute(operation: "transport.toggle_count_in", params: [:])
    let object = decodeAccessibilityJSON(result.message)

    #expect(result.isSuccess)
    #expect(try #require(object["verified"] as? Bool))
    #expect(try #require(object["action"] as? String) == "axpress")
    #expect(try #require(builder.attributeValue(countIn, kAXValueAttribute as String) as? NSNumber).boolValue)
    // Load-bearing (ADR-001): no coordinate rung remains for Count-In.
    #expect(mouse.mouseEvents.isEmpty)
}

@Test func testAccessibilityChannelControlBarToggleReturnsHonestStateBWhenValueUnreadable() async throws {
    // ADR-001 + honesty edge case: a control-bar checkbox that exposes NO readable
    // value but accepts AXPress is reported as State B readback_unavailable (never
    // a fabricated State A), and still posts ZERO mouse events.
    let builder = FakeAXRuntimeBuilder()
    let app = builder.element(160)
    let window = builder.element(161)
    let controlBar = builder.element(162)
    let cycle = builder.element(163)

    builder.setAttribute(app, kAXMainWindowAttribute as String, window)
    builder.setChildren(window, [controlBar])
    builder.setAttribute(controlBar, kAXRoleAttribute as String, kAXGroupRole as String)
    builder.setAttribute(controlBar, kAXDescriptionAttribute as String, "Control Bar")
    builder.setChildren(controlBar, [cycle])

    builder.setAttribute(cycle, kAXRoleAttribute as String, kAXCheckBoxRole as String)
    builder.setAttribute(cycle, kAXTitleAttribute as String, "Cycle")
    // Deliberately NO kAXValueAttribute → controlBarCheckboxValue == nil.
    builder.setAttribute(cycle, kAXPositionAttribute as String, axPoint(100, 200))
    builder.setAttribute(cycle, kAXSizeAttribute as String, axSize(24, 18))

    let logicRuntime = builder.makeLogicRuntime(
        appElement: app,
        setAttributeHandler: nil,
        performActionHandler: { element, action in
            element == cycle && action == kAXPressAction as String
        }
    )
    let mouse = ControlBarMouseRecorder()
    let channel = makeAXBackedAccessibilityChannel(
        builder: builder, app: app, logicRuntime: logicRuntime, controlBarMouseRuntime: mouse.runtime()
    )

    let result = await channel.execute(operation: "transport.toggle_cycle", params: [:])
    let object = decodeAccessibilityJSON(result.message)

    #expect(result.isSuccess)   // State B is success:true, verified:false
    #expect(try #require(object["state"] as? String) == "B")
    #expect(try #require(object["reason"] as? String) == "readback_unavailable")
    #expect(try #require(object["action"] as? String) == "axpress")
    // Load-bearing (ADR-001): no coordinate rung even on the unverifiable path.
    #expect(mouse.mouseEvents.isEmpty)
}

@Test func testAccessibilityChannelControlBarToggleFailsClosedWhenAllAXActionsRejected() async throws {
    // ADR-001 CORE guarantee: with the coordinate rung gone, a checkbox whose
    // value is unreadable AND which rejects EVERY AX action fails CLOSED (State C
    // ax_write_failed). It must never silently "succeed" via a mouse click, and
    // must post ZERO mouse events even though a clickable frame + mouse runtime
    // are both present.
    let builder = FakeAXRuntimeBuilder()
    let app = builder.element(170)
    let window = builder.element(171)
    let controlBar = builder.element(172)
    let cycle = builder.element(173)

    builder.setAttribute(app, kAXMainWindowAttribute as String, window)
    builder.setChildren(window, [controlBar])
    builder.setAttribute(controlBar, kAXRoleAttribute as String, kAXGroupRole as String)
    builder.setAttribute(controlBar, kAXDescriptionAttribute as String, "Control Bar")
    builder.setChildren(controlBar, [cycle])

    builder.setAttribute(cycle, kAXRoleAttribute as String, kAXCheckBoxRole as String)
    builder.setAttribute(cycle, kAXTitleAttribute as String, "Cycle")
    // Clickable frame present (a re-introduced mouse rung would fire); no value.
    builder.setAttribute(cycle, kAXPositionAttribute as String, axPoint(100, 200))
    builder.setAttribute(cycle, kAXSizeAttribute as String, axSize(24, 18))

    let logicRuntime = builder.makeLogicRuntime(
        appElement: app,
        setAttributeHandler: nil,
        performActionHandler: { _, _ in false }   // every AX action rejected
    )
    let mouse = ControlBarMouseRecorder()
    let channel = makeAXBackedAccessibilityChannel(
        builder: builder, app: app, logicRuntime: logicRuntime, controlBarMouseRuntime: mouse.runtime()
    )

    let result = await channel.execute(operation: "transport.toggle_cycle", params: [:])
    let object = decodeAccessibilityJSON(result.message)

    #expect(!result.isSuccess)
    #expect(try #require(object["state"] as? String) == "C")
    #expect(try #require(object["error"] as? String) == "ax_write_failed")
    // Load-bearing (ADR-001): fail-closed, never a silent coordinate "success".
    #expect(mouse.mouseEvents.isEmpty)
}

@Test func testAccessibilityChannelTrackSelectFailsClosedWhenEveryAXStepRejected() async throws {
    // ADR-001: track.select's Step-5 coordinate click is gone. When the header's
    // parent group is not AXSelectedChildren-writable AND Steps 2-4 (AXSelected /
    // AXPress) all report rejection, selectTrackViaAX fails. An AX write can still
    // take effect before reporting failure, so the refusal must terminate routing
    // rather than let the MCU channel issue a second selection.
    // The header carries a real frame so a re-introduced Step-5 would actuate it.
    let builder = FakeAXRuntimeBuilder()
    let app = builder.element(620)
    let window = builder.element(621)
    let trackList = builder.element(622)
    let header = builder.element(623)

    builder.setAttribute(app, kAXMainWindowAttribute as String, window)
    builder.setChildren(window, [trackList])
    // #1600: track.select reads Logic's focus first and refuses when an editor cannot be ruled out.
    builder.setAttribute(app, kAXFocusedUIElementAttribute as String, trackList)
    builder.setAttribute(trackList, kAXRoleAttribute as String, kAXListRole as String)
    builder.setAttribute(trackList, kAXIdentifierAttribute as String, "Track Headers")
    builder.setChildren(trackList, [header])
    builder.setAttribute(header, kAXRoleAttribute as String, kAXLayoutItemRole as String)
    builder.setAttribute(header, kAXTitleAttribute as String, "Track 1")
    builder.setAttribute(header, kAXPositionAttribute as String, axPoint(10, 100))
    builder.setAttribute(header, kAXSizeAttribute as String, axSize(180, 40))

    // The primary setter lands the selection but reports failure. Every later AX
    // setter/action also reports rejection.
    let logicRuntime = builder.makeLogicRuntime(
        appElement: app,
        setAttributeHandler: { element, attribute, _ in
            if element == trackList,
               attribute == (kAXSelectedChildrenAttribute as String) {
                builder.setAttribute(trackList, attribute, [header])
                builder.setAttribute(header, kAXSelectedAttribute as String, true)
            }
            return false
        },
        performActionHandler: { _, _ in false }
    )
    let channel = makeAXBackedAccessibilityChannel(builder: builder, app: app, logicRuntime: logicRuntime)

    let result = await channel.execute(operation: "track.select", params: ["index": "0"])
    let object = decodeAccessibilityJSON(result.message)

    #expect(!result.isSuccess)
    #expect(try #require(object["state"] as? String) == "C")
    #expect(try #require(object["error"] as? String) == "ax_write_failed")
    let hint = try #require(object["hint"] as? String)
    #expect(hint.contains("whether selection landed is unknown"))
    #expect(hint.contains("later channel fallback is blocked"))
    #expect(try #require(builder.attributeValue(header, kAXSelectedAttribute as String) as? Bool))
    #expect(try #require(object["write_attempted"] as? Bool))
    #expect(try #require(object["fallback_unsafe"] as? Bool))
    #expect(!(try #require(object["safe_to_retry"] as? Bool)))
    #expect(try #require(object["terminal"] as? Bool))
    #expect(try #require(object["terminal_scope"] as? String) == "mcp_request_only")
    #expect(!(try #require(object["human_intervention_required"] as? Bool)))
    #expect(try #require(object["human_intervention_requests"] as? Int) == 0)
    #expect(try #require(object["human_dependent_transitions"] as? Int) == 0)
    #expect(HonestContract.isFallbackUnsafeStateC(result.message))
}

@Test func testAccessibilityChannelTrackSelectPreservesPrewriteFailureSemantics() async throws {
    final class TrackRowSequence: @unchecked Sendable {
        private let lock = NSLock()
        private let list: AXUIElement
        private let header: AXUIElement
        private var reads = 0

        init(list: AXUIElement, header: AXUIElement) {
            self.list = list
            self.header = header
        }

        func children(of element: AXUIElement) -> [AXUIElement]? {
            guard CFEqual(element, list) else { return nil }
            return lock.withLock {
                reads += 1
                return reads == 1 ? [header] : []
            }
        }
    }

    let builder = FakeAXRuntimeBuilder()
    let app = builder.element(624)
    let window = builder.element(625)
    let trackList = builder.element(626)
    let header = builder.element(627)

    builder.setAttribute(app, kAXMainWindowAttribute as String, window)
    builder.setChildren(window, [trackList])
    // #1600: track.select reads Logic's focus first and refuses when an editor cannot be ruled out.
    builder.setAttribute(app, kAXFocusedUIElementAttribute as String, trackList)
    builder.setAttribute(trackList, kAXRoleAttribute as String, kAXListRole as String)
    builder.setAttribute(trackList, kAXIdentifierAttribute as String, "Track Headers")
    builder.setChildren(trackList, [header])
    builder.setAttribute(header, kAXRoleAttribute as String, kAXLayoutItemRole as String)
    let rows = TrackRowSequence(list: trackList, header: header)
    let logicRuntime = builder.makeLogicRuntime(
        appElement: app,
        childrenHandler: { rows.children(of: $0) },
        setAttributeHandler: nil,
        performActionHandler: nil
    )
    let channel = makeAXBackedAccessibilityChannel(builder: builder, app: app, logicRuntime: logicRuntime)

    let result = await channel.execute(operation: "track.select", params: ["index": "0"])
    let object = decodeAccessibilityJSON(result.message)

    #expect(!result.isSuccess)
    #expect(try #require(object["state"] as? String) == "C")
    #expect(try #require(object["error"] as? String) == "ax_write_failed")
    #expect(object["write_attempted"] == nil)
    #expect(object["fallback_unsafe"] == nil)
    #expect(object["safe_to_retry"] == nil)
    #expect(object["terminal"] == nil)
    #expect(object["terminal_scope"] == nil)
    #expect(builder.setCalls.isEmpty)
    #expect(builder.actionCalls.isEmpty)
}

@Test func testAccessibilityChannelControlBarToggleDoesNotTrustNoopAXPress() async {
    let builder = FakeAXRuntimeBuilder()
    let app = builder.element(130)
    let window = builder.element(131)
    let controlBar = builder.element(132)
    let cycle = builder.element(133)

    builder.setAttribute(app, kAXMainWindowAttribute as String, window)
    builder.setChildren(window, [controlBar])
    builder.setAttribute(controlBar, kAXRoleAttribute as String, kAXGroupRole as String)
    builder.setAttribute(controlBar, kAXDescriptionAttribute as String, "Control Bar")
    builder.setChildren(controlBar, [cycle])

    builder.setAttribute(cycle, kAXRoleAttribute as String, kAXCheckBoxRole as String)
    builder.setAttribute(cycle, kAXTitleAttribute as String, "Cycle")
    builder.setAttribute(cycle, kAXValueAttribute as String, NSNumber(value: false))

    let channel = makeAXBackedAccessibilityChannel(builder: builder, app: app)

    let result = await channel.execute(operation: "transport.toggle_cycle", params: [:])
    let object = decodeAccessibilityJSON(result.message)

    #expect(!result.isSuccess)
    #expect(object["error"] as? String == "readback_mismatch")
    #expect(builder.actionCalls.contains { $0.elementID == builder.elementID(cycle) && $0.action == kAXPressAction as String })
    #expect(!(((builder.attributeValue(cycle, kAXValueAttribute as String) as? NSNumber)?.boolValue)!))
}

@Test func testAccessibilityChannelControlBarToggleAcceptsAXPressOnlyAfterReadbackChanges() async {
    let builder = FakeAXRuntimeBuilder()
    let app = builder.element(140)
    let window = builder.element(141)
    let controlBar = builder.element(142)
    let cycle = builder.element(143)

    builder.setAttribute(app, kAXMainWindowAttribute as String, window)
    builder.setChildren(window, [controlBar])
    builder.setAttribute(controlBar, kAXRoleAttribute as String, kAXGroupRole as String)
    builder.setAttribute(controlBar, kAXDescriptionAttribute as String, "Control Bar")
    builder.setChildren(controlBar, [cycle])

    builder.setAttribute(cycle, kAXRoleAttribute as String, kAXCheckBoxRole as String)
    builder.setAttribute(cycle, kAXTitleAttribute as String, "Cycle")
    builder.setAttribute(cycle, kAXValueAttribute as String, NSNumber(value: false))

    let logicRuntime = builder.makeLogicRuntime(
        appElement: app,
        setAttributeHandler: nil,
        performActionHandler: { element, action in
            if element == cycle && action == kAXPressAction as String {
                builder.setAttribute(cycle, kAXValueAttribute as String, NSNumber(value: true))
                return true
            }
            return true
        }
    )
    let channel = makeAXBackedAccessibilityChannel(
        builder: builder,
        app: app,
        logicRuntime: logicRuntime
    )

    let result = await channel.execute(operation: "transport.toggle_cycle", params: [:])
    let object = decodeAccessibilityJSON(result.message)

    #expect(result.isSuccess)
    #expect((object["verified"] as? Bool)!)
    #expect(object["action"] as? String == "axpress")
    #expect(((builder.attributeValue(cycle, kAXValueAttribute as String) as? NSNumber)?.boolValue)!)
}

@Test func toggle_autopunch_returns_stateA_on_verified_button_toggle() async throws {
    let builder = FakeAXRuntimeBuilder()
    let app = builder.element(1_010)
    let window = builder.element(1_011)
    let controlBar = builder.element(1_012)
    let autopunch = builder.element(1_013)

    builder.setAttribute(app, kAXMainWindowAttribute as String, window)
    builder.setChildren(window, [controlBar])
    builder.setAttribute(controlBar, kAXRoleAttribute as String, kAXGroupRole as String)
    builder.setAttribute(controlBar, kAXDescriptionAttribute as String, "Control Bar")
    builder.setChildren(controlBar, [autopunch])
    builder.setAttribute(autopunch, kAXRoleAttribute as String, kAXCheckBoxRole as String)
    builder.setAttribute(autopunch, kAXTitleAttribute as String, "Autopunch")
    builder.setAttribute(autopunch, kAXValueAttribute as String, NSNumber(value: false))

    let logicRuntime = builder.makeLogicRuntime(
        appElement: app,
        setAttributeHandler: nil,
        performActionHandler: { element, action in
            if element == autopunch && action == kAXPressAction as String {
                builder.setAttribute(autopunch, kAXValueAttribute as String, NSNumber(value: true))
                return true
            }
            return true
        }
    )
    let channel = makeAXBackedAccessibilityChannel(builder: builder, app: app, logicRuntime: logicRuntime)

    let result = await channel.execute(operation: "transport.toggle_autopunch", params: [:])
    let object = decodeAccessibilityJSON(result.message)

    #expect(result.isSuccess)
    #expect(try #require(object["success"] as? Bool))
    #expect(try #require(object["verified"] as? Bool))
    #expect(try #require(object["state"] as? String) == "A")
    #expect(try #require(object["button"] as? String) == "Autopunch")
    #expect(try #require(object["observed"] as? Bool))
    let v1 = try #require(object["previous"] as? Bool)
    #expect(!v1)
    #expect(try #require(object["action"] as? String) == "axpress")
}

@Test func toggle_autopunch_returns_stateB_when_state_readback_unavailable() async throws {
    let builder = FakeAXRuntimeBuilder()
    let app = builder.element(1_020)
    let window = builder.element(1_021)
    let controlBar = builder.element(1_022)
    let autopunch = builder.element(1_023)

    builder.setAttribute(app, kAXMainWindowAttribute as String, window)
    builder.setChildren(window, [controlBar])
    builder.setAttribute(controlBar, kAXRoleAttribute as String, kAXGroupRole as String)
    builder.setAttribute(controlBar, kAXDescriptionAttribute as String, "Control Bar")
    builder.setChildren(controlBar, [autopunch])
    builder.setAttribute(autopunch, kAXRoleAttribute as String, kAXCheckBoxRole as String)
    builder.setAttribute(autopunch, kAXDescriptionAttribute as String, "Autopunch")
    builder.setAttribute(autopunch, kAXValueAttribute as String, NSNumber(value: 0))
    let runtime = builder.makeLogicRuntime(appElement: app, setAttributeHandler: nil, performActionHandler: { element, action in
        guard CFEqual(element, autopunch), action == kAXPressAction as String else { return false }
        builder.removeAttribute(autopunch, kAXValueAttribute as String)
        return true
    })
    let channel = makeAXBackedAccessibilityChannel(builder: builder, app: app, logicRuntime: runtime)

    let result = await channel.execute(operation: "transport.toggle_autopunch", params: [:])
    let object = decodeAccessibilityJSON(result.message)

    #expect(result.isSuccess)
    #expect(try #require(object["success"] as? Bool))
    let v1 = try #require(object["verified"] as? Bool)
    #expect(!v1)
    #expect(try #require(object["state"] as? String) == "B")
    #expect(try #require(object["reason"] as? String) == "readback_unavailable")
    #expect(try #require(object["button"] as? String) == "Autopunch")
}

@Test func toggle_autopunch_returns_stateC_when_button_not_found() async throws {
    let builder = FakeAXRuntimeBuilder()
    let app = builder.element(1_030)
    let window = builder.element(1_031)
    let controlBar = builder.element(1_032)
    let cycle = builder.element(1_033)

    builder.setAttribute(app, kAXMainWindowAttribute as String, window)
    builder.setChildren(window, [controlBar])
    builder.setAttribute(controlBar, kAXRoleAttribute as String, kAXGroupRole as String)
    builder.setAttribute(controlBar, kAXDescriptionAttribute as String, "Control Bar")
    builder.setChildren(controlBar, [cycle])
    builder.setAttribute(cycle, kAXRoleAttribute as String, kAXCheckBoxRole as String)
    builder.setAttribute(cycle, kAXTitleAttribute as String, "Cycle")
    builder.setAttribute(cycle, kAXValueAttribute as String, NSNumber(value: false))

    let channel = makeAXBackedAccessibilityChannel(builder: builder, app: app)

    let result = await channel.execute(operation: "transport.toggle_autopunch", params: [:])
    let object = decodeAccessibilityJSON(result.message)

    #expect(!result.isSuccess)
    let v1 = try #require(object["success"] as? Bool)
    #expect(!v1)
    #expect(try #require(object["state"] as? String) == "C")
    #expect(try #require(object["error"] as? String) == "element_not_found")
    let terminal = try #require(object["terminal"] as? Bool)
    let humanRequired = try #require(object["human_intervention_required"] as? Bool)
    let writeAttempted = try #require(object["write_attempted"] as? Bool)
    #expect(terminal)
    #expect(object["terminal_scope"] as? String == "mcp_request_only")
    #expect(!humanRequired)
    #expect(object["human_intervention_requests"] as? Int == 0)
    #expect(object["human_dependent_transitions"] as? Int == 0)
    #expect(!(try #require(object["safe_to_retry"] as? Bool)))
    #expect(!writeAttempted)
    let hint = try #require(object["hint"] as? String)
    #expect(hint.contains("Control Bar"))
    #expect(hint.contains("Autopunch"))
    #expect(hint.localizedCaseInsensitiveContains("terminated"))
    #expect(!hint.localizedCaseInsensitiveContains("customize"))
    #expect(!hint.localizedCaseInsensitiveContains("retry"))
    #expect(object["recovery_hint"] == nil)
}

@Test func testAccessibilityChannelAXBackedTransportErrorPaths() async throws {
    let builder = FakeAXRuntimeBuilder()
    let app = builder.element(150)
    let window = builder.element(151)
    builder.setAttribute(app, kAXMainWindowAttribute as String, window)

    let missingTransportChannel = makeAXBackedAccessibilityChannel(
        builder: builder,
        app: app
    )
    let missingTransport = await missingTransportChannel.execute(operation: "transport.get_state", params: [:])
    #expect(!missingTransport.isSuccess)
    #expect(missingTransport.message.contains("Cannot locate transport bar"))

    let transport = builder.element(152)
    builder.setChildren(window, [transport])
    builder.setAttribute(transport, kAXRoleAttribute as String, kAXGroupRole as String)
    builder.setAttribute(transport, kAXIdentifierAttribute as String, "Transport")

    let missingButton = await missingTransportChannel.execute(operation: "transport.toggle_metronome", params: [:])
    #expect(!missingButton.isSuccess)
    #expect(missingButton.message.contains("\"error\":\"element_not_found\""))
    #expect(missingButton.message.contains("transport button 'Metronome' not located"))
    let missingButtonObject = try #require(sharedJSONObject(missingButton.message))
    #expect(try #require(missingButtonObject["terminal"] as? Bool))
    #expect(missingButtonObject["terminal_scope"] as? String == "mcp_request_only")
    #expect(!(try #require(missingButtonObject["human_intervention_required"] as? Bool)))
    #expect(!(try #require(missingButtonObject["write_attempted"] as? Bool)))
    #expect(!(try #require(missingButtonObject["safe_to_retry"] as? Bool)))
    #expect(missingButtonObject["human_intervention_requests"] as? Int == 0)
    #expect(missingButtonObject["human_dependent_transitions"] as? Int == 0)
    #expect(try #require(missingButtonObject["automatic_transport_lookup_exhausted"] as? Bool))
    #expect(missingButtonObject["recovery_hint"] == nil)
    let missingButtonHint = try #require(missingButtonObject["hint"] as? String)
    #expect(missingButtonHint.localizedCaseInsensitiveContains("terminated"))
    #expect(!missingButtonHint.localizedCaseInsensitiveContains("bring"))
    #expect(!missingButtonHint.localizedCaseInsensitiveContains("dismiss"))

    let invalidTempo = await missingTransportChannel.execute(operation: "transport.set_tempo", params: [:])
    #expect(!invalidTempo.isSuccess)
    #expect(invalidTempo.message.contains("\"error\":\"invalid_params\""))
    #expect(invalidTempo.message.contains("requires 'tempo' or 'bpm'"))

    let missingTempoField = await missingTransportChannel.execute(operation: "transport.set_tempo", params: ["tempo": "126"])
    #expect(!missingTempoField.isSuccess)
    #expect(missingTempoField.message.contains("\"error\":\"element_not_found\""))
    #expect(missingTempoField.message.contains("automatic tempo lookup terminated"))
    let missingTempoObject = try #require(sharedJSONObject(missingTempoField.message))
    #expect(try #require(missingTempoObject["terminal"] as? Bool))
    #expect(!(try #require(missingTempoObject["human_intervention_required"] as? Bool)))
    #expect(try #require(missingTempoObject["automatic_tempo_lookup_exhausted"] as? Bool))

    let metronome = builder.element(153)
    builder.setChildren(transport, [metronome])
    builder.setAttribute(metronome, kAXRoleAttribute as String, kAXButtonRole as String)
    builder.setAttribute(metronome, kAXDescriptionAttribute as String, "Metronome")

    let failingRuntime = builder.makeLogicRuntime(
        appElement: app,
        setAttributeHandler: nil,
        performActionHandler: { element, action in
            element != metronome && action == kAXPressAction as String
        }
    )
    let failingChannel = makeAXBackedAccessibilityChannel(builder: builder, app: app, logicRuntime: failingRuntime)
    let pressFailure = await failingChannel.execute(operation: "transport.toggle_metronome", params: [:])
    #expect(!pressFailure.isSuccess)
    #expect(pressFailure.message.contains("\"error\":\"ax_write_failed\""))
    #expect(pressFailure.message.contains("AXPress was attempted on transport button 'Metronome'"))
    #expect(HonestContract.isFallbackUnsafeStateC(pressFailure.message))
    let pressFailureObject = try #require(sharedJSONObject(pressFailure.message))
    #expect(try #require(pressFailureObject["terminal"] as? Bool))
    #expect(try #require(pressFailureObject["write_attempted"] as? Bool))
    #expect(try #require(pressFailureObject["fallback_unsafe"] as? Bool))
    #expect(!(try #require(pressFailureObject["safe_to_retry"] as? Bool)))
    #expect(pressFailureObject["action"] as? String == "axpress")
    #expect(pressFailureObject["terminal_scope"] as? String == "mcp_request_only")
    #expect(!(try #require(pressFailureObject["human_intervention_required"] as? Bool)))
    #expect(pressFailureObject["human_intervention_requests"] as? Int == 0)
    #expect(pressFailureObject["human_dependent_transitions"] as? Int == 0)
}

@Test func testSetTempoWithoutATempoSliderSaysWhatTheControlBarHolds() async throws {
    let builder = FakeAXRuntimeBuilder()
    let app = builder.element(160)
    let window = builder.element(161)
    let controlBar = builder.element(162)
    let trackList = builder.element(163)
    let trackHeader = builder.element(164)
    let barSlider = builder.element(165)

    builder.setAttribute(app, kAXMainWindowAttribute as String, window)
    builder.setChildren(window, [controlBar, trackList])
    builder.setAttribute(controlBar, kAXRoleAttribute as String, kAXGroupRole as String)
    builder.setAttribute(controlBar, kAXDescriptionAttribute as String, "Control Bar")
    builder.setChildren(controlBar, [barSlider])
    builder.setAttribute(barSlider, kAXRoleAttribute as String, kAXSliderRole as String)
    builder.setAttribute(barSlider, kAXDescriptionAttribute as String, "Bar")
    builder.setAttribute(trackList, kAXRoleAttribute as String, kAXListRole as String)
    builder.setAttribute(trackList, kAXIdentifierAttribute as String, "Track Headers")
    builder.setChildren(trackList, [trackHeader])
    builder.setAttribute(trackHeader, kAXRoleAttribute as String, kAXLayoutItemRole as String)
    builder.setAttribute(trackHeader, kAXSelectedAttribute as String, true)

    let channel = makeAXBackedAccessibilityChannel(
        builder: builder,
        app: app)

    let result = await channel.execute(operation: "transport.set_tempo", params: ["tempo": "126"])
    #expect(!result.isSuccess)
    #expect(result.message.contains("\"error\":\"element_not_found\""))
    #expect(result.message.contains("\"requested\":126"))
    #expect(result.message.contains("\"track_header_count\":1"))
    #expect(result.message.contains("\"control_bar_found\":true"))
    #expect(result.message.contains("\"control_bar_slider_descriptions\":[\"Bar\"]"))
    let object = decodeAccessibilityJSON(result.message)
    let attempted = try #require(object["write_attempted"] as? Bool)
    #expect(!attempted)
    #expect(!(try #require(object["safe_to_retry"] as? Bool)))
    #expect(try #require(object["terminal"] as? Bool))
    #expect(object["terminal_scope"] as? String == "mcp_request_only")
    #expect(!(try #require(object["human_intervention_required"] as? Bool)))
    #expect(object["human_intervention_requests"] as? Int == 0)
    #expect(object["human_dependent_transitions"] as? Int == 0)
    let hint = try #require(object["hint"] as? String)
    #expect(hint.localizedCaseInsensitiveContains("terminated"))
    for request in ["focus", "dismiss", "retry", "click", "run "] {
        #expect(!hint.lowercased().contains(request))
    }
}

@Test func testImportMIDIFileFailsClosedWhenSystemEventsAutomationDenied() async throws {
    // #188: when Automation → System Events is not authorized, the import must
    // fail closed with a typed permission error BEFORE the mutation — it must
    // NOT run the import script and abort mid-flight with a bare Apple Events
    // denial.
    let tempFile = FileManager.default.temporaryDirectory
        .appendingPathComponent("LogicProMCP-se-denied-\(UUID().uuidString).mid")
    try Data([0x4D, 0x54, 0x68, 0x64]).write(to: tempFile)
    defer { try? FileManager.default.removeItem(at: tempFile) }

    let result = await AccessibilityChannel.defaultImportMIDIFile(
        systemEventsAuthorized: { false },
        path: tempFile.path,
        executeScript: { _ in
            Issue.record("import script must not run when System Events automation is denied")
            return .error("should not run")
        },
        trackCount: { 1 },
        regionInfos: { .success([], complete: false) },
        deltaPoll: {}
    )

    #expect(!result.isSuccess)
    let obj = decodeAccessibilityJSON(result.message)
    #expect(!((obj["success"] as? Bool)!))
    #expect(obj["error"] as? String == "system_events_automation_denied")
    #expect(obj["permission"] as? String == "automation_system_events")
    #expect(obj["failure_stage"] as? String == "preflight_system_events_permission")
    #expect(!((obj["write_attempted"] as? Bool)!))
    #expect(!((obj["safe_to_retry"] as? Bool)!))
    let hint = try #require(obj["hint"] as? String)
    #expect(hint == "System Events Automation is unavailable for the process responsible for launching this server (a launcher-permission gap, not a Logic limitation). The current operation terminated before further action; Logic Pro automation being granted is separate and not sufficient.")
    let humanInterventionRequired = try #require(obj["human_intervention_required"] as? Bool)
    let automaticAttemptsExhausted = try #require(obj["automatic_permission_attempts_exhausted"] as? Bool)
    let terminal = try #require(obj["terminal"] as? Bool)
    #expect(!humanInterventionRequired)
    #expect(obj["human_intervention_requests"] as? Int == 0)
    #expect(obj["human_dependent_transitions"] as? Int == 0)
    #expect(automaticAttemptsExhausted)
    #expect(terminal)
    #expect(obj["remediation"] == nil)
}

@Test func testImportMIDIFilePropagatesSystemEventsAutomationDeniedFromOsascript() async throws {
    let expectedHint = "System Events Automation is unavailable for the process responsible for launching this server (a launcher-permission gap, not a Logic limitation). The current operation terminated before further action; Logic Pro automation being granted is separate and not sufficient."
    let tempFile = FileManager.default.temporaryDirectory
        .appendingPathComponent("LogicProMCP-se-runtime-denied-\(UUID().uuidString).mid")
    try Data([0x4D, 0x54, 0x68, 0x64]).write(to: tempFile)
    defer { try? FileManager.default.removeItem(at: tempFile) }

    let stderr = "execution error: Not authorized to send Apple events to System Events. (-1743)"
    let denied = HonestContract.encodeStateC(
        error: .systemEventsAutomationDenied,
        hint: expectedHint,
        extras: AppleScriptErrorClassifier.systemEventsAutomationTerminalExtras([
            "osascript_stderr": stderr,
        ])
    )

    let result = await AccessibilityChannel.defaultImportMIDIFile(
        systemEventsAuthorized: { true },
        path: tempFile.path,
        executeScript: { _ in .error(denied) },
        trackCount: { 1 },
        regionInfos: { .success([], complete: false) },
        deltaPoll: {}
    )

    #expect(!result.isSuccess)
    let obj = decodeAccessibilityJSON(result.message)
    #expect(obj["error"] as? String == "system_events_automation_denied")
    let hint = try #require(obj["hint"] as? String)
    #expect(hint == expectedHint)
    #expect(obj["osascript_stderr"] as? String == stderr)
    let humanInterventionRequired = try #require(obj["human_intervention_required"] as? Bool)
    let terminal = try #require(obj["terminal"] as? Bool)
    #expect(!humanInterventionRequired)
    #expect(obj["human_intervention_requests"] as? Int == 0)
    #expect(obj["human_dependent_transitions"] as? Int == 0)
    #expect(terminal)
    #expect(!(hint.contains("midi.import_file osascript failed")))
}

// MARK: - #189 set_tempo slider-increment fail-closed

/// What a test's own press handler was asked to press; the builder records only presses it handles itself.
private final class Presses: @unchecked Sendable {
    private let lock = NSLock()
    private var all: [AXUIElement] = []
    func add(_ element: AXUIElement) { lock.withLock { all.append(element) } }
    var elements: [AXUIElement] { lock.withLock { all } }
}

/// A control bar with a tempo slider, and the Tempo List with these events; none leaves the list out.
private func makeTempoSliderFixture(
    builder: FakeAXRuntimeBuilder,
    tempoValue: Double,
    events: [Double]? = nil
) -> (app: AXUIElement, slider: AXUIElement) {
    let app = builder.element(7100)
    let window = builder.element(7101)
    let controlBar = builder.element(7102)
    let tempoSlider = builder.element(7103)

    builder.setAttribute(app, kAXMainWindowAttribute as String, window)
    builder.setChildren(window, [controlBar])
    builder.setAttribute(controlBar, kAXRoleAttribute as String, kAXGroupRole as String)
    builder.setAttribute(controlBar, kAXDescriptionAttribute as String, "Control Bar")
    builder.setChildren(controlBar, [tempoSlider])
    builder.setAttribute(tempoSlider, kAXRoleAttribute as String, kAXSliderRole as String)
    builder.setAttribute(tempoSlider, kAXDescriptionAttribute as String, "Tempo")
    builder.setAttribute(tempoSlider, kAXValueAttribute as String, NSNumber(value: tempoValue))
    var point = CGPoint(x: 40, y: 12)
    builder.setAttribute(tempoSlider, kAXPositionAttribute as String, AXValueCreate(.cgPoint, &point)!)
    var size = CGSize(width: 60, height: 18)
    builder.setAttribute(tempoSlider, kAXSizeAttribute as String, AXValueCreate(.cgSize, &size)!)
    builder.setRole(window, kAXWindowRole as String)
    builder.setAttribute(window, kAXModalAttribute as String, false)
    builder.setAttribute(app, kAXWindowsAttribute as String, [window])
    let events = events ?? [tempoValue]
    guard !events.isEmpty else { return (app, tempoSlider) }
    var next = 7_200
    func made(_ role: String, _ description: String? = nil, _ children: [AXUIElement] = []) -> AXUIElement {
        let element = builder.element(next)
        next += 1
        builder.setRole(element, role)
        if let description { builder.setAttribute(element, kAXDescriptionAttribute as String, description) }
        builder.setChildren(element, children)
        return element
    }
    let group = kAXGroupRole as String, cell = kAXCellRole as String
    let rows = events.enumerated().map { index, tempo in
        let digits = (0..<String(format: "%.4f", tempo).count - 1).map { made(kAXSliderRole as String, "Segment \($0)") }
        let shown = builder.element(7_290 + index)
        builder.setRole(shown, group)
        builder.setAttribute(shown, kAXDescriptionAttribute as String, String(format: "%.4f", tempo))
        builder.setChildren(shown, digits)
        return made(kAXRowRole as String, nil, [
            made(cell, nil, [made(group, "\(index + 1) 1 1 1 ")]),
            made(cell, nil, [shown]),
            made(cell, nil, [made(group, "01:00:0\(index):00.00")]),
        ])
    }
    let table = made(kAXTableRole as String, nil, rows)
    builder.setAttribute(table, kAXRowsAttribute as String, rows)
    let count = made(kAXStaticTextRole as String, "항목 수")
    builder.setAttribute(count, kAXValueAttribute as String, "\(events.count)개의 이벤트")
    builder.setChildren(window, [controlBar, table, count])
    return (app, tempoSlider)
}

@Test func testSetTempoSliderIncrementMismatchFailsClosed() async {
    // #189: a slider that does not move is one step and State C `readback_mismatch`, never success.
    let builder = FakeAXRuntimeBuilder()
    let fixture = makeTempoSliderFixture(builder: builder, tempoValue: 120.0)
    let runtime = builder.makeLogicRuntime(
        appElement: fixture.app,
        setAttributeHandler: { _, _, _ in false },
        performActionHandler: { _, _ in true }
    )
    let channel = makeAXBackedAccessibilityChannel(
        builder: builder,
        app: fixture.app,
        logicRuntime: runtime
    )

    let result = await channel.execute(operation: "transport.set_tempo", params: ["tempo": "96"])

    #expect(!result.isSuccess)
    let obj = decodeAccessibilityJSON(result.message)
    #expect(!((obj["success"] as? Bool)!))
    #expect(obj["error"] as? String == "readback_mismatch")
    #expect(obj["via"] as? String == "slider-increment")
    #expect((obj["requested"] as? Double) == 96)
    #expect((obj["observed"] as? Double) == 120)
    #expect(!((obj["safe_to_retry"] as? Bool)!))
    // The bug was a State B success envelope; assert it is gone.
    #expect(obj["reason"] == nil)
}

@Test func testSetTempoSliderIncrementExactLandingIsStateA() async {
    // The slider-increment fallback reports success ONLY when the observed value
    // matches the request within tolerance. A nudge-responsive runtime moves the
    // slider +10 per increment, so requesting 130 from 120 lands exactly → State A.
    let builder = FakeAXRuntimeBuilder()
    let fixture = makeTempoSliderFixture(builder: builder, tempoValue: 120.0)
    let channel = makeAXBackedAccessibilityChannel(
        builder: builder,
        app: fixture.app,
        logicRuntime: builder.makeLogicRuntime(appElement: fixture.app, setAttributeHandler: nil, performActionHandler: { element, _ in
            guard element == fixture.slider else { return true }
            builder.setAttribute(element, kAXValueAttribute as String, NSNumber(value: 130.0))
            builder.setAttribute(builder.element(7_290), kAXDescriptionAttribute as String, "130.0000")
            return true
        })
    )

    let result = await channel.execute(operation: "transport.set_tempo", params: ["tempo": "130"])

    #expect(result.isSuccess)
    let obj = decodeAccessibilityJSON(result.message)
    #expect((obj["success"] as? Bool)!)
    #expect((obj["verified"] as? Bool)!)
    #expect(obj["via"] as? String == "slider-increment")
    #expect((obj["requested"] as? Double) == 130)
    #expect((obj["observed"] as? Double) == 130)
    #expect(obj["error"] == nil)
}

@Test func testSetTempoValueNudgeLandsBelowTenBPMDetent() async {
    let builder = FakeAXRuntimeBuilder()
    let fixture = makeTempoSliderFixture(builder: builder, tempoValue: 130.0)
    let runtime = builder.makeLogicRuntime(
        appElement: fixture.app,
        setAttributeHandler: { element, attribute, value in
            guard element == fixture.slider,
                  attribute == kAXValueAttribute as String,
                  let target = value as? NSNumber,
                  let current = builder.attributeValue(element, attribute) as? NSNumber
            else { return true }
            let direction = target.doubleValue < current.doubleValue ? -1.0 : 1.0
            builder.setAttribute(
                element,
                attribute,
                NSNumber(value: current.doubleValue + direction)
            )
            builder.setAttribute(builder.element(7_290), kAXDescriptionAttribute as String,
                                 String(format: "%.4f", current.doubleValue + direction))
            return true
        },
        performActionHandler: nil
    )
    let channel = makeAXBackedAccessibilityChannel(
        builder: builder,
        app: fixture.app,
        logicRuntime: runtime
    )

    let result = await channel.execute(operation: "transport.set_tempo", params: ["tempo": "128"])

    #expect(result.isSuccess)
    let obj = decodeAccessibilityJSON(result.message)
    #expect((obj["verified"] as? Bool)!)
    #expect(obj["via"] as? String == "slider-increment")
    #expect((obj["requested"] as? Double) == 128)
    #expect((obj["observed"] as? Double) == 128)
}

@Test func testAccessibilityChannelImportMIDIFileReturnsErrorWhenTrackCountDoesNotIncrease() async throws {
    let tempFile = FileManager.default.temporaryDirectory
        .appendingPathComponent("LogicProMCP-import-mismatch-\(UUID().uuidString).mid")
    try Data([0x4D, 0x54, 0x68, 0x64]).write(to: tempFile)
    defer { try? FileManager.default.removeItem(at: tempFile) }

    let result = await AccessibilityChannel.defaultImportMIDIFile(
        systemEventsAuthorized: { true },
        path: tempFile.path,
        executeScript: { _ in .success("OK") },
        trackCount: { 3 },
        regionInfos: { .success([], complete: false) },
        deltaPoll: {}
    )

    #expect(!result.isSuccess)
    #expect(result.message.contains("\"error\":\"readback_mismatch\""))
    #expect(result.message.contains("did not create a new track"))
    #expect(result.message.contains("\"observed_delta\":0"))
}

@Test func testAccessibilityChannelImportMIDIFileVerifiedWhenTrackCountIncreases() async throws {
    let tempFile = FileManager.default.temporaryDirectory
        .appendingPathComponent("LogicProMCP-import-verified-\(UUID().uuidString).mid")
    try Data([0x4D, 0x54, 0x68, 0x64]).write(to: tempFile)
    defer { try? FileManager.default.removeItem(at: tempFile) }

    final class Counter: @unchecked Sendable {
        var values = [2, 3]
        func next() -> Int {
            values.removeFirst()
        }
    }
    let counter = Counter()
    let regions = MIDIRegionReadbackSequence([
        .success([], complete: false),
        .success([midiRegionForImport(trackIndex: 2)], complete: false),
    ])

    let result = await AccessibilityChannel.defaultImportMIDIFile(
        systemEventsAuthorized: { true },
        path: tempFile.path,
        executeScript: { _ in .success("OK") },
        trackCount: { counter.next() },
        trackNames: { ["Studio Grand", "01 Felt Keys"] },
        regionInfos: { regions.next() },
        deltaPoll: {}
    )

    #expect(result.isSuccess)
    #expect(result.message.contains("\"verified\":true"))
    #expect(result.message.contains("\"observed_delta\":1"))
}

// MARK: - #128 GM Device audibility downgrade

@Test func testGMDeviceLanesAmongNewTracksClassifiesOnlyNewExternalMIDILanes() {
    // Pre-existing GM Device track must NOT trip the gate; only the newly
    // appended lanes are inspected.
    let preExistingGM = AccessibilityChannel.gmDeviceLanesAmongNewTracks(
        names: ["GM Device 1", "01 Felt Keys"],
        beforeCount: 1
    )
    #expect(preExistingGM.isEmpty)

    // A newly appended GM Device lane IS flagged.
    let newGM = AccessibilityChannel.gmDeviceLanesAmongNewTracks(
        names: ["Studio Grand", "GM Device 1", "GM Device 2"],
        beforeCount: 1
    )
    #expect(newGM == ["GM Device 1", "GM Device 2"])

    // A Software Instrument track whose user name happens to contain "midi"
    // (but not the literal lane tokens) must NOT be flagged.
    let benignName = AccessibilityChannel.gmDeviceLanesAmongNewTracks(
        names: ["Studio Grand", "MIDI Bass Lead"],
        beforeCount: 1
    )
    #expect(benignName.isEmpty)

    // External MIDI / External Instrument tokens are flagged too.
    let external = AccessibilityChannel.gmDeviceLanesAmongNewTracks(
        names: ["Studio Grand", "External MIDI 3"],
        beforeCount: 1
    )
    #expect(external == ["External MIDI 3"])
}

@Test func testAccessibilityChannelImportMIDIFileDowngradesToStateBOnGMDeviceLanes() async throws {
    let tempFile = FileManager.default.temporaryDirectory
        .appendingPathComponent("LogicProMCP-import-gmdevice-\(UUID().uuidString).mid")
    try Data([0x4D, 0x54, 0x68, 0x64]).write(to: tempFile)
    defer { try? FileManager.default.removeItem(at: tempFile) }

    final class Counter: @unchecked Sendable {
        var values = [1, 7]
        func next() -> Int { values.removeFirst() }
    }
    let counter = Counter()
    let regions = MIDIRegionReadbackSequence([
        .success([], complete: false),
        .success([midiRegionForImport(trackIndex: 1)], complete: false),
    ])

    let result = await AccessibilityChannel.defaultImportMIDIFile(
        systemEventsAuthorized: { true },
        path: tempFile.path,
        executeScript: { _ in .success("OK TEMPO_SEEN") },
        trackCount: { counter.next() },
        trackNames: {
            ["Studio Grand", "GM Device 1", "GM Device 2", "GM Device 3",
             "GM Device 4", "GM Device 5", "GM Device 6"]
        },
        regionInfos: { regions.next() },
        deltaPoll: {}
    )

    // State B: success but NOT verified — count delta alone is not audible.
    #expect(result.isSuccess, "GM-Device import is a soft success (State B), not a hard failure")
    let obj = decodeAccessibilityJSON(result.message)
    let success = try #require(obj["success"] as? Bool)
    #expect(success)
    let verified = try #require(obj["verified"] as? Bool)
    #expect(!verified)
    #expect(obj["reason"] as? String == "imported_as_gm_device")
    let audible = try #require(obj["audible"] as? Bool)
    #expect(!audible)
    let gmLanes = try #require(obj["gm_device_lanes"] as? [String])
    #expect(gmLanes.count == 6)
    let hint = try #require(obj["hint"] as? String)
    #expect(hint.contains("GM Device"))
    // Dialog-seen flags are surfaced even on the downgrade path.
    let tempoSeen = try #require(obj["tempo_dialog_seen"] as? Bool)
    #expect(tempoSeen)
}

@Test func testAccessibilityChannelImportMIDIFileStateAWhenLanesAreSoftwareInstruments() async throws {
    let tempFile = FileManager.default.temporaryDirectory
        .appendingPathComponent("LogicProMCP-import-si-\(UUID().uuidString).mid")
    try Data([0x4D, 0x54, 0x68, 0x64]).write(to: tempFile)
    defer { try? FileManager.default.removeItem(at: tempFile) }

    final class Counter: @unchecked Sendable {
        var values = [1, 2]
        func next() -> Int { values.removeFirst() }
    }
    let counter = Counter()
    let regions = MIDIRegionReadbackSequence([
        .success([], complete: false),
        .success([midiRegionForImport(trackIndex: 1)], complete: false),
    ])

    let result = await AccessibilityChannel.defaultImportMIDIFile(
        systemEventsAuthorized: { true },
        path: tempFile.path,
        executeScript: { _ in .success("OK") },
        trackCount: { counter.next() },
        trackNames: { ["Studio Grand", "01 Felt Keys"] },
        regionInfos: { regions.next() },
        deltaPoll: {}
    )

    #expect(result.isSuccess)
    let obj = decodeAccessibilityJSON(result.message)
    let verified = try #require(obj["verified"] as? Bool)
    #expect(verified)
    #expect(obj["reason"] == nil)
    let fileOpenSeen = try #require(obj["file_open_dialog_seen"] as? Bool)
    #expect(fileOpenSeen)
}

// MARK: - #140 file-open dialog poll / dialog_not_found

@Test func testAccessibilityChannelImportMIDIFileReturnsDialogNotFoundWhenSheetNeverAppears() async throws {
    let tempFile = FileManager.default.temporaryDirectory
        .appendingPathComponent("LogicProMCP-import-nodialog-\(UUID().uuidString).mid")
    try Data([0x4D, 0x54, 0x68, 0x64]).write(to: tempFile)
    defer { try? FileManager.default.removeItem(at: tempFile) }

    final class CountSpy: @unchecked Sendable {
        var reads = 0
        func read() -> Int { reads += 1; return 5 }
    }
    let spy = CountSpy()

    let result = await AccessibilityChannel.defaultImportMIDIFile(
        systemEventsAuthorized: { true },
        path: tempFile.path,
        executeScript: { _ in .success(#"{"result":"DIALOG_NOT_FOUND: file-open sheet did not appear"}"#) },
        trackCount: { spy.read() },
        trackNames: { [] },
        regionInfos: { .success([], complete: false) },
        deltaPoll: {}
    )

    #expect(!result.isSuccess)
    let obj = decodeAccessibilityJSON(result.message)
    #expect(obj["error"] as? String == "dialog_not_found")
    #expect(obj["missing_element"] as? String == "file_open_sheet")
    let fileOpenSeen = try #require(obj["file_open_dialog_seen"] as? Bool)
    #expect(!fileOpenSeen)
    // dialog_not_found is terminal — the router must not fall through to a
    // vacuous next-channel success.
    #expect(HonestContract.terminalErrorCodes.contains("dialog_not_found"))
    // No track-count delta should be read once we know the dialog never opened:
    // the path keystroke was never issued so there is no import to verify.
    #expect(spy.reads == 1, "only the before-count read should occur on the dialog_not_found path")
}

@Test func testAccessibilityChannelImportMIDIFileMissingFileShortCircuits() async throws {
    let result = await AccessibilityChannel.defaultImportMIDIFile(
        systemEventsAuthorized: { true },
        path: "/tmp/LogicProMCP/does-not-exist-\(UUID().uuidString).mid",
        executeScript: { _ in .success("OK") },
        trackCount: { 0 },
        trackNames: { [] },
        regionInfos: { .success([], complete: false) },
        deltaPoll: {}
    )
    #expect(!result.isSuccess)
    let obj = decodeAccessibilityJSON(result.message)
    #expect(obj["error"] as? String == "invalid_params")
}

@Test func testAccessibilityChannelValidatedMIDIImportPathAcceptsManagedTempMID() throws {
    let tempFile = try SMFWriter.temporaryMIDIFile()
    try Data([0x4D, 0x54, 0x68, 0x64]).write(to: tempFile.fileURL)
    defer { SMFWriter.cleanupTemporaryMIDIFile(tempFile) }

    let validated = AccessibilityChannel.validatedMIDIImportPath(tempFile.fileURL.path)

    #expect(validated == tempFile.fileURL.resolvingSymlinksInPath().standardizedFileURL.path)
}

@Test func testAccessibilityChannelValidatedMIDIImportPathRejectsUnregisteredPrefixMID() throws {
    let directory = URL(fileURLWithPath: SMFWriter.temporaryDirectoryPrefix() + UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let fileURL = directory.appendingPathComponent("external.mid")
    try Data([0x4D, 0x54, 0x68, 0x64]).write(to: fileURL)

    #expect(AccessibilityChannel.validatedMIDIImportPath(fileURL.path) == nil)
}

@Test func testAccessibilityChannelValidatedMIDIImportPathRejectsAfterCleanup() throws {
    let tempFile = try SMFWriter.temporaryMIDIFile()
    try Data([0x4D, 0x54, 0x68, 0x64]).write(to: tempFile.fileURL)
    let path = tempFile.fileURL.path
    #expect(AccessibilityChannel.validatedMIDIImportPath(path) != nil)

    SMFWriter.cleanupTemporaryMIDIFile(tempFile)

    #expect(AccessibilityChannel.validatedMIDIImportPath(path) == nil)
}

@Test func testAccessibilityChannelManagedMIDIImportPrefixesMatchSMFWriter() {
    #expect(AccessibilityChannel.managedMIDIImportDirectoryPrefixes() == [SMFWriter.temporaryDirectoryPrefix()])
}

@Test func testAccessibilityChannelValidatedMIDIImportPathRejectsSymlinkEscape() throws {
    let tempFile = try SMFWriter.temporaryMIDIFile()
    let outside = FileManager.default.temporaryDirectory
        .appendingPathComponent("LogicProMCP-outside-\(UUID().uuidString).mid")
    let link = tempFile.directoryURL.appendingPathComponent("link-\(UUID().uuidString).mid")
    try Data([0x4D, 0x54, 0x68, 0x64]).write(to: outside)
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: outside)
    defer {
        SMFWriter.cleanupTemporaryMIDIFile(tempFile)
        try? FileManager.default.removeItem(at: outside)
    }

    #expect(AccessibilityChannel.validatedMIDIImportPath(link.path) == nil)
}

@Test func testAccessibilityChannelValidatedMIDIImportPathRejectsControlCharacters() throws {
    let tempFile = try SMFWriter.temporaryMIDIFile()
    try Data([0x4D, 0x54, 0x68, 0x64]).write(to: tempFile.fileURL)
    defer { SMFWriter.cleanupTemporaryMIDIFile(tempFile) }

    #expect(AccessibilityChannel.validatedMIDIImportPath(tempFile.fileURL.path + "\n") == nil)
}

@Test func testAccessibilityChannelAXBackedTempoReturnsErrorWhenAXFieldMissing() async throws {
    let builder = FakeAXRuntimeBuilder()
    let app = builder.element(700)
    let window = builder.element(701)
    let transport = builder.element(702)
    builder.setAttribute(app, kAXMainWindowAttribute as String, window)
    builder.setChildren(window, [transport])
    builder.setAttribute(transport, kAXRoleAttribute as String, kAXGroupRole as String)
    builder.setAttribute(transport, kAXIdentifierAttribute as String, "Transport")

    let channel = makeAXBackedAccessibilityChannel(
        builder: builder,
        app: app)

    let result = await channel.execute(operation: "transport.set_tempo", params: ["tempo": "126"])
    #expect(!result.isSuccess)
    #expect(result.message.contains("\"error\":\"element_not_found\""))
    #expect(result.message.contains("automatic tempo lookup terminated"))
    let object = decodeAccessibilityJSON(result.message)
    #expect(try #require(object["terminal"] as? Bool))
    #expect(object["terminal_scope"] as? String == "mcp_request_only")
    #expect(!(try #require(object["human_intervention_required"] as? Bool)))
    #expect(!(try #require(object["safe_to_retry"] as? Bool)))
    #expect(object["human_intervention_requests"] as? Int == 0)
    #expect(object["human_dependent_transitions"] as? Int == 0)
    #expect(try #require(object["automatic_tempo_lookup_exhausted"] as? Bool))
    #expect(!(try #require(object["write_attempted"] as? Bool)))
    let hint = object["hint"] as? String ?? ""
    #expect(hint.contains("automatic tempo lookup terminated"))
    for request in ["dismiss", "clear", "create", "ensure", "retry", "manually"] {
        #expect(!hint.localizedCaseInsensitiveContains(request))
    }
    #expect(object["track_header_count"] as? Int == 0)
    #expect((object["transport_bar_found"] as? Bool)!)
    #expect(!((object["control_bar_found"] as? Bool)!))
    #expect(!((object["dialog_present"] as? Bool)!))
    #expect((object["transport_slider_descriptions"] as? [String]) == [])
    #expect((object["control_bar_checkbox_labels"] as? [String]) == [])
}

@Test func testAccessibilityChannelCreateInstrumentVerifiesTrackCountIncrease() async {
    let builder = FakeAXRuntimeBuilder()
    let app = builder.element(180)
    let window = builder.element(181)
    let menuBar = builder.element(182)
    let trackMenu = builder.element(183)
    let createItem = builder.element(184)
    let trackList = builder.element(185)
    let trackHeader = builder.element(186)
    let createdTrackHeader = builder.element(187)

    builder.setAttribute(app, kAXMainWindowAttribute as String, window)
    builder.setAttribute(app, kAXWindowsAttribute as String, [window])
    builder.setAttribute(app, kAXMenuBarAttribute as String, menuBar)
    builder.setAttribute(window, kAXModalAttribute as String, false)
    builder.setChildren(window, [trackList])
    builder.setAttribute(trackList, kAXRoleAttribute as String, kAXListRole as String)
    builder.setAttribute(trackList, kAXIdentifierAttribute as String, "Track Headers")
    builder.setChildren(trackList, [trackHeader])
    builder.setAttribute(trackHeader, kAXRoleAttribute as String, kAXLayoutItemRole as String)
    builder.setAttribute(trackHeader, kAXTitleAttribute as String, "Audio Track")
    builder.setAttribute(trackHeader, kAXSelectedAttribute as String, false)

    builder.setChildren(menuBar, [trackMenu])
    builder.setAttribute(trackMenu, kAXTitleAttribute as String, "트랙")
    builder.setAttribute(trackMenu, kAXSelectedAttribute as String, false)
    builder.setChildren(trackMenu, [createItem])
    builder.setAttribute(createItem, kAXTitleAttribute as String, "새로운 소프트웨어 악기 트랙")
    builder.setAttribute(createItem, kAXSelectedAttribute as String, false)

    builder.setAttribute(createdTrackHeader, kAXRoleAttribute as String, kAXLayoutItemRole as String)
    builder.setAttribute(createdTrackHeader, kAXTitleAttribute as String, "Studio Grand")
    builder.setAttribute(createdTrackHeader, kAXDescriptionAttribute as String, "Software Instrument Track")
    builder.setAttribute(createdTrackHeader, kAXSelectedAttribute as String, true)

    let runtime = builder.makeLogicRuntime(
        appElement: app,
        setAttributeHandler: nil,
        performActionHandler: { element, action in
            if builder.elementID(element) == builder.elementID(createItem), action == kAXPressAction as String {
                builder.setChildren(trackList, [trackHeader, createdTrackHeader])
            }
            return true
        }
    )
    let channel = makeAXBackedAccessibilityChannel(builder: builder, app: app, logicRuntime: runtime)

    let result = await channel.execute(operation: "track.create_instrument", params: [:])

    #expect(result.isSuccess)
    #expect(result.message.contains("\"verified\":true"))
    #expect(result.message.contains("\"track_count_before\":1"))
    #expect(result.message.contains("\"track_count_after\":2"))
    #expect(result.message.contains("\"observed_track_index\":1"))
    #expect(result.message.contains("\"observed_track_name\":\"Studio Grand\""))
    #expect(result.message.contains("\"observed_track_type\":\"software_instrument\""))
    #expect(result.message.contains("\"track_type_verification_source\":\"observed_header\""))
    #expect(result.message.contains("\"verification_source\":\"track_count_delta\""))
}

@Test func testDeleteTrackUsesExactEnglishMenuItemAndReportsClickedTitle() async throws {
    let fixture = makeDeleteTrackFixture(
        menuTitle: "Track",
        itemTitles: ["Delete Unused Tracks", "Delete Track"]
    )

    let result = await AccessibilityChannel.defaultDeleteTrack(index: 0, name: "Audio 1", runtime: fixture.runtime)

    try #require(result.isSuccess, "English-only Track menu must resolve Delete Track, got: \(result.message)")
    let object = decodeAccessibilityJSON(result.message)
    #expect((object["verified"] as? Bool)!)
    #expect(object["track_name"] as? String == "Audio 1")
    #expect(fixture.session.pressedTitles == ["Delete Track"])
}

@Test func testDeleteTrackUsesKoreanMenuItemAndReportsClickedTitle() async throws {
    let fixture = makeDeleteTrackFixture(
        menuTitle: "트랙",
        itemTitles: ["트랙 삭제"]
    )

    let result = await AccessibilityChannel.defaultDeleteTrack(index: 0, name: "Audio 1", runtime: fixture.runtime)

    try #require(result.isSuccess, "Korean-only 트랙 menu must resolve 트랙 삭제, got: \(result.message)")
    let object = decodeAccessibilityJSON(result.message)
    #expect((object["verified"] as? Bool)!)
    #expect(object["track_name"] as? String == "Audio 1")
    #expect(fixture.session.pressedTitles == ["트랙 삭제"])
}

@Test func testDeleteTrackMissingItemHintNamesTheMenuLeafItLookedFor() async {
    let fixture = makeDeleteTrackFixture(
        menuTitle: "Track",
        itemTitles: ["Delete Unused Tracks"]
    )

    let result = await AccessibilityChannel.defaultDeleteTrack(index: 0, name: "Audio 1", runtime: fixture.runtime)

    #expect(!result.isSuccess)
    let object = decodeAccessibilityJSON(result.message)
    #expect(object["error"] as? String == "element_not_found")
    // The hint used to spell the leaf as `Delete Track / 트랙 삭제`, which was the two languages
    // this path knew. It names the LabelSet's canonical now, and the LabelSet carries all ten --
    // so the hint says WHICH leaf was looked for without claiming that pair is the whole search.
    #expect(
        object["hint"] as? String ==
            "track.delete sent nothing: Track > Delete Track was not found"
    )
    #expect(fixture.session.pressedTitles.isEmpty)
}

@Test func testAccessibilityChannelCreateInstrumentFailsWhenTrackCountDoesNotIncrease() async throws {
    let builder = FakeAXRuntimeBuilder()
    let app = builder.element(190)
    let window = builder.element(191)
    let menuBar = builder.element(192)
    let trackMenu = builder.element(193)
    let createItem = builder.element(194)
    let trackList = builder.element(195)
    let trackHeader = builder.element(196)

    builder.setAttribute(app, kAXMainWindowAttribute as String, window)
    builder.setAttribute(app, kAXWindowsAttribute as String, [window])
    builder.setAttribute(app, kAXMenuBarAttribute as String, menuBar)
    builder.setAttribute(window, kAXModalAttribute as String, false)
    builder.setChildren(window, [trackList])
    builder.setAttribute(trackList, kAXRoleAttribute as String, kAXListRole as String)
    builder.setAttribute(trackList, kAXIdentifierAttribute as String, "Track Headers")
    builder.setChildren(trackList, [trackHeader])

    builder.setChildren(menuBar, [trackMenu])
    builder.setAttribute(trackMenu, kAXTitleAttribute as String, "트랙")
    builder.setAttribute(trackMenu, kAXSelectedAttribute as String, false)
    builder.setChildren(trackMenu, [createItem])
    builder.setAttribute(createItem, kAXTitleAttribute as String, "새로운 소프트웨어 악기 트랙")
    builder.setAttribute(createItem, kAXSelectedAttribute as String, false)

    let runtime = builder.makeLogicRuntime(
        appElement: app,
        setAttributeHandler: nil,
        performActionHandler: { _, _ in true }
    )
    let confirmation = LockedFlag()
    let channel = makeAXBackedAccessibilityChannel(
        builder: builder,
        app: app,
        logicRuntime: runtime,
        confirmNewTrackDialog: { confirmation.set() }
    )

    let result = await channel.execute(operation: "track.create_instrument", params: [:])

    let receipt = decodeAccessibilityJSON(result.message)
    // This fixture exposes only the Track menu and track rail: it contains no
    // AXSheet/AXDialog descendant with a readable Create button. The injected
    // closure represents the legacy unchecked Return seam, which must remain
    // untouched when no AX-bound confirmation target was read.
    #expect(!confirmation.value)
    #expect(!(try #require(receipt["dialog_confirmation_attempted"] as? Bool)))
    #expect(!result.isSuccess)
    #expect(result.message.contains("\"error\":\"ax_write_failed\""))
    #expect(result.message.contains("track count did not increase"))
    #expect(result.message.contains("\"observed_delta\":0"))
}

@Test func testAccessibilityChannelCreateInstrumentTerminatesWithoutHumanWaitWhenModalPersists() async throws {
    let builder = FakeAXRuntimeBuilder()
    let app = builder.element(280)
    let window = builder.element(281)
    let dialog = builder.element(282)
    let menuBar = builder.element(283)
    let trackMenu = builder.element(284)
    let createItem = builder.element(285)
    let trackList = builder.element(286)
    let trackHeader = builder.element(287)

    builder.setAttribute(app, kAXMainWindowAttribute as String, window)
    builder.setAttribute(app, kAXWindowsAttribute as String, [window, dialog])
    builder.setAttribute(window, kAXModalAttribute as String, false)
    builder.setAttribute(dialog, kAXModalAttribute as String, true)
    builder.setAttribute(dialog, kAXSubroleAttribute as String, kAXDialogSubrole as String)
    builder.setAttribute(app, kAXMenuBarAttribute as String, menuBar)
    builder.setChildren(window, [trackList])
    builder.setAttribute(trackList, kAXRoleAttribute as String, kAXListRole as String)
    builder.setAttribute(trackList, kAXIdentifierAttribute as String, "Track Headers")
    builder.setChildren(trackList, [trackHeader])
    builder.setAttribute(trackHeader, kAXRoleAttribute as String, kAXLayoutItemRole as String)
    builder.setAttribute(trackHeader, kAXTitleAttribute as String, "Audio Track")

    builder.setChildren(menuBar, [trackMenu])
    builder.setAttribute(trackMenu, kAXTitleAttribute as String, "트랙")
    builder.setAttribute(trackMenu, kAXSelectedAttribute as String, false)
    builder.setChildren(trackMenu, [createItem])
    builder.setAttribute(createItem, kAXTitleAttribute as String, "새로운 소프트웨어 악기 트랙")
    builder.setAttribute(createItem, kAXSelectedAttribute as String, false)

    let runtime = builder.makeLogicRuntime(
        appElement: app,
        setAttributeHandler: nil,
        performActionHandler: { _, _ in true }
    )
    let confirmation = LockedFlag()
    let channel = makeAXBackedAccessibilityChannel(
        builder: builder,
        app: app,
        logicRuntime: runtime,
        confirmNewTrackDialog: { confirmation.set() }
    )

    let result = await channel.execute(operation: "track.create_instrument", params: [:])

    let receipt = decodeAccessibilityJSON(result.message)
    // This fixture's top-level AXDialog has no children and therefore exposes
    // no readable Create button. It must terminate after bounded automatic
    // reconciliation rather than queueing a human wait or triggering the
    // injected legacy Return seam.
    #expect(!confirmation.value)
    #expect(!(try #require(receipt["dialog_confirmation_attempted"] as? Bool)))
    #expect(!result.isSuccess)
    #expect(receipt["verified"] == nil)
    #expect(result.message.contains("\"state\":\"C\""))
    #expect(result.message.contains("\"error\":\"unsupported_state\""))
    #expect(result.message.contains("\"dialog_present\":true"))
    #expect(receipt["waiting_for_user"] == nil)
    #expect(try #require(receipt["terminal"] as? Bool))
    #expect(!(try #require(receipt["safe_to_retry"] as? Bool)))
    #expect(!(try #require(receipt["human_intervention_required"] as? Bool)))
    #expect(receipt["human_intervention_requests"] as? Int == 0)
    #expect(receipt["human_dependent_transitions"] as? Int == 0)
    #expect(try #require(receipt["automatic_precondition_attempts_exhausted"] as? Bool))
}

@Test func testAccessibilityChannelAXBackedTrackDefaultsUseFakeAXTree() async throws {
    let builder = FakeAXRuntimeBuilder()
    let app = builder.element(200)
    let window = builder.element(201)
    let trackList = builder.element(202)
    let header = builder.element(203)
    let nameField = builder.element(204)
    let muteButton = builder.element(205)
    let soloButton = builder.element(206)
    let armButton = builder.element(207)

    builder.setAttribute(app, kAXMainWindowAttribute as String, window)
    builder.setChildren(window, [trackList])
    builder.setAttribute(trackList, kAXRoleAttribute as String, kAXListRole as String)
    builder.setAttribute(trackList, kAXIdentifierAttribute as String, "Track Headers")
    builder.setAttribute(app, kAXFocusedUIElementAttribute as String, trackList)
    builder.setChildren(trackList, [header])

    // v3.1.8 (Issue #7) — strict allTrackHeaders requires AXLayoutItem role
    // on track row elements (Logic 12 contract). Without this, the strict
    // filter rejects the row to prevent Inspector subtree contamination.
    builder.setAttribute(header, kAXRoleAttribute as String, kAXLayoutItemRole as String)
    builder.setAttribute(header, kAXTitleAttribute as String, "Audio Track")
    builder.setAttribute(header, kAXDescriptionAttribute as String, "Audio color blue")
    builder.setAttribute(header, kAXSelectedAttribute as String, true)
    builder.setChildren(header, [nameField, muteButton, soloButton, armButton])

    builder.setAttribute(nameField, kAXRoleAttribute as String, kAXStaticTextRole as String)
    builder.setAttribute(nameField, kAXValueAttribute as String, "Lead Vox")

    builder.setAttribute(muteButton, kAXRoleAttribute as String, kAXButtonRole as String)
    builder.setAttribute(muteButton, kAXDescriptionAttribute as String, "Mute Track 1")
    builder.setAttribute(muteButton, kAXValueAttribute as String, 1)

    builder.setAttribute(soloButton, kAXRoleAttribute as String, kAXButtonRole as String)
    builder.setAttribute(soloButton, kAXDescriptionAttribute as String, "Solo Track 1")
    builder.setAttribute(soloButton, kAXValueAttribute as String, 0)

    builder.setAttribute(armButton, kAXRoleAttribute as String, kAXButtonRole as String)
    builder.setAttribute(armButton, kAXDescriptionAttribute as String, "Record Track 1")
    builder.setAttribute(armButton, kAXValueAttribute as String, 1)

    // #106 / ADR-001: mute is coordinate-free-actuated — AXPress no-ops on the
    // real Logic checkbox, so the primary is exclusive-select + CGEvent key 'm'
    // (keycode 46). Model that faithfully: pressing key 46 toggles muteButton.
    let muteKeyRecorder = ControlBarMouseRecorder()
    muteKeyRecorder.onKeyEvent = { code in
        guard code == AccessibilityChannel.trackMuteKeyCode else { return }
        let current = (builder.attributeValue(muteButton, kAXValueAttribute as String) as? NSNumber)?.boolValue ?? false
        builder.setAttribute(muteButton, kAXValueAttribute as String, NSNumber(value: !current))
    }
    // AXPress owns selection in this fixture; keep other attribute writes usable.
    let logicRuntime = builder.makeLogicRuntime(
        appElement: app,
        setAttributeHandler: { element, attribute, value in
            guard attribute != kAXSelectedChildrenAttribute as String,
                  attribute != kAXSelectedAttribute as String else { return false }
            builder.setAttribute(element, attribute, value)
            return true
        },
        performActionHandler: nil
    )
    let channel = makeAXBackedAccessibilityChannel(
        builder: builder, app: app, logicRuntime: logicRuntime,
        trackToggleKeyRuntime: muteKeyRecorder.runtime()
    )

    let tracksResult = await channel.execute(operation: "track.get_tracks", params: [:])
    #expect(tracksResult.isSuccess)
    let decoder = JSONDecoder()
    let tracks = try decoder.decode([TrackState].self, from: Data(tracksResult.message.utf8))
    #expect(tracks.count == 1)
    #expect(tracks[0].name == "Lead Vox")
    #expect(tracks[0].type == .audio)
    let track0Muted = try #require(tracks[0].isMuted)
    #expect(track0Muted)

    let selectedResult = await channel.execute(operation: "track.get_selected", params: [:])
    #expect(selectedResult.isSuccess)
    let selectedTrack = try decoder.decode(TrackState.self, from: Data(selectedResult.message.utf8))
    #expect(selectedTrack.isSelected)

    let selectResult = await channel.execute(operation: "track.select", params: ["index": "0"])
    #expect(selectResult.isSuccess)
    #expect(builder.actionCalls.contains { $0.elementID == builder.elementID(header) && $0.action == kAXPressAction as String })

    // muteButton.kAXValue = 1 (already muted). Calling set_mute with default
    // enabled=true is idempotent — no press is issued (toggle would flip OFF).
    let muteNoopResult = await channel.execute(operation: "track.set_mute", params: ["index": "0"])
    #expect(muteNoopResult.isSuccess)
    #expect(muteNoopResult.message.contains("\"action\":\"no-op\""))
    #expect(!builder.actionCalls.contains { $0.elementID == builder.elementID(muteButton) && $0.action == kAXPressAction as String })
    // Explicitly request disable (enabled=false) — current=true, desired=false.
    // AXPress runs first (natural primary; a no-op on the real control), then
    // the exclusive-select + key 'm' rung flips the value → verified State A.
    let muteOffResult = await channel.execute(operation: "track.set_mute", params: ["index": "0", "enabled": "false"])
    #expect(muteOffResult.isSuccess)
    #expect(muteOffResult.message.contains("\"action\":\"keyboard-mute\""))
    #expect(muteKeyRecorder.keyEvents.contains(AccessibilityChannel.trackMuteKeyCode))
    // ADR-001: zero mouse/coordinate events — the actuator is keyboard-only.
    #expect(muteKeyRecorder.mouseEvents.isEmpty)
    #expect(builder.actionCalls.contains { $0.elementID == builder.elementID(muteButton) && $0.action == kAXPressAction as String })
    let v1 = try #require((builder.attributeValue(muteButton, kAXValueAttribute as String) as? NSNumber)?.boolValue)
    #expect(!v1)

    let renameResult = await channel.execute(operation: "track.rename", params: ["index": "0", "name": "Lead"])
    #expect(renameResult.isSuccess)
    #expect((builder.attributeValue(nameField, kAXValueAttribute as String) as? String) == "Lead")
    #expect(builder.actionCalls.contains { $0.elementID == builder.elementID(nameField) && $0.action == kAXConfirmAction as String })

    let confirmCount = builder.actionCalls.filter {
        $0.elementID == builder.elementID(nameField) && $0.action == kAXConfirmAction as String
    }.count
    let renameNoOp = await channel.execute(
        operation: "track.rename", params: ["index": "0", "name": "Lead"]
    )
    #expect(renameNoOp.isSuccess)
    let renameNoOpReceipt = decodeAccessibilityJSON(renameNoOp.message)
    #expect(renameNoOpReceipt["via"] as? String == "no-op")
    #expect(!(try #require(renameNoOpReceipt["write_attempted"] as? Bool)))
    #expect(builder.actionCalls.filter {
        $0.elementID == builder.elementID(nameField) && $0.action == kAXConfirmAction as String
    }.count == confirmCount)
}

@Test func testAccessibilityChannelAXBackedTrackSelectVerifiesReadbackWhenSelectionMetadataExists() async throws {
    let builder = FakeAXRuntimeBuilder()
    let app = builder.element(600)
    let window = builder.element(601)
    let trackList = builder.element(602)
    let firstHeader = builder.element(603)
    let secondHeader = builder.element(604)

    builder.setAttribute(app, kAXMainWindowAttribute as String, window)
    builder.setChildren(window, [trackList])
    // #1600: track.select reads Logic's focus first and refuses when an editor cannot be ruled out.
    builder.setAttribute(app, kAXFocusedUIElementAttribute as String, trackList)
    builder.setAttribute(trackList, kAXRoleAttribute as String, kAXListRole as String)
    builder.setAttribute(trackList, kAXIdentifierAttribute as String, "Track Headers")
    builder.setChildren(trackList, [firstHeader, secondHeader])
    // v3.1.8 (Issue #7) — strict allTrackHeaders contract.
    builder.setAttribute(firstHeader, kAXRoleAttribute as String, kAXLayoutItemRole as String)
    builder.setAttribute(secondHeader, kAXRoleAttribute as String, kAXLayoutItemRole as String)
    builder.setAttribute(firstHeader, kAXTitleAttribute as String, "Track 1")
    builder.setAttribute(firstHeader, kAXSelectedAttribute as String, true)
    builder.setAttribute(secondHeader, kAXTitleAttribute as String, "Track 2")
    builder.setAttribute(secondHeader, kAXSelectedAttribute as String, false)

    let logicRuntime = builder.makeLogicRuntime(
        appElement: app,
        // This fixture models selection through AXPress; the dedicated runtime ladder tests
        // separately prove accepted AXSelectedChildren and AXSelected setter rungs.
        setAttributeHandler: { _, _, _ in false },
        performActionHandler: { element, action in
            guard action == kAXPressAction as String else { return true }
            if element == secondHeader {
                builder.setAttribute(firstHeader, kAXSelectedAttribute as String, false)
                builder.setAttribute(secondHeader, kAXSelectedAttribute as String, true)
            }
            return true
        }
    )

    let channel = makeAXBackedAccessibilityChannel(builder: builder, app: app, logicRuntime: logicRuntime)
    let selectResult = await channel.execute(operation: "track.select", params: ["index": "1"])
    #expect(selectResult.isSuccess)
    #expect(selectResult.message.contains("\"verified\":true"))

    let selectedResult = await channel.execute(operation: "track.get_selected", params: [:])
    #expect(selectedResult.isSuccess)
    let decoder = JSONDecoder()
    let selectedTrack = try decoder.decode(TrackState.self, from: Data(selectedResult.message.utf8))
    #expect(selectedTrack.id == 1)
    #expect(selectedTrack.isSelected)
}

@Test func testAccessibilityChannelTrackRenameFallsBackToTrackMenuAndVerifiesTrackName() async {
    let builder = FakeAXRuntimeBuilder()
    let app = builder.element(560)
    let window = builder.element(561)
    let menuBar = builder.element(562)
    let trackMenu = builder.element(563)
    let renameItem = builder.element(564)
    let trackList = builder.element(565)
    let header = builder.element(566)
    let nameField = builder.element(567)
    // The field Track > Rename Track opens: it holds the keyboard focus until Return closes it
    // (#1103 review R1: without a focused text field the typing guard posts nothing).
    let renameEditor = builder.element(568)
    builder.setAttribute(renameEditor, kAXRoleAttribute as String, kAXTextFieldRole as String)

    builder.setAttribute(app, kAXMainWindowAttribute as String, window)
    builder.setAttribute(app, kAXMenuBarAttribute as String, menuBar)
    builder.setChildren(window, [trackList])
    builder.setAttribute(trackList, kAXRoleAttribute as String, kAXListRole as String)
    builder.setAttribute(trackList, kAXIdentifierAttribute as String, "Track Headers")
    builder.setChildren(trackList, [header])
    builder.setAttribute(header, kAXRoleAttribute as String, kAXLayoutItemRole as String)
    builder.setAttribute(header, kAXDescriptionAttribute as String, "Track 1 “Deluxe Classic”")
    builder.setAttribute(header, kAXSelectedAttribute as String, false)
    builder.setChildren(header, [nameField])
    builder.setAttribute(nameField, kAXRoleAttribute as String, kAXTextFieldRole as String)
    builder.setAttribute(nameField, kAXDescriptionAttribute as String, "Deluxe Classic")
    builder.setAttribute(nameField, kAXValueAttribute as String, 0)

    builder.setChildren(menuBar, [trackMenu])
    builder.setAttribute(trackMenu, kAXTitleAttribute as String, "Track")
    builder.setChildren(trackMenu, [renameItem])
    builder.setAttribute(renameItem, kAXTitleAttribute as String, "Rename Track")

    let mouseRecorder = ControlBarMouseRecorder()
    let session = TrackRenameSession()
    mouseRecorder.onUnicodeScalar = { scalar in
        guard session.editing, let unicode = UnicodeScalar(scalar) else { return }
        session.typed.append(Character(unicode))
    }
    mouseRecorder.onKeyEvent = { keyCode in
        guard session.editing else { return }
        switch keyCode {
        case 0x24:
            builder.setAttribute(nameField, kAXDescriptionAttribute as String, session.typed)
            builder.setAttribute(header, kAXDescriptionAttribute as String, "Track 1 “\(session.typed)”")
            builder.setAttribute(app, kAXFocusedUIElementAttribute as String, header)
            session.editing = false
        default:
            break
        }
    }

    let logicRuntime = builder.makeLogicRuntime(
        appElement: app,
        // This fixture commits selection through AXPress, not an accepted but inert setter.
        setAttributeHandler: { element, attribute, value in
            if attribute == kAXSelectedChildrenAttribute as String || attribute == kAXSelectedAttribute as String {
                return false
            }
            builder.setAttribute(element, attribute, value)
            return true
        },
        performActionHandler: { element, action in
            if builder.elementID(element) == builder.elementID(header), action == kAXPressAction as String {
                builder.setAttribute(header, kAXSelectedAttribute as String, true)
                session.selectionCommitted = true
                return true
            }
            if builder.elementID(element) == builder.elementID(renameItem), action == kAXPressAction as String {
                session.renamePressed = true
                session.editing = true
                session.typed = ""
                builder.setAttribute(app, kAXFocusedUIElementAttribute as String, renameEditor)
                return true
            }
            return true
        }
    )
    let channel = makeAXBackedAccessibilityChannel(
        builder: builder,
        app: app,
        logicRuntime: logicRuntime,
        trackRenameMouseRuntime: mouseRecorder.runtime()
    )

    let result = await channel.execute(operation: "track.rename", params: ["index": "0", "name": "Track Alpha"])
    #expect(result.isSuccess)
    let obj = decodeAccessibilityJSON(result.message)
    #expect((obj["verified"] as? Bool)!)
    #expect(obj["via"] as? String == "track_menu")
    #expect(obj["observed"] as? String == "Track Alpha")
    #expect(builder.attributeValue(nameField, kAXDescriptionAttribute as String) as? String == "Track Alpha")
    #expect(((builder.attributeValue(header, kAXDescriptionAttribute as String) as? String)?.contains("Track Alpha"))!)
    #expect(session.selectionCommitted)
    #expect(session.renamePressed)
    #expect(mouseRecorder.keyEvents.contains(0x24))
}

@Test func testAccessibilityChannelTrackRenameReturnsReadbackMismatchWhenTrackMenuDoesNotChangeName() async throws {
    let builder = FakeAXRuntimeBuilder()
    let app = builder.element(570)
    let window = builder.element(571)
    let menuBar = builder.element(572)
    let trackMenu = builder.element(573)
    let renameItem = builder.element(574)
    let trackList = builder.element(575)
    let header = builder.element(576)
    let nameField = builder.element(577)
    let renameEditor = builder.element(578)
    builder.setAttribute(renameEditor, kAXRoleAttribute as String, kAXTextFieldRole as String)

    builder.setAttribute(app, kAXMainWindowAttribute as String, window)
    builder.setAttribute(app, kAXMenuBarAttribute as String, menuBar)
    builder.setChildren(window, [trackList])
    builder.setAttribute(trackList, kAXRoleAttribute as String, kAXListRole as String)
    builder.setAttribute(trackList, kAXIdentifierAttribute as String, "Track Headers")
    builder.setChildren(trackList, [header])
    builder.setAttribute(header, kAXRoleAttribute as String, kAXLayoutItemRole as String)
    builder.setAttribute(header, kAXDescriptionAttribute as String, "Track 1 “Deluxe Classic”")
    builder.setAttribute(header, kAXSelectedAttribute as String, false)
    builder.setChildren(header, [nameField])
    builder.setAttribute(nameField, kAXRoleAttribute as String, kAXTextFieldRole as String)
    builder.setAttribute(nameField, kAXDescriptionAttribute as String, "Deluxe Classic")
    builder.setAttribute(nameField, kAXValueAttribute as String, 0)

    builder.setChildren(menuBar, [trackMenu])
    builder.setAttribute(trackMenu, kAXTitleAttribute as String, "Track")
    builder.setChildren(trackMenu, [renameItem])
    builder.setAttribute(renameItem, kAXTitleAttribute as String, "Rename Track")

    let mouseRecorder = ControlBarMouseRecorder()
    let session = TrackRenameSession()
    let logicRuntime = builder.makeLogicRuntime(
        appElement: app,
        // Retain the same AXPress-owned selection rung as the positive rename control.
        setAttributeHandler: { element, attribute, value in
            if attribute == kAXSelectedChildrenAttribute as String || attribute == kAXSelectedAttribute as String {
                return false
            }
            builder.setAttribute(element, attribute, value)
            return true
        },
        performActionHandler: { element, action in
            if builder.elementID(element) == builder.elementID(header), action == kAXPressAction as String {
                builder.setAttribute(header, kAXSelectedAttribute as String, true)
                return true
            }
            if builder.elementID(element) == builder.elementID(renameItem), action == kAXPressAction as String {
                session.editing = true
                builder.setAttribute(app, kAXFocusedUIElementAttribute as String, renameEditor)
                return true
            }
            return true
        }
    )
    mouseRecorder.onKeyEvent = { keyCode in
        guard session.editing, keyCode == 0x24 else { return }
        builder.setAttribute(app, kAXFocusedUIElementAttribute as String, header)
        session.editing = false
    }
    let channel = makeAXBackedAccessibilityChannel(
        builder: builder,
        app: app,
        logicRuntime: logicRuntime,
        trackRenameMouseRuntime: mouseRecorder.runtime()
    )

    let result = await channel.execute(operation: "track.rename", params: ["index": "0", "name": "Track Beta"])
    // A name that reads back unchanged is a measured failure, never `success: true` (external
    // report: success=true with readback_mismatch while the track kept "Inst 1").
    #expect(!result.isSuccess)
    let obj = decodeAccessibilityJSON(result.message)
    #expect(!(try #require(obj["success"] as? Bool)))
    #expect(obj["state"] as? String == "C")
    #expect(obj["error"] as? String == "readback_mismatch")
    #expect(obj["via"] as? String == "track_menu")
    #expect(obj["observed"] as? String == "Deluxe Classic")
}


@Test func testAccessibilityChannelTrackRenameWithoutPostEventRefusesBeforeTheMenu() async throws {
    let builder = FakeAXRuntimeBuilder()
    let app = builder.element(570)
    let window = builder.element(571)
    let menuBar = builder.element(572)
    let trackMenu = builder.element(573)
    let renameItem = builder.element(574)
    let trackList = builder.element(575)
    let header = builder.element(576)
    let nameField = builder.element(577)
    let renameEditor = builder.element(578)
    builder.setAttribute(renameEditor, kAXRoleAttribute as String, kAXTextFieldRole as String)

    builder.setAttribute(app, kAXMainWindowAttribute as String, window)
    builder.setAttribute(app, kAXMenuBarAttribute as String, menuBar)
    builder.setChildren(window, [trackList])
    builder.setAttribute(trackList, kAXRoleAttribute as String, kAXListRole as String)
    builder.setAttribute(trackList, kAXIdentifierAttribute as String, "Track Headers")
    builder.setChildren(trackList, [header])
    builder.setAttribute(header, kAXRoleAttribute as String, kAXLayoutItemRole as String)
    builder.setAttribute(header, kAXDescriptionAttribute as String, "Track 1 “Deluxe Classic”")
    builder.setAttribute(header, kAXSelectedAttribute as String, false)
    builder.setChildren(header, [nameField])
    builder.setAttribute(nameField, kAXRoleAttribute as String, kAXTextFieldRole as String)
    builder.setAttribute(nameField, kAXDescriptionAttribute as String, "Deluxe Classic")
    builder.setAttribute(nameField, kAXValueAttribute as String, 0)

    builder.setChildren(menuBar, [trackMenu])
    builder.setAttribute(trackMenu, kAXTitleAttribute as String, "Track")
    builder.setChildren(trackMenu, [renameItem])
    builder.setAttribute(renameItem, kAXTitleAttribute as String, "Rename Track")

    let mouseRecorder = ControlBarMouseRecorder()
    let session = TrackRenameSession()
    let logicRuntime = builder.makeLogicRuntime(
        appElement: app,
        // Retain the same AXPress-owned selection rung as the positive rename control.
        setAttributeHandler: { element, attribute, value in
            if attribute == kAXSelectedChildrenAttribute as String || attribute == kAXSelectedAttribute as String {
                return false
            }
            builder.setAttribute(element, attribute, value)
            return true
        },
        performActionHandler: { element, action in
            if builder.elementID(element) == builder.elementID(header), action == kAXPressAction as String {
                builder.setAttribute(header, kAXSelectedAttribute as String, true)
                return true
            }
            if builder.elementID(element) == builder.elementID(renameItem), action == kAXPressAction as String {
                session.editing = true
                builder.setAttribute(app, kAXFocusedUIElementAttribute as String, renameEditor)
                return true
            }
            return true
        }
    )
    mouseRecorder.onKeyEvent = { keyCode in
        guard session.editing, keyCode == 0x24 else { return }
        builder.setAttribute(app, kAXFocusedUIElementAttribute as String, header)
        session.editing = false
    }
    let channel = makeAXBackedAccessibilityChannel(
        builder: builder,
        app: app,
        logicRuntime: logicRuntime,
        trackRenameMouseRuntime: mouseRecorder.runtime(canPost: false)
    )

    let result = await channel.execute(operation: "track.rename", params: ["index": "0", "name": "Track Beta"])
    #expect(!result.isSuccess)
    let obj = decodeAccessibilityJSON(result.message)
    #expect(obj["state"] as? String == "C")
    #expect(obj["error"] as? String == "post_event_denied")
    #expect(!(try #require(obj["write_attempted"] as? Bool)))
    #expect(obj["observed"] as? String == "Deluxe Classic")
    #expect(!session.editing)
    #expect(mouseRecorder.keyEvents.isEmpty)
    #expect(mouseRecorder.unicodeEvents.isEmpty)
}

@Test func testAccessibilityChannelAXBackedTrackSelectFailsWhenVerifiedSelectionSettlesElsewhere() async {
    let builder = FakeAXRuntimeBuilder()
    let app = builder.element(610)
    let window = builder.element(611)
    let trackList = builder.element(612)
    let firstHeader = builder.element(613)
    let secondHeader = builder.element(614)

    builder.setAttribute(app, kAXMainWindowAttribute as String, window)
    builder.setChildren(window, [trackList])
    builder.setAttribute(trackList, kAXRoleAttribute as String, kAXListRole as String)
    builder.setAttribute(trackList, kAXIdentifierAttribute as String, "Track Headers")
    builder.setChildren(trackList, [firstHeader, secondHeader])
    // v3.1.8 (Issue #7) — strict allTrackHeaders contract.
    builder.setAttribute(firstHeader, kAXRoleAttribute as String, kAXLayoutItemRole as String)
    builder.setAttribute(secondHeader, kAXRoleAttribute as String, kAXLayoutItemRole as String)
    builder.setAttribute(firstHeader, kAXTitleAttribute as String, "Track 1")
    builder.setAttribute(firstHeader, kAXSelectedAttribute as String, true)
    builder.setAttribute(secondHeader, kAXTitleAttribute as String, "Track 2")
    builder.setAttribute(secondHeader, kAXSelectedAttribute as String, false)
    // #1600: track.select reads Logic's focus first and refuses when an editor cannot be ruled out.
    builder.setAttribute(app, kAXFocusedUIElementAttribute as String, trackList)

    let channel = makeAXBackedAccessibilityChannel(builder: builder, app: app)
    let selectResult = await channel.execute(operation: "track.select", params: ["index": "1"])
    // v3.1.0 (Ralph-2 / P2-2) — Honest Contract: mismatch-after-retry is
    // State B with `readback_mismatch`, not `retry_exhausted`. The envelope
    // stays success:true so clients branch on `verified`; `readback_mismatch`
    // tells the caller that a different index was observed (vs.
    // `retry_exhausted` which would mean read-back metadata never appeared).
    // `observed` carries the index Logic actually committed.
    #expect(selectResult.isSuccess)
    let obj = try! JSONSerialization.jsonObject(
        with: Data(selectResult.message.utf8), options: []
    ) as! [String: Any]
    #expect((obj["success"] as? Bool)!)
    #expect(!((obj["verified"] as? Bool)!))
    #expect(obj["reason"] as? String == "readback_mismatch")
    #expect(obj["requested"] as? Int == 1)
    #expect(obj["observed"] as? Int == 0)
}

@Test func testAccessibilityChannelSetInstrumentReturnsTargetAndPatchVerificationMetadata() async {
    let fixture = makeSetInstrumentFixture()
    let logicRuntime = fixture.builder.makeLogicRuntime(
        appElement: fixture.app,
        // The AXPress handler below owns the selected-header transition.
        setAttributeHandler: { element, attribute, value in
            guard attribute != kAXSelectedChildrenAttribute as String,
                  attribute != kAXSelectedAttribute as String else { return false }
            fixture.builder.setAttribute(element, attribute, value)
            return true
        },
        performActionHandler: { element, action in
            guard action == kAXPressAction as String else { return true }
            if element == fixture.secondHeader {
                fixture.builder.setAttribute(fixture.firstHeader, kAXSelectedAttribute as String, false)
                fixture.builder.setAttribute(fixture.secondHeader, kAXSelectedAttribute as String, true)
            }
            return true
        }
    )
    let channel = makeAXBackedAccessibilityChannel(
        builder: fixture.builder,
        app: fixture.app,
        logicRuntime: logicRuntime
    )

    let result = await channel.execute(
        operation: "track.set_instrument",
        params: ["index": "1", "path": "Bass/Sub Bass"]
    )

    #expect(result.isSuccess)
    let obj = decodeAccessibilityJSON(result.message)
    #expect((obj["verified"] as? Bool)!)
    #expect(obj["requested_patch_name"] as? String == "Sub Bass")
    #expect(obj["requested_path"] as? String == "Bass/Sub Bass")
    #expect(obj["observed_patch_name"] as? String == "Sub Bass")
    #expect(obj["target_track_index"] as? Int == 1)
    #expect(obj["target_track_name"] as? String == "Bass Track")
    #expect((obj["target_track_selection_verified"] as? Bool)!)
    #expect(obj["target_track_selection_reason"] as? String == "verified")
    #expect(obj["target_track_selection_observed_index"] as? Int == 1)
    #expect(obj["target_track_selection_verify_source"] as? String == "ax_selected")
    #expect(obj["verify_source"] as? String == "library_selected_children")
    #expect(obj["readback_state"] as? String == "verified")
}

@Test func testAccessibilityChannelSetInstrumentTrimsLibraryReadbackPadding() async {
    let fixture = makeSetInstrumentFixture()
    fixture.builder.setAttribute(fixture.preset, kAXValueAttribute as String, "Sub Bass ")
    let logicRuntime = fixture.builder.makeLogicRuntime(
        appElement: fixture.app,
        // AXPress owns selection; other writes retain the default fake behavior.
        setAttributeHandler: { element, attribute, value in
            guard attribute != kAXSelectedChildrenAttribute as String,
                  attribute != kAXSelectedAttribute as String else { return false }
            fixture.builder.setAttribute(element, attribute, value)
            return true
        },
        performActionHandler: { element, action in
            guard action == kAXPressAction as String else { return true }
            if element == fixture.secondHeader {
                fixture.builder.setAttribute(fixture.firstHeader, kAXSelectedAttribute as String, false)
                fixture.builder.setAttribute(fixture.secondHeader, kAXSelectedAttribute as String, true)
            }
            return true
        }
    )
    let channel = makeAXBackedAccessibilityChannel(
        builder: fixture.builder,
        app: fixture.app,
        logicRuntime: logicRuntime
    )

    let result = await channel.execute(
        operation: "track.set_instrument",
        params: ["index": "1", "path": "Bass/Sub Bass"]
    )

    #expect(result.isSuccess)
    let obj = decodeAccessibilityJSON(result.message)
    #expect((obj["verified"] as? Bool)!)
    #expect(obj["requested_patch_name"] as? String == "Sub Bass")
    #expect(obj["observed_patch_name"] as? String == "Sub Bass")
    #expect(obj["readback_state"] as? String == "verified")
}

@Test func testAccessibilityChannelSetInstrumentFailsClosedWhenTrackSelectionIsUnverified() async {
    let fixture = makeSetInstrumentFixture()
    let channel = makeAXBackedAccessibilityChannel(builder: fixture.builder, app: fixture.app)

    let result = await channel.execute(
        operation: "track.set_instrument",
        params: ["index": "1", "path": "Bass/Sub Bass"]
    )

    #expect(!result.isSuccess)
    let obj = decodeAccessibilityJSON(result.message)
    #expect(obj["error"] as? String == "track_selection_failed")
    #expect(obj["requested_patch_name"] as? String == "Sub Bass")
    #expect(obj["requested_path"] as? String == "Bass/Sub Bass")
    #expect(obj["target_track_index"] as? Int == 1)
    #expect(obj["target_track_name"] as? String == "Bass Track")
    #expect(!((obj["target_track_selection_verified"] as? Bool)!))
    #expect(obj["target_track_selection_reason"] as? String == "readback_mismatch")
    #expect(obj["target_track_selection_observed_index"] as? Int == 0)
    #expect(obj["target_track_selection_verify_source"] as? String == "ax_selected")
    #expect(!fixture.builder.actionCalls.map(\.elementID).contains(fixture.builder.elementID(fixture.category)))
    #expect(!fixture.builder.actionCalls.map(\.elementID).contains(fixture.builder.elementID(fixture.preset)))
}

// MARK: - #131/#135/#141 set_instrument hardening (deterministic guards)

@Test func testSetInstrumentPermissionRefusalIsTerminalBeforeAnyUIAction() async throws {
    let fixture = makeSetInstrumentFixture()
    let activationCalls = CallCounter()
    let openCalls = CallCounter()
    let resolveCalls = CallCounter()

    let result = await AccessibilityChannel.setTrackInstrument(
        params: ["index": "1", "path": "Bass/Sub Bass"],
        runtime: fixture.builder.makeLogicRuntime(appElement: fixture.app),
        staging: AccessibilityChannel.LibraryPanelStaging(
            isPanelOpen: { _ in true },
            openPanel: { _ in openCalls.inc() },
            resolvePath: { _ in resolveCalls.inc(); return true }
        ),
        canPostEvents: { false },
        activateLogicPro: { activationCalls.inc(); return true }
    )

    #expect(!result.isSuccess)
    let obj = decodeAccessibilityJSON(result.message)
    #expect(obj["error"] as? String == "permission_denied")
    #expect(obj["operation"] as? String == "track.set_instrument")
    #expect(obj["precondition"] as? String == "event_post_permission_unavailable")
    #expect(obj["target_track_index"] as? Int == 1)
    #expect(obj["target_track_name"] as? String == "Bass Track")
    #expect(obj["events_posted"] as? Int == 0)
    let writeAttempted = try #require(obj["write_attempted"] as? Bool)
    #expect(!writeAttempted)
    let safeToRetry = try #require(obj["safe_to_retry"] as? Bool)
    #expect(!safeToRetry)
    let automaticAttemptsExhausted = try #require(obj["automatic_permission_attempts_exhausted"] as? Bool)
    #expect(automaticAttemptsExhausted)
    let terminal = try #require(obj["terminal"] as? Bool)
    #expect(terminal)
    #expect(obj["terminal_scope"] as? String == "mcp_request_only")
    let humanInterventionRequired = try #require(obj["human_intervention_required"] as? Bool)
    #expect(!humanInterventionRequired)
    #expect(obj["human_intervention_requests"] as? Int == 0)
    #expect(obj["human_dependent_transitions"] as? Int == 0)
    let hint = try #require(obj["hint"] as? String)
    #expect(!hint.localizedCaseInsensitiveContains("grant"))
    #expect(!hint.localizedCaseInsensitiveContains("retry"))
    #expect(activationCalls.count == 0)
    #expect(fixture.builder.actionCalls.isEmpty)
    #expect(openCalls.count == 0)
    #expect(resolveCalls.count == 0)
}

/// Build a set_instrument fixture whose target track (index 1) carries a
/// GM Device signal so `inferTrackType` classifies it as `.externalMIDI`.
/// The library browser is present (panel "open") so the type guard — which
/// runs BEFORE the panel guard — is what fires.
private func makeGMDeviceTargetFixture() -> (builder: FakeAXRuntimeBuilder, app: AXUIElement) {
    let fixture = makeSetInstrumentFixture()
    // Re-label the second header (target index 1) as a GM Device strip. The
    // live SMF-open path names these "GM Device N"; the AX header value is the
    // type signal `inferTrackType` reads.
    fixture.builder.setAttribute(fixture.secondHeader, kAXTitleAttribute as String, "GM Device 5")
    fixture.builder.setAttribute(fixture.secondHeader, kAXDescriptionAttribute as String, "GM Device 5")
    // Also retitle its name static-text child so the readback name matches.
    let secondName = fixture.builder.element(20_006)
    fixture.builder.setAttribute(secondName, kAXValueAttribute as String, "GM Device 5")
    return (fixture.builder, fixture.app)
}

@Test func testSetInstrumentGMDeviceTargetReturnsUnsupportedTrackType() async throws {
    let fixture = makeGMDeviceTargetFixture()
    let secondHeader = fixture.builder.element(20_005)
    let firstHeader = fixture.builder.element(20_003)
    // Selection ladder must commit so the type guard (which runs after
    // selection verification) is reached: mark the target selected on AXPress.
    let runtimeWithSelect = fixture.builder.makeLogicRuntime(
        appElement: fixture.app,
        // Selection is modeled by AXPress below, not an inert accepted setter.
        setAttributeHandler: { _, attribute, _ in
            attribute != kAXSelectedChildrenAttribute as String
                && attribute != kAXSelectedAttribute as String
        },
        performActionHandler: { element, action in
            guard action == kAXPressAction as String else { return true }
            if element == secondHeader {
                fixture.builder.setAttribute(firstHeader, kAXSelectedAttribute as String, false)
                fixture.builder.setAttribute(secondHeader, kAXSelectedAttribute as String, true)
            }
            return true
        }
    )
    let result = await AccessibilityChannel.setTrackInstrument(
        params: ["index": "1", "path": "Electric Piano/Deluxe Classic"],
        runtime: runtimeWithSelect,
        staging: AccessibilityChannel.LibraryPanelStaging(
            isPanelOpen: { _ in true },
            openPanel: { _ in },
            resolvePath: { _ in nil }
        ),
        canPostEvents: { true }
    )

    #expect(!result.isSuccess)
    let obj = decodeAccessibilityJSON(result.message)
    #expect(obj["error"] as? String == "unsupported_track_type")
    #expect(obj["observed_track_type"] as? String == "external_midi")
    #expect(obj["precondition"] as? String == "wrong_target_type")
    let hint = try #require(obj["hint"] as? String)
    #expect(hint.contains("GM Device"))
    // The misleading legacy error MUST NOT be what we returned.
    #expect(obj["error"] as? String != "ax_write_failed")
}

@Test func testSetInstrumentPanelClosedReturnsLibraryPanelUnavailable() async throws {
    // Standard fixture: target index 1 is a plain track (`.unknown` type), so
    // the type guard passes and the panel precondition is what fires. Force the
    // panel closed and make auto-open a no-op so it stays closed.
    let fixture = makeSetInstrumentFixture()
    let logicRuntime = fixture.builder.makeLogicRuntime(
        appElement: fixture.app,
        // Selection is modeled by AXPress below, not an inert accepted setter.
        setAttributeHandler: { _, attribute, _ in
            attribute != kAXSelectedChildrenAttribute as String
                && attribute != kAXSelectedAttribute as String
        },
        performActionHandler: { element, action in
            guard action == kAXPressAction as String else { return true }
            if element == fixture.secondHeader {
                fixture.builder.setAttribute(fixture.firstHeader, kAXSelectedAttribute as String, false)
                fixture.builder.setAttribute(fixture.secondHeader, kAXSelectedAttribute as String, true)
            }
            return true
        }
    )

    let openAttempted = LockedFlag()
    let result = await AccessibilityChannel.setTrackInstrument(
        params: ["index": "1", "path": "Bass/Sub Bass"],
        runtime: logicRuntime,
        staging: AccessibilityChannel.LibraryPanelStaging(
            isPanelOpen: { _ in false },          // panel never open
            openPanel: { _ in openAttempted.set() }, // auto-open is a no-op
            resolvePath: { _ in nil }
        ),
        canPostEvents: { true }
    )

    #expect(!result.isSuccess)
    let obj = decodeAccessibilityJSON(result.message)
    #expect(obj["error"] as? String == "library_panel_unavailable")
    #expect(obj["precondition"] as? String == "panel_closed")
    #expect(obj["recovery_attempted"] as? String == "open_panel")
    let humanInterventionRequired = try #require(obj["human_intervention_required"] as? Bool)
    #expect(!humanInterventionRequired)
    let terminal = try #require(obj["terminal"] as? Bool)
    #expect(terminal)
    #expect(obj["terminal_scope"] as? String == "mcp_request_only")
    #expect(obj["human_intervention_requests"] as? Int == 0)
    #expect(obj["human_dependent_transitions"] as? Int == 0)
    let hint = try #require(obj["hint"] as? String)
    #expect(hint.contains("automatic open"))
    #expect(hint.contains("terminated"))
    #expect(!hint.contains("Open Library"))
    #expect(!hint.contains("retry"))
    // Auto-open must have been attempted before failing closed.
    #expect(openAttempted.value)
    // Must NOT be the misleading legacy error.
    #expect(obj["error"] as? String != "ax_write_failed")
}

@Test func testSetInstrumentPathNotInCacheReturnsPathNotInLibrary() async throws {
    // Panel open, target type OK, but the injected cache resolver reports the
    // path is ABSENT → terminal precondition `path_not_in_library` (NOT a nav
    // attempt, NOT ax_write_failed).
    let fixture = makeSetInstrumentFixture()
    let logicRuntime = fixture.builder.makeLogicRuntime(
        appElement: fixture.app,
        // Selection is modeled by AXPress below, not an inert accepted setter.
        setAttributeHandler: { _, attribute, _ in
            attribute != kAXSelectedChildrenAttribute as String
                && attribute != kAXSelectedAttribute as String
        },
        performActionHandler: { element, action in
            guard action == kAXPressAction as String else { return true }
            if element == fixture.secondHeader {
                fixture.builder.setAttribute(fixture.firstHeader, kAXSelectedAttribute as String, false)
                fixture.builder.setAttribute(fixture.secondHeader, kAXSelectedAttribute as String, true)
            }
            return true
        }
    )

    let result = await AccessibilityChannel.setTrackInstrument(
        params: ["index": "1", "path": "Bass/Totally Fake Patch"],
        runtime: logicRuntime,
        staging: AccessibilityChannel.LibraryPanelStaging(
            isPanelOpen: { _ in true },
            openPanel: { _ in },
            resolvePath: { _ in false }   // cache says: path does not exist
        ),
        canPostEvents: { true }
    )

    #expect(!result.isSuccess)
    let obj = decodeAccessibilityJSON(result.message)
    #expect(obj["error"] as? String == "path_not_in_library")
    #expect(obj["precondition"] as? String == "missing_path")
    #expect(obj["next_machine_action"] as? String == "logic_tracks.scan_library")
    let humanInterventionRequired = try #require(obj["human_intervention_required"] as? Bool)
    #expect(!humanInterventionRequired)
    let terminal = try #require(obj["terminal"] as? Bool)
    #expect(terminal)
    #expect(obj["terminal_scope"] as? String == "mcp_request_only")
    #expect(obj["human_intervention_requests"] as? Int == 0)
    #expect(obj["human_dependent_transitions"] as? Int == 0)
    let hint = obj["hint"] as? String ?? ""
    #expect(hint.contains("terminated"))
    #expect(!hint.contains("Run scan_library"))
    #expect(!hint.contains("pick"))
    #expect(obj["error"] as? String != "ax_write_failed")
}

@Test func testSetInstrumentPanelMissRefusesEvenWhenDiskCacheHasPath() async throws {
    let fixture = makeSetInstrumentFixture()
    let logicRuntime = fixture.builder.makeLogicRuntime(
        appElement: fixture.app,
        // Selection is modeled by AXPress below, not an inert accepted setter.
        setAttributeHandler: { _, attribute, _ in
            attribute != kAXSelectedChildrenAttribute as String
                && attribute != kAXSelectedAttribute as String
        },
        performActionHandler: { element, action in
            guard action == kAXPressAction as String else { return true }
            if element == fixture.secondHeader {
                fixture.builder.setAttribute(fixture.firstHeader, kAXSelectedAttribute as String, false)
                fixture.builder.setAttribute(fixture.secondHeader, kAXSelectedAttribute as String, true)
            }
            return true
        }
    )
    let channel = makeAXBackedAccessibilityChannel(
        builder: fixture.builder,
        app: fixture.app,
        logicRuntime: logicRuntime
    )
    await channel.seedLastScanForTest(
        makeInstrumentCacheRoot(preset: "Panel Only"), source: "panel"
    )
    await channel.seedLastScanForTest(
        makeInstrumentCacheRoot(preset: "Disk Only"), source: "disk"
    )

    let result = await channel.execute(
        operation: "track.set_instrument",
        params: ["index": "1", "path": "Bass/Disk Only"]
    )

    let isFailure = !result.isSuccess
    #expect(isFailure)
    let obj = try #require(JSONSerialization.jsonObject(
        with: Data(result.message.utf8)
    ) as? [String: Any])
    let error = try #require(obj["error"] as? String)
    let isPathNotInLibrary = error == "path_not_in_library"
    #expect(isPathNotInLibrary)
    let precondition = try #require(obj["precondition"] as? String)
    let isMissingPathPrecondition = precondition == "missing_path"
    #expect(isMissingPathPrecondition)
    let actionElementIDs = fixture.builder.actionCalls.map(\.elementID)
    let categoryWasNotNavigated = !actionElementIDs.contains(
        fixture.builder.elementID(fixture.category)
    )
    #expect(categoryWasNotNavigated)
    let presetWasNotNavigated = !actionElementIDs.contains(
        fixture.builder.elementID(fixture.preset)
    )
    #expect(presetWasNotNavigated)
}

@Test func testSetInstrumentFolderPathFailsClosedBeforeAXNav() async throws {
    let fixture = makeSetInstrumentFixture()
    fixture.builder.setAttribute(fixture.category, kAXValueAttribute as String, "Synthesizer")
    fixture.builder.setAttribute(fixture.preset, kAXValueAttribute as String, "Bass")
    let logicRuntime = fixture.builder.makeLogicRuntime(
        appElement: fixture.app,
        // Selection is modeled by AXPress below, not an inert accepted setter.
        setAttributeHandler: { _, attribute, _ in
            attribute != kAXSelectedChildrenAttribute as String
                && attribute != kAXSelectedAttribute as String
        },
        performActionHandler: { element, action in
            guard action == kAXPressAction as String else { return true }
            if element == fixture.secondHeader {
                fixture.builder.setAttribute(fixture.firstHeader, kAXSelectedAttribute as String, false)
                fixture.builder.setAttribute(fixture.secondHeader, kAXSelectedAttribute as String, true)
            }
            return true
        }
    )

    let result = await AccessibilityChannel.setTrackInstrument(
        params: ["index": "1", "path": "Synthesizer/Bass"],
        runtime: logicRuntime,
        staging: AccessibilityChannel.LibraryPanelStaging(
            isPanelOpen: { _ in true },
            openPanel: { _ in },
            resolvePathKind: { _ in .folder },
            resolvePath: { _ in true }
        ),
        canPostEvents: { true }
    )

    #expect(!result.isSuccess)
    let obj = decodeAccessibilityJSON(result.message)
    #expect(obj["error"] as? String == "folder_not_preset")
    #expect(obj["precondition"] as? String == "folder_path")
    #expect(obj["requested_path"] as? String == "Synthesizer/Bass")
    #expect(obj["next_machine_action"] as? String == "logic_tracks.scan_library")
    let humanInterventionRequired = try #require(obj["human_intervention_required"] as? Bool)
    #expect(!humanInterventionRequired)
    let terminal = try #require(obj["terminal"] as? Bool)
    #expect(terminal)
    #expect(obj["terminal_scope"] as? String == "mcp_request_only")
    #expect(obj["human_intervention_requests"] as? Int == 0)
    #expect(obj["human_dependent_transitions"] as? Int == 0)
    let hint = obj["hint"] as? String ?? ""
    #expect(hint.contains("terminated"))
    #expect(!hint.contains("Pick"))
    #expect(!fixture.builder.actionCalls.map(\.elementID).contains(fixture.builder.elementID(fixture.category)))
    #expect(!fixture.builder.actionCalls.map(\.elementID).contains(fixture.builder.elementID(fixture.preset)))
}

@Test func testLibraryPanelOpenUsesAXViewLibraryMenu() async {
    let builder = FakeAXRuntimeBuilder()
    let app = builder.element(30_000)
    let menuBar = builder.element(30_001)
    let viewMenu = builder.element(30_002)
    let libraryItem = builder.element(30_003)

    builder.setAttribute(app, kAXMenuBarAttribute as String, menuBar)
    builder.setChildren(menuBar, [viewMenu])
    builder.setAttribute(viewMenu, kAXTitleAttribute as String, "View")
    builder.setChildren(viewMenu, [libraryItem])
    builder.setAttribute(libraryItem, kAXRoleAttribute as String, kAXMenuItemRole as String)
    builder.setAttribute(libraryItem, kAXTitleAttribute as String, "Show Library")

    final class MenuClickBox: @unchecked Sendable { var clicked = false }
    let menuClick = MenuClickBox()
    let runtime = builder.makeLogicRuntime(
        appElement: app,
        setAttributeHandler: nil,
        performActionHandler: { element, action in
            if builder.elementID(element) == builder.elementID(libraryItem),
               action == kAXPressAction as String {
                menuClick.clicked = true
            }
            return true
        }
    )

    await AccessibilityChannel.openLibraryPanelViaKeyCommand(runtime: runtime)

    #expect(menuClick.clicked)
}

@Test func testSetInstrumentReopensPanelLeftClosedByFailedNav() async {
    // #222 — a failed finder-column navigation can leave the Library panel
    // closed, poisoning the NEXT set_instrument with a `library_panel_unavailable`
    // it did not cause. After a nav failure the panel must be re-staged to a
    // known-open baseline. Panel is open at the precondition, "closed" by the
    // failed nav, then re-opened on the failure path.
    let fixture = makeSetInstrumentFixture()
    let logicRuntime = fixture.builder.makeLogicRuntime(
        appElement: fixture.app,
        // Selection is modeled by AXPress below, not an inert accepted setter.
        setAttributeHandler: { _, attribute, _ in
            attribute != kAXSelectedChildrenAttribute as String
                && attribute != kAXSelectedAttribute as String
        },
        performActionHandler: { element, action in
            guard action == kAXPressAction as String else { return true }
            if element == fixture.secondHeader {
                fixture.builder.setAttribute(fixture.firstHeader, kAXSelectedAttribute as String, false)
                fixture.builder.setAttribute(fixture.secondHeader, kAXSelectedAttribute as String, true)
            }
            return true
        }
    )
    let panelOpen = SequencedBool([true, false, true]) // precondition→open, restage-check→closed, post-open→open
    let openCalls = CallCounter()
    let result = await AccessibilityChannel.setTrackInstrument(
        params: ["index": "1", "path": "Bass/Nonexistent Preset"],
        runtime: logicRuntime,
        staging: AccessibilityChannel.LibraryPanelStaging(
            isPanelOpen: { _ in panelOpen.next() },
            openPanel: { _ in openCalls.inc() },
            resolvePath: { _ in true }   // cache says the path exists → attempt nav
        ),
        canPostEvents: { true }
    )

    #expect(!result.isSuccess)
    let obj = decodeAccessibilityJSON(result.message)
    // The path genuinely didn't resolve → deterministic ax_write_failed.
    #expect(obj["error"] as? String == "ax_write_failed")
    #expect(obj["precondition"] as? String == "library_nav_failed")
    // No-drift guarantee: the panel was re-staged and is left open.
    #expect((obj["panel_restaged_after_failure"] as? Bool)!)
    #expect((obj["panel_open_after_failure"] as? Bool)!)
    #expect(openCalls.count == 1)
}

@Test func testSetInstrumentNavFailureNeverRetogglesAnAlreadyOpenPanel() async {
    // #222 safety: the Library shortcut is a TOGGLE. When a failed nav leaves the panel still
    // open, the re-stage must NOT re-open it (which would toggle it shut). It
    // must be left open and openPanel must never be called.
    let fixture = makeSetInstrumentFixture()
    let logicRuntime = fixture.builder.makeLogicRuntime(
        appElement: fixture.app,
        // Selection is modeled by AXPress below, not an inert accepted setter.
        setAttributeHandler: { _, attribute, _ in
            attribute != kAXSelectedChildrenAttribute as String
                && attribute != kAXSelectedAttribute as String
        },
        performActionHandler: { element, action in
            guard action == kAXPressAction as String else { return true }
            if element == fixture.secondHeader {
                fixture.builder.setAttribute(fixture.firstHeader, kAXSelectedAttribute as String, false)
                fixture.builder.setAttribute(fixture.secondHeader, kAXSelectedAttribute as String, true)
            }
            return true
        }
    )
    let openCalls = CallCounter()
    let result = await AccessibilityChannel.setTrackInstrument(
        params: ["index": "1", "path": "Bass/Nonexistent Preset"],
        runtime: logicRuntime,
        staging: AccessibilityChannel.LibraryPanelStaging(
            isPanelOpen: { _ in true },   // panel stays open throughout
            openPanel: { _ in openCalls.inc() },
            resolvePath: { _ in true }
        ),
        canPostEvents: { true }
    )

    #expect(!result.isSuccess)
    let obj = decodeAccessibilityJSON(result.message)
    #expect(obj["error"] as? String == "ax_write_failed")
    #expect(!((obj["panel_restaged_after_failure"] as? Bool)!))
    #expect((obj["panel_open_after_failure"] as? Bool)!)
    #expect(openCalls.count == 0, "must never re-toggle an already-open panel shut")
}

private final class SequencedBool: @unchecked Sendable {
    private let lock = NSLock()
    private let seq: [Bool]
    private var idx = 0
    init(_ seq: [Bool]) { self.seq = seq }
    func next() -> Bool {
        lock.lock(); defer { lock.unlock() }
        let value = idx < seq.count ? seq[idx] : (seq.last ?? false)
        idx += 1
        return value
    }
}

private final class CallCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var n = 0
    func inc() { lock.lock(); n += 1; lock.unlock() }
    var count: Int { lock.lock(); defer { lock.unlock() }; return n }
}

private final class LockedFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var flag = false
    func set() { lock.lock(); flag = true; lock.unlock() }
    var value: Bool { lock.lock(); defer { lock.unlock() }; return flag }
}

@Test func testAccessibilityChannelAXBackedTrackErrorPaths() async {
    let emptyBuilder = FakeAXRuntimeBuilder()
    let emptyApp = emptyBuilder.element(220)
    let emptyWindow = emptyBuilder.element(221)
    emptyBuilder.setAttribute(emptyApp, kAXMainWindowAttribute as String, emptyWindow)
    let emptyChannel = makeAXBackedAccessibilityChannel(builder: emptyBuilder, app: emptyApp)

    let noHeaders = await emptyChannel.execute(operation: "track.get_tracks", params: [:])
    // No rail was observed: this cannot establish a successfully read empty project.
    #expect(!noHeaders.isSuccess)
    #expect(noHeaders.message.contains("Track population unavailable"))

    let emptyRail = emptyBuilder.element(222)
    emptyBuilder.setAttribute(emptyRail, kAXRoleAttribute as String, kAXListRole as String)
    emptyBuilder.setAttribute(emptyRail, kAXIdentifierAttribute as String, "Track Headers")
    emptyBuilder.setChildren(emptyRail, [])
    emptyBuilder.setChildren(emptyWindow, [emptyRail])
    let observedEmpty = await emptyChannel.execute(operation: "track.get_tracks", params: [:])
    #expect(observedEmpty.isSuccess)
    #expect(observedEmpty.message == "[]")

    let builder = FakeAXRuntimeBuilder()
    let app = builder.element(230)
    let window = builder.element(231)
    let trackList = builder.element(232)
    let header = builder.element(233)

    builder.setAttribute(app, kAXMainWindowAttribute as String, window)
    builder.setChildren(window, [trackList])
    // #1600: track.select reads Logic's focus first and refuses when an editor cannot be ruled out.
    builder.setAttribute(app, kAXFocusedUIElementAttribute as String, trackList)
    builder.setAttribute(trackList, kAXRoleAttribute as String, kAXListRole as String)
    builder.setAttribute(trackList, kAXIdentifierAttribute as String, "Track Headers")
    builder.setChildren(trackList, [header])
    // v3.1.8 (Issue #7) — strict allTrackHeaders contract.
    builder.setAttribute(header, kAXRoleAttribute as String, kAXLayoutItemRole as String)
    builder.setAttribute(header, kAXTitleAttribute as String, "Track 1")

    let channel = makeAXBackedAccessibilityChannel(builder: builder, app: app)

    let noSelectedTrack = await channel.execute(operation: "track.get_selected", params: [:])
    #expect(!noSelectedTrack.isSuccess)
    #expect(noSelectedTrack.message.contains("No track is currently selected"))

    let invalidSelect = await channel.execute(operation: "track.select", params: [:])
    #expect(!invalidSelect.isSuccess)
    #expect(invalidSelect.message.contains("Missing or invalid 'index'"))

    let missingTrack = await channel.execute(operation: "track.select", params: ["index": "4"])
    #expect(!missingTrack.isSuccess)
    #expect(missingTrack.message.contains("Track at index 4 not found"))

    // A readable focus that is no text editor (the track list), so the mute reaches its lookup.
    builder.setAttribute(app, kAXFocusedUIElementAttribute as String, trackList)
    let missingMute = await channel.execute(operation: "track.set_mute", params: ["index": "0"])
    #expect(!missingMute.isSuccess)
    #expect(missingMute.message.contains("Cannot find Mute button"))

    let missingRenameMenu = await channel.execute(operation: "track.rename", params: ["index": "0", "name": "Lead"])
    #expect(!missingRenameMenu.isSuccess)
    #expect(missingRenameMenu.message.contains("\"error\":\"element_not_found\""))
    #expect(missingRenameMenu.message.contains("Track > Rename Track menu item not found"))

    let missingRenameParams = await channel.execute(operation: "track.rename", params: ["index": "0"])
    #expect(!missingRenameParams.isSuccess)
    #expect(missingRenameParams.message.contains("\"error\":\"invalid_params\""))
    #expect(missingRenameParams.message.contains("track.rename requires 'index'"))

    let failingRuntime = builder.makeLogicRuntime(
        appElement: app,
        // This failure fixture rejects setters as well as AXPress.
        setAttributeHandler: { _, _, _ in false },
        performActionHandler: { _, _ in false }
    )
    let failingChannel = makeAXBackedAccessibilityChannel(builder: builder, app: app, logicRuntime: failingRuntime)

    let selectFailure = await failingChannel.execute(operation: "track.select", params: ["index": "0"])
    #expect(!selectFailure.isSuccess)
    #expect(selectFailure.message.contains("\"error\":\"ax_write_failed\""))
    #expect(selectFailure.message.contains("\"write_attempted\":true"))
    #expect(selectFailure.message.contains("\"fallback_unsafe\":true"))
    #expect(selectFailure.message.contains("\"safe_to_retry\":false"))
    #expect(selectFailure.message.contains("\"terminal\":true"))
    #expect(selectFailure.message.contains("\"human_intervention_required\":false"))

    let soloButton = builder.element(234)
    builder.setChildren(header, [soloButton])
    builder.setAttribute(soloButton, kAXRoleAttribute as String, kAXButtonRole as String)
    builder.setAttribute(soloButton, kAXDescriptionAttribute as String, "Solo Track 1")
    builder.setAttribute(app, kAXFocusedUIElementAttribute as String, trackList)
    builder.setAttribute(header, kAXSelectedAttribute as String, true)

    let soloFailure = await failingChannel.execute(operation: "track.set_solo", params: ["index": "0"])
    #expect(!soloFailure.isSuccess)
    #expect(soloFailure.message.contains("\"error\":\"ax_write_failed\""))
    #expect(soloFailure.message.contains("\"state\":\"C\""))
}

@Test func testAccessibilityChannelAXBackedMixerAndProjectDefaultsUseFakeAXTree() async throws {
    let builder = FakeAXRuntimeBuilder()
    let app = builder.element(300)
    let window = builder.element(301)
    let mixer = builder.element(302)
    let strip = builder.element(303)
    let fader = builder.element(304)
    let pan = builder.element(305)

    builder.setAttribute(app, kAXMainWindowAttribute as String, window)
    builder.setAttribute(window, kAXTitleAttribute as String, "Song.logicx")
    builder.setAttribute(mixer, kAXRoleAttribute as String, kAXGroupRole as String)
    builder.setAttribute(mixer, kAXIdentifierAttribute as String, "Mixer")
    // A readable physical strip exposes its role. Missing role is acquisition
    // failure, not permission to publish a shifted strip population.
    builder.setRole(strip, kAXLayoutItemRole as String)
    builder.setChildren(mixer, [strip])
    builder.setChildren(strip, [fader, pan])
    // Named, because Logic names them. This fixture carried role and value only, so the strip
    // fader was found by the positional fallback that #290's atlas adoption removes — and
    // `--probe-selection-census` measures a real strip at two sliders with ONE surviving the
    // discriminator, so an unnamed pair is not the tree Logic produces.
    builder.setAttribute(fader, kAXRoleAttribute as String, kAXSliderRole as String)
    builder.setAttribute(fader, kAXDescriptionAttribute as String, "Volume")
    builder.setAttribute(fader, kAXValueAttribute as String, 0.8)
    builder.setAttribute(pan, kAXRoleAttribute as String, kAXSliderRole as String)
    builder.setAttribute(pan, kAXDescriptionAttribute as String, "Pan")
    builder.setAttribute(pan, kAXValueAttribute as String, -0.25)
    // #107: writes target the per-track header fader/pan, not the mixer strip.
    let headerControls = attachTrackHeaderRail(
        builder, window: window, siblings: [mixer], baseID: 3_040,
        volume: (value: 173, min: 0, max: 233),
        pan: (value: 64, min: 0, max: 127)
    )

    let channel = makeAXBackedAccessibilityChannel(
        builder: builder, app: app, logicRuntime: nudgeResponsiveLogicRuntime(builder, app: app)
    )
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601

    let mixerResult = await channel.execute(operation: "mixer.get_state", params: [:])
    #expect(mixerResult.isSuccess)
    let strips = try decoder.decode([ChannelStripState].self, from: Data(mixerResult.message.utf8))
    #expect(strips.count == 1)
    #expect(strips[0].volume == 0.8)
    #expect(strips[0].pan == -0.25)

    let stripResult = await channel.execute(operation: "mixer.get_channel_strip", params: ["index": "0"])
    #expect(stripResult.isSuccess)
    let stripState = try decoder.decode(ChannelStripState.self, from: Data(stripResult.message.utf8))
    #expect(stripState.trackIndex == 0)

    let volumeResult = await channel.execute(operation: "mixer.set_volume", params: ["index": "0", "value": "0.5"])
    #expect(volumeResult.isSuccess)
    let volumeObj = decodeAccessibilityJSON(volumeResult.message)
    #expect((volumeObj["success"] as? Bool)!)
    #expect((volumeObj["verified"] as? Bool)!)
    #expect(volumeObj["operation"] as? String == "mixer.set_volume")
    #expect(volumeObj["verify_source"] as? String == "ax_slider")
    // Nudge converges to the nearest ~10-raw-unit detent → observed within a detent of 0.5.
    #expect(abs((volumeObj["observed_after"] as? Double ?? -9) - 0.5) < 0.07)
    #expect((volumeObj["target_identity"] as? [String: Any])?["track_index"] as? Int == 0)

    let panResult = await channel.execute(operation: "mixer.set_pan", params: ["index": "0", "value": "-0.5"])
    #expect(panResult.isSuccess)
    let panObj = decodeAccessibilityJSON(panResult.message)
    #expect((panObj["success"] as? Bool)!)
    #expect((panObj["verified"] as? Bool)!)
    #expect(panObj["operation"] as? String == "mixer.set_pan")
    #expect(panObj["verify_source"] as? String == "ax_slider")
    #expect(abs((panObj["observed_after"] as? Double ?? -9) - (-0.5)) < 0.07)
    #expect((panObj["target_identity"] as? [String: Any])?["control"] as? String == "pan")
    _ = headerControls

    let projectResult = await channel.execute(operation: "project.get_info", params: [:])
    #expect(projectResult.isSuccess)
    let project = try decoder.decode(ProjectInfo.self, from: Data(projectResult.message.utf8))
    #expect(project.name == "Song.logicx")
}

@Test func testAccessibilityChannelMixerNormalizesLogic12SliderRanges() async throws {
    let builder = FakeAXRuntimeBuilder()
    let app = builder.element(390)
    let window = builder.element(391)
    let mixer = builder.element(392)
    let strip = builder.element(393)
    let fader = builder.element(394)
    let pan = builder.element(395)

    builder.setAttribute(app, kAXMainWindowAttribute as String, window)
    builder.setChildren(window, [mixer])
    builder.setAttribute(mixer, kAXRoleAttribute as String, "AXLayoutArea")
    builder.setAttribute(mixer, kAXDescriptionAttribute as String, "믹서")
    builder.setChildren(mixer, [strip])
    builder.setAttribute(strip, kAXRoleAttribute as String, kAXLayoutItemRole as String)
    builder.setChildren(strip, [fader, pan])

    builder.setAttribute(fader, kAXRoleAttribute as String, kAXSliderRole as String)
    builder.setAttribute(fader, kAXDescriptionAttribute as String, "볼륨 페이더")
    builder.setAttribute(fader, kAXValueAttribute as String, 70)
    builder.setAttribute(fader, kAXMinValueAttribute as String, 0)
    builder.setAttribute(fader, kAXMaxValueAttribute as String, 233)

    builder.setAttribute(pan, kAXRoleAttribute as String, kAXSliderRole as String)
    builder.setAttribute(pan, kAXDescriptionAttribute as String, "패닝")
    builder.setAttribute(pan, kAXValueAttribute as String, 0)
    builder.setAttribute(pan, kAXMinValueAttribute as String, -64)
    builder.setAttribute(pan, kAXMaxValueAttribute as String, 63)

    let channel = makeAXBackedAccessibilityChannel(builder: builder, app: app)
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601

    let mixerResult = await channel.execute(operation: "mixer.get_state", params: [:])
    #expect(mixerResult.isSuccess)
    let strips = try decoder.decode([ChannelStripState].self, from: Data(mixerResult.message.utf8))
    #expect(strips.count == 1)
    #expect(abs(strips[0].volume - 0.4) < 0.002)
    #expect(strips[0].pan == 0.0)

    let stripResult = await channel.execute(operation: "mixer.get_channel_strip", params: ["index": "0"])
    #expect(stripResult.isSuccess)
    let stripState = try decoder.decode(ChannelStripState.self, from: Data(stripResult.message.utf8))
    #expect(abs(stripState.volume - 0.4) < 0.002)
    #expect(stripState.pan == 0.0)
}

@Test func testAccessibilityChannelMixerWritesUseLogic12RawSliderRanges() async {
    // #107: writes are driven via the per-track header fader/pan with an
    // AXIncrement/AXDecrement nudge, then #973's one-raw AXValue fine phase.
    // The fake rail starts the volume fader at raw 173 (0...233) and
    // pan at the electrical center (64 of 0...127); the responsive runtime
    // moves each by ~10-raw-unit detents so the writer converges.
    let builder = FakeAXRuntimeBuilder()
    let app = builder.element(396)
    let window = builder.element(397)
    builder.setAttribute(app, kAXMainWindowAttribute as String, window)
    let controls = attachTrackHeaderRail(
        builder, window: window, siblings: [], baseID: 3_960,
        volume: (value: 173, min: 0, max: 233),
        pan: (value: 64, min: 0, max: 127)
    )
    let channel = makeAXBackedAccessibilityChannel(
        builder: builder, app: app, logicRuntime: nudgeResponsiveLogicRuntime(builder, app: app)
    )

    let volumeResult = await channel.execute(operation: "mixer.set_volume", params: ["index": "0", "value": "0.5"])
    #expect(volumeResult.isSuccess)
    let volumeObj = decodeAccessibilityJSON(volumeResult.message)
    #expect((volumeObj["verified"] as? Bool)!)
    #expect(volumeObj["write_method"] as? String == "ax_increment_decrement")
    #expect(abs((volumeObj["observed_after"] as? Double ?? -9) - 0.5) < 0.07)
    // The raw fader actually moved toward the 0.5 target detent (~raw 98).
    let faderRaw = (builder.attributeValue(controls.volume, kAXValueAttribute as String) as? NSNumber)?.doubleValue
        ?? (builder.attributeValue(controls.volume, kAXValueAttribute as String) as? Double) ?? -1
    #expect(faderRaw >= 90 && faderRaw <= 110, "fader raw should land near 98, got \(faderRaw)")

    let panResult = await channel.execute(operation: "mixer.set_pan", params: ["index": "0", "value": "-0.5"])
    #expect(panResult.isSuccess)
    let panObj = decodeAccessibilityJSON(panResult.message)
    #expect((panObj["verified"] as? Bool)!)
    #expect(abs((panObj["observed_after"] as? Double ?? -9) - (-0.5)) < 0.07)
}

@Test func testAccessibilityChannelMixerPopulatesAXPluginSlotsAndSource() async throws {
    let builder = FakeAXRuntimeBuilder()
    let app = builder.element(430)
    let window = builder.element(431)
    let mixer = builder.element(432)
    let strip = builder.element(433)
    let fader = builder.element(434)
    let pan = builder.element(435)
    let emptyAudioSlot = builder.element(436)
    let pluginGroup = builder.element(437)
    let bypass = builder.element(438)
    let open = builder.element(439)
    let menu = builder.element(440)

    builder.setAttribute(app, kAXMainWindowAttribute as String, window)
    builder.setChildren(window, [mixer])
    builder.setAttribute(mixer, kAXRoleAttribute as String, "AXLayoutArea")
    builder.setAttribute(mixer, kAXDescriptionAttribute as String, "Mixer")
    builder.setChildren(mixer, [strip])
    builder.setAttribute(strip, kAXRoleAttribute as String, kAXLayoutItemRole as String)
    builder.setChildren(strip, [fader, pan, emptyAudioSlot, pluginGroup])
    builder.setAttribute(fader, kAXRoleAttribute as String, kAXSliderRole as String)
    builder.setAttribute(fader, kAXDescriptionAttribute as String, "Volume Fader")
    builder.setAttribute(fader, kAXValueAttribute as String, 0.75)
    builder.setAttribute(pan, kAXRoleAttribute as String, kAXSliderRole as String)
    builder.setAttribute(pan, kAXDescriptionAttribute as String, "Pan")
    builder.setAttribute(pan, kAXValueAttribute as String, 0.0)

    builder.setAttribute(emptyAudioSlot, kAXRoleAttribute as String, kAXButtonRole as String)
    builder.setAttribute(emptyAudioSlot, kAXDescriptionAttribute as String, "오디오 플러그인")
    builder.setAttribute(emptyAudioSlot, kAXHelpAttribute as String, "오디오 이펙트 슬롯. 오디오 이펙트를 삽입합니다.")
    builder.setAttribute(emptyAudioSlot, kAXPositionAttribute as String, axPoint(100, 120))
    builder.setAttribute(emptyAudioSlot, kAXSizeAttribute as String, axSize(58, 18))

    builder.setAttribute(pluginGroup, kAXRoleAttribute as String, kAXGroupRole as String)
    builder.setAttribute(pluginGroup, kAXDescriptionAttribute as String, "Drum Machine Designer")
    // This is the fixture's audio insert, above its empty insert. Screen order
    // cannot be established from the deliberately reversed child enumeration.
    builder.setAttribute(pluginGroup, kAXPositionAttribute as String, axPoint(100, 100))
    builder.setAttribute(pluginGroup, kAXSizeAttribute as String, axSize(58, 18))
    builder.setChildren(pluginGroup, [bypass, open, menu])
    builder.setAttribute(bypass, kAXRoleAttribute as String, kAXCheckBoxRole as String)
    builder.setAttribute(bypass, kAXDescriptionAttribute as String, "바이패스")
    builder.setAttribute(bypass, kAXValueAttribute as String, 0)
    builder.setAttribute(open, kAXRoleAttribute as String, kAXButtonRole as String)
    builder.setAttribute(open, kAXDescriptionAttribute as String, "열기")
    builder.setAttribute(menu, kAXRoleAttribute as String, kAXButtonRole as String)
    builder.setAttribute(menu, kAXDescriptionAttribute as String, "목록")

    let channel = makeAXBackedAccessibilityChannel(builder: builder, app: app)
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601

    let mixerResult = await channel.execute(operation: "mixer.get_state", params: [:])
    #expect(mixerResult.isSuccess)
    #expect(mixerResult.message.contains("\"plugins_source\":\"ax\""))
    let strips = try decoder.decode([ChannelStripState].self, from: Data(mixerResult.message.utf8))
    try #require(strips.count == 1)
    #expect(strips[0].pluginsSource == "ax")
    try #require(strips[0].plugins.count == 1)
    #expect(strips[0].plugins[0].index == 0)
    #expect(strips[0].plugins[0].name == "Drum Machine Designer")
    #expect(!(strips[0].plugins[0].isBypassed))
}

@Test func testAccessibilityChannelInsertPluginRejectsOccupiedSlotBeforeMenuSelection() async {
    let builder = FakeAXRuntimeBuilder()
    let app = builder.element(450)
    let window = builder.element(451)
    let mixer = builder.element(452)
    let strip = builder.element(453)
    let pluginGroup = builder.element(454)
    let bypass = builder.element(455)
    let open = builder.element(456)
    let menu = builder.element(457)

    builder.setAttribute(app, kAXMainWindowAttribute as String, window)
    builder.setChildren(window, [mixer])
    builder.setAttribute(mixer, kAXRoleAttribute as String, "AXLayoutArea")
    builder.setAttribute(mixer, kAXDescriptionAttribute as String, "Mixer")
    builder.setChildren(mixer, [strip])
    builder.setAttribute(strip, kAXRoleAttribute as String, kAXLayoutItemRole as String)
    builder.setChildren(strip, [pluginGroup])
    builder.setAttribute(pluginGroup, kAXRoleAttribute as String, kAXGroupRole as String)
    builder.setAttribute(pluginGroup, kAXDescriptionAttribute as String, "Compressor")
    builder.setChildren(pluginGroup, [bypass, open, menu])
    builder.setAttribute(bypass, kAXRoleAttribute as String, kAXCheckBoxRole as String)
    builder.setAttribute(bypass, kAXDescriptionAttribute as String, "Bypass")
    builder.setAttribute(open, kAXRoleAttribute as String, kAXButtonRole as String)
    builder.setAttribute(open, kAXDescriptionAttribute as String, "Open")
    builder.setAttribute(menu, kAXRoleAttribute as String, kAXButtonRole as String)
    builder.setAttribute(menu, kAXDescriptionAttribute as String, "Menu")

    addPluginTrackAssociation(builder, window: window, strip: strip)
    builder.setAttribute(app, kAXWindowsAttribute as String, [window])
    let result = await AccessibilityChannel.defaultInsertPlugin(
        params: ["track": "0", "slot": "0", "plugin_name": "Gain"],
        runtime: builder.makeLogicRuntime(appElement: app),
        selectPlugin: { _, _, _, _ in
            Issue.record("occupied slot must fail before menu selection")
            return .selected(.pressed(leaf: "Stereo"))
        }
    )

    #expect(!result.isSuccess)
    #expect(result.message.contains("slot_occupied"))
    #expect(builder.actionCalls.isEmpty)
}

@Test func testAccessibilityChannelInsertPluginVerifiesSlotAfterMenuSelection() async {
    let builder = FakeAXRuntimeBuilder()
    let app = builder.element(470)
    let window = builder.element(471)
    let mixer = builder.element(472)
    let strip = builder.element(473)
    let emptyAudioSlot = builder.element(474)
    let gainGroup = builder.element(475)
    let bypass = builder.element(476)
    let open = builder.element(477)
    let menu = builder.element(478)

    builder.setAttribute(app, kAXMainWindowAttribute as String, window)
    builder.setChildren(window, [mixer])
    builder.setAttribute(mixer, kAXRoleAttribute as String, "AXLayoutArea")
    builder.setAttribute(mixer, kAXDescriptionAttribute as String, "Mixer")
    builder.setChildren(mixer, [strip])
    builder.setAttribute(strip, kAXRoleAttribute as String, kAXLayoutItemRole as String)
    builder.setChildren(strip, [emptyAudioSlot])
    builder.setAttribute(emptyAudioSlot, kAXRoleAttribute as String, kAXButtonRole as String)
    builder.setAttribute(emptyAudioSlot, kAXDescriptionAttribute as String, "Audio Plugin")
    builder.setAttribute(emptyAudioSlot, kAXHelpAttribute as String, "Audio effect slot. Insert an audio effect.")

    builder.setAttribute(gainGroup, kAXRoleAttribute as String, kAXGroupRole as String)
    builder.setAttribute(gainGroup, kAXDescriptionAttribute as String, "Gain")
    builder.setChildren(gainGroup, [bypass, open, menu])
    builder.setAttribute(bypass, kAXRoleAttribute as String, kAXCheckBoxRole as String)
    builder.setAttribute(bypass, kAXDescriptionAttribute as String, "Bypass")
    builder.setAttribute(bypass, kAXValueAttribute as String, 0)
    builder.setAttribute(open, kAXRoleAttribute as String, kAXButtonRole as String)
    builder.setAttribute(open, kAXDescriptionAttribute as String, "Open")
    builder.setAttribute(menu, kAXRoleAttribute as String, kAXButtonRole as String)
    builder.setAttribute(menu, kAXDescriptionAttribute as String, "Menu")

    addPluginTrackAssociation(builder, window: window, strip: strip)
    builder.setAttribute(app, kAXWindowsAttribute as String, [window])
    let result = await AccessibilityChannel.defaultInsertPlugin(
        params: ["track": "0", "slot": "0", "plugin_name": "Gain"],
        runtime: builder.makeLogicRuntime(appElement: app),
        selectPlugin: { spec, _, _, _ in
            #expect(spec.canonicalName == "Gain")
            builder.setChildren(strip, [builder.element(800_002), gainGroup])
            return .selected(.pressed(leaf: "Stereo"))
        }
    )

    #expect(result.isSuccess)
    let obj = decodeAccessibilityJSON(result.message)
    #expect((obj["verified"] as? Bool)!)
    #expect(obj["verify_source"] as? String == "ax_plugin_slot")
    #expect(obj["observed_plugin_name"] as? String == "Gain")
    #expect(builder.actionCalls.map(\.elementID).contains(builder.elementID(emptyAudioSlot)))
}

@Test func testAccessibilityChannelInsertPluginDoesNotUndoWhenNothingChangedAndReadbackUnavailable() async {
    let builder = FakeAXRuntimeBuilder()
    let app = builder.element(490)
    let window = builder.element(491)
    let mixer = builder.element(492)
    let strip = builder.element(493)
    let emptyAudioSlot = builder.element(494)
    final class RollbackBox: @unchecked Sendable { var called = false }
    let rollbackBox = RollbackBox()

    builder.setAttribute(app, kAXMainWindowAttribute as String, window)
    builder.setChildren(window, [mixer])
    builder.setAttribute(mixer, kAXRoleAttribute as String, "AXLayoutArea")
    builder.setAttribute(mixer, kAXDescriptionAttribute as String, "Mixer")
    builder.setChildren(mixer, [strip])
    builder.setAttribute(strip, kAXRoleAttribute as String, kAXLayoutItemRole as String)
    builder.setChildren(strip, [emptyAudioSlot])
    builder.setAttribute(emptyAudioSlot, kAXRoleAttribute as String, kAXButtonRole as String)
    builder.setAttribute(emptyAudioSlot, kAXDescriptionAttribute as String, "Audio Plugin")
    builder.setAttribute(emptyAudioSlot, kAXHelpAttribute as String, "Audio effect slot. Insert an audio effect.")

    addPluginTrackAssociation(builder, window: window, strip: strip)
    builder.setAttribute(app, kAXWindowsAttribute as String, [window])
    let result = await AccessibilityChannel.defaultInsertPlugin(
        params: ["track": "0", "slot": "0", "plugin_name": "Gain"],
        runtime: builder.makeLogicRuntime(appElement: app),
        selectPlugin: { _, _, _, _ in .selected(.pressed(leaf: "Stereo")) },
        rollback: { _ in
            rollbackBox.called = true
            return .pressed
        },
        readbackTimeoutMs: 50
    )

    #expect(result.isSuccess)
    let obj = decodeAccessibilityJSON(result.message)
    #expect(!((obj["verified"] as? Bool)!))
    #expect(obj["reason"] as? String == "readback_unavailable")
    // #1618 review: the strip reads back exactly as it was, so there is no evidence the insert left
    // anything to undo; a Cmd+Z here could undo an unrelated action. It is not posted.
    #expect(!((obj["rollback_attempted"] as? Bool)!))
    #expect(obj["rollback_not_attempted_reason"] as? String == "chain_unchanged")
    #expect(!rollbackBox.called)
}

/// #872 — a rollback that reports success must be able to report failure.
///
/// `rollback_succeeded` used to mean "a key event was posted". This drives the case that value existed for: the insert's
/// own readback failed, the rollback ran, and the plug-in is STILL in the slot afterwards. The
/// envelope has to say so.
@Test func testInsertPluginRollbackThatDidNotRollBackIsReportedAsFailed() async {
    let builder = FakeAXRuntimeBuilder()
    let app = builder.element(1)
    let window = builder.element(2)
    let mixer = builder.element(3)
    let strip = builder.element(4)
    let emptyAudioSlot = builder.element(5)
    let gainGroup = builder.element(6)
    let bypass = builder.element(7)
    let open = builder.element(8)
    let menu = builder.element(9)

    builder.setAttribute(app, kAXMainWindowAttribute as String, window)
    builder.setChildren(window, [mixer])
    builder.setAttribute(mixer, kAXRoleAttribute as String, "AXLayoutArea")
    builder.setAttribute(mixer, kAXDescriptionAttribute as String, "Mixer")
    builder.setChildren(mixer, [strip])
    builder.setAttribute(strip, kAXRoleAttribute as String, kAXLayoutItemRole as String)
    builder.setChildren(strip, [emptyAudioSlot])
    builder.setAttribute(emptyAudioSlot, kAXRoleAttribute as String, kAXButtonRole as String)
    builder.setAttribute(emptyAudioSlot, kAXDescriptionAttribute as String, "Audio Plugin")
    builder.setAttribute(emptyAudioSlot, kAXHelpAttribute as String, "Audio effect slot. Insert an audio effect.")

    builder.setAttribute(gainGroup, kAXRoleAttribute as String, kAXGroupRole as String)
    builder.setAttribute(gainGroup, kAXDescriptionAttribute as String, "Gain")
    builder.setChildren(gainGroup, [bypass, open, menu])
    builder.setAttribute(bypass, kAXRoleAttribute as String, kAXCheckBoxRole as String)
    builder.setAttribute(bypass, kAXDescriptionAttribute as String, "Bypass")
    builder.setAttribute(bypass, kAXValueAttribute as String, 0)
    builder.setAttribute(open, kAXRoleAttribute as String, kAXButtonRole as String)
    builder.setAttribute(open, kAXDescriptionAttribute as String, "Open")
    builder.setAttribute(menu, kAXRoleAttribute as String, kAXButtonRole as String)
    builder.setAttribute(menu, kAXDescriptionAttribute as String, "Menu")

    addPluginTrackAssociation(builder, window: window, strip: strip)
    builder.setAttribute(app, kAXWindowsAttribute as String, [window])
    let result = await AccessibilityChannel.defaultInsertPlugin(
        params: ["track": "0", "slot": "0", "plugin_name": "Gain"],
        runtime: builder.makeLogicRuntime(appElement: app),
        // The press mounts a DIFFERENT plug-in than the one requested (#1618 review: a rollback is
        // posted only on evidence the strip changed), so the rollback path is the one under test.
        selectPlugin: { _, _, _, _ in
            builder.setAttribute(gainGroup, kAXDescriptionAttribute as String, "Compressor")
            builder.setChildren(strip, [builder.element(800_002), gainGroup])
            return .selected(.pressed(leaf: "Stereo"))
        },
        // The rollback posts its action and the strip is unchanged — a Cmd+Z that went to a
        // focused plug-in window, or an undo stack whose top was something else.
        rollback: { _ in .pressed },
        readbackTimeoutMs: 50
    )

    #expect(result.isSuccess)
    let obj = decodeAccessibilityJSON(result.message)
    #expect((obj["rollback_attempted"] as? Bool)!)
    // The action was posted AND the rollback failed. Keeping the two apart is the point: the old
    // field conflated them, and a caller reading `true` had no way to tell which it meant.
    #expect(!((obj["rollback_succeeded"] as? Bool)!))
    #expect((obj["left_on_strip"] as? [String]) == ["Compressor"])
    #expect(obj["rollback_verify_source"] as? String == "ax_plugin_slot")
}

@Test func testAccessibilityChannelAXBackedMixerAndProjectErrorPaths() async {
    let builder = FakeAXRuntimeBuilder()
    let app = builder.element(320)
    let window = builder.element(321)
    builder.setAttribute(app, kAXMainWindowAttribute as String, window)

    let channel = makeAXBackedAccessibilityChannel(builder: builder, app: app)

    let missingMixer = await channel.execute(operation: "mixer.get_state", params: [:])
    #expect(!missingMixer.isSuccess)
    #expect(missingMixer.message.contains("Cannot locate mixer"))

    let invalidStripParams = await channel.execute(operation: "mixer.get_channel_strip", params: [:])
    #expect(!invalidStripParams.isSuccess)
    #expect(invalidStripParams.message.contains("Missing or invalid 'index'"))

    let invalidMixerValue = await channel.execute(operation: "mixer.set_volume", params: ["index": "0"])
    #expect(!invalidMixerValue.isSuccess)
    #expect(invalidMixerValue.message.contains("Missing 'value' or 'volume'"))

    let mixer = builder.element(322)
    let strip = builder.element(323)
    let fader = builder.element(324)
    builder.setChildren(window, [mixer])
    builder.setAttribute(mixer, kAXRoleAttribute as String, kAXGroupRole as String)
    builder.setAttribute(mixer, kAXIdentifierAttribute as String, "Mixer")
    builder.setChildren(mixer, [strip])
    builder.setChildren(strip, [fader])
    builder.setAttribute(fader, kAXRoleAttribute as String, kAXSliderRole as String)
    builder.setAttribute(fader, kAXValueAttribute as String, 0.9)

    let unreadStrip = await channel.execute(operation: "mixer.get_channel_strip", params: ["index": "2"])
    #expect(!unreadStrip.isSuccess)
    #expect(unreadStrip.message == AccessibilityChannel.mixerChildrenUnreadMessage,
            "an unread strip role cannot establish the population's index range")

    builder.setAttribute(strip, kAXRoleAttribute as String, kAXLayoutItemRole as String)
    let stripOutOfRange = await channel.execute(operation: "mixer.get_channel_strip", params: ["index": "2"])
    #expect(!stripOutOfRange.isSuccess)
    #expect(stripOutOfRange.message.contains("out of range"))

    let wrongTrackWrite = await channel.execute(operation: "mixer.set_volume", params: ["index": "2", "value": "0.5"])
    #expect(!wrongTrackWrite.isSuccess)
    #expect(wrongTrackWrite.message.contains("\"error\":\"element_not_found\""))
    #expect(wrongTrackWrite.message.contains("\"track\":2"))
    #expect((builder.attributeValue(fader, kAXValueAttribute as String) as? NSNumber)?.doubleValue == 0.9)

    let missingPan = await channel.execute(operation: "mixer.set_pan", params: ["index": "0", "value": "-0.2"])
    #expect(!missingPan.isSuccess)
    #expect(missingPan.message.contains("\"error\":\"element_not_found\""))
    #expect(missingPan.message.contains("Cannot locate pan control"))

    let projectBuilder = FakeAXRuntimeBuilder()
    let projectApp = projectBuilder.element(330)
    let missingWindowChannel = makeAXBackedAccessibilityChannel(builder: projectBuilder, app: projectApp)
    let missingWindow = await missingWindowChannel.execute(operation: "project.get_info", params: [:])
    #expect(!missingWindow.isSuccess)
    #expect(missingWindow.message.contains("Cannot locate Logic Pro main window"))
}

// MARK: - scan cross-exclusion (library.scan_all ⊥ plugin.scan_presets)

/// One-shot "scan A has entered `runLiveScan` (its flag is already set)" signal.
/// Mirrors the `DispatchSemaphore` handshake used by `BlockingExecuteProbe`, but
/// fires once and never blocks the producer, so it can be raised from the
/// synchronous `hasVisibleWindow` seam WITHOUT holding the actor.
private final class ScanEnteredSignal: @unchecked Sendable {
    private let entered = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private var fired = false

    /// Raise the signal (idempotent). Safe from a `@Sendable` sync closure.
    func fire() {
        lock.lock()
        defer { lock.unlock() }
        guard !fired else { return }
        fired = true
        entered.signal()
    }

    func waitUntilEntered(timeout: DispatchTimeInterval = .seconds(5)) -> Bool {
        entered.wait(timeout: .now() + timeout) == .success
    }
}

/// Fake Logic runtime whose AX tree exposes an OPEN Library panel with two
/// categories, so `library.scan_all {mode:ax}` clears its preflights
/// (`isLibraryPanelOpen`), enumerates a non-empty root, and reaches the
/// `enumerateTree` settle-suspension. Replicates the proven
/// `makeLibraryPanelFixture` shape from `LibraryAccessorAXRuntimeTests`.
private func makeLibraryPanelLogicRuntime(
    panelInitiallyOpen: Bool = true,
    openCalls: CallCounter? = nil,
    openSucceeds: Bool = true,
    inventoryReadable: Bool = true,
    foreignBrowserVisibleWhenLibraryClosed: Bool = false,
    openStarted: ScanEnteredSignal? = nil
) -> AXLogicProElements.Runtime {
    let builder = FakeAXRuntimeBuilder()
    let windowChildrenReads = CallCounter()
    let app = builder.element(20_000)
    let window = builder.element(20_001)
    let browser = builder.element(20_002)
    let categoryList = builder.element(20_003)
    let presetList = builder.element(20_004)
    let bass = builder.element(20_005)
    let drums = builder.element(20_006)
    let sub = builder.element(20_007)
    let funky = builder.element(20_008)
    let horizontalScrollBar = builder.element(20_009)
    let menuBar = builder.element(20_010)
    let viewMenu = builder.element(20_011)
    let showLibrary = builder.element(20_012)
    let foreignBrowser = builder.element(20_013)
    let foreignCategory = builder.element(20_014)
    let foreignItem = builder.element(20_015)

    builder.setAttribute(app, kAXMainWindowAttribute as String, window)
    builder.setAttribute(app, kAXMenuBarAttribute as String, menuBar)
    let closedWindowChildren = foreignBrowserVisibleWhenLibraryClosed ? [foreignBrowser] : []
    builder.setChildren(window, panelInitiallyOpen ? [browser] : closedWindowChildren)
    builder.setChildren(menuBar, [viewMenu])
    builder.setAttribute(viewMenu, kAXTitleAttribute as String, "View")
    builder.setChildren(viewMenu, [showLibrary])
    builder.setAttribute(showLibrary, kAXRoleAttribute as String, kAXMenuItemRole as String)
    builder.setAttribute(showLibrary, kAXTitleAttribute as String, "Show Library")
    builder.setAttribute(foreignBrowser, kAXRoleAttribute as String, kAXBrowserRole as String)
    builder.setAttribute(foreignBrowser, kAXDescriptionAttribute as String, "File Browser")
    builder.setChildren(foreignBrowser, [foreignCategory, foreignItem])
    for (element, value, x) in [
        (foreignCategory, "Files", CGFloat(100)),
        (foreignItem, "Audio", CGFloat(260)),
    ] {
        builder.setAttribute(element, kAXRoleAttribute as String, kAXStaticTextRole as String)
        builder.setAttribute(element, kAXValueAttribute as String, value)
        builder.setAttribute(element, kAXPositionAttribute as String, axPoint(x, 100))
        builder.setAttribute(element, kAXSizeAttribute as String, axSize(80, 20))
        builder.setAttribute(element, kAXParentAttribute as String, foreignBrowser)
    }
    builder.setAttribute(browser, kAXRoleAttribute as String, kAXBrowserRole as String)
    builder.setAttribute(browser, kAXDescriptionAttribute as String, "Library")
    builder.setAttribute(browser, kAXParentAttribute as String, window)
    builder.setChildren(
        browser,
        inventoryReadable ? [categoryList, presetList, horizontalScrollBar] : [horizontalScrollBar]
    )

    builder.setAttribute(categoryList, kAXRoleAttribute as String, kAXListRole as String)
    builder.setChildren(categoryList, [bass, drums])
    builder.setAttribute(presetList, kAXRoleAttribute as String, kAXListRole as String)
    builder.setChildren(presetList, [sub, funky])
    builder.setAttribute(horizontalScrollBar, kAXRoleAttribute as String, kAXScrollBarRole as String)
    builder.setAttribute(horizontalScrollBar, kAXOrientationAttribute as String, kAXHorizontalOrientationValue as String)
    builder.setAttribute(horizontalScrollBar, kAXValueAttribute as String, NSNumber(value: 1))

    for (element, value, x, y, parent) in [
        (bass, "Bass", CGFloat(100), CGFloat(100), categoryList),
        (drums, "Drums", CGFloat(100), CGFloat(130), categoryList),
        (sub, "Sub", CGFloat(260), CGFloat(100), presetList),
        (funky, "Funky", CGFloat(260), CGFloat(130), presetList),
    ] {
        builder.setAttribute(element, kAXRoleAttribute as String, kAXStaticTextRole as String)
        builder.setAttribute(element, kAXValueAttribute as String, value)
        builder.setAttribute(element, kAXPositionAttribute as String, axPoint(x, y))
        builder.setAttribute(element, kAXSizeAttribute as String, axSize(80, 20))
        builder.setAttribute(element, kAXParentAttribute as String, parent)
    }

    builder.setAttribute(categoryList, kAXSelectedChildrenAttribute as String, [bass])
    builder.setAttribute(presetList, kAXSelectedChildrenAttribute as String, [sub])

    return builder.makeLogicRuntime(
        appElement: app,
        childrenHandler: { element in
            guard !inventoryReadable,
                  builder.elementID(element) == builder.elementID(window) else { return nil }
            windowChildrenReads.inc()
            guard windowChildrenReads.count >= 3 else { return nil }
            return []
        },
        setAttributeHandler: nil,
        performActionHandler: { element, action in
            guard action == kAXPressAction as String else { return true }
            if builder.elementID(element) == builder.elementID(showLibrary) {
                openCalls?.inc()
                openStarted?.fire()
                if openSucceeds {
                    builder.setChildren(
                        window,
                        foreignBrowserVisibleWhenLibraryClosed ? [foreignBrowser, browser] : [browser]
                    )
                }
            }
            return true
        }
    )
}

@Test("library.scan_all automatically opens a closed Library panel")
func testLibraryScanAutomaticallyOpensClosedPanel() async {
    let inventoryURL = URL(
        fileURLWithPath: FileManager.default.currentDirectoryPath + "/Resources/library-inventory.json"
    )
    let originalInventory = try? Data(contentsOf: inventoryURL)
    defer {
        if let originalInventory {
            try? originalInventory.write(to: inventoryURL, options: .atomic)
        } else {
            try? FileManager.default.removeItem(at: inventoryURL)
        }
    }

    let openCalls = CallCounter()
    let runtime = AccessibilityChannel.Runtime.axBacked(
        isTrusted: { true },
        isLogicProRunning: { true },
        hasVisibleWindow: { true },
        logicRuntime: makeLibraryPanelLogicRuntime(
            panelInitiallyOpen: false,
            openCalls: openCalls
        )
    )
    let channel = AccessibilityChannel(runtime: runtime)

    let result = await channel.execute(operation: "library.scan_all", params: ["mode": "ax"])

    #expect(result.isSuccess)
    #expect(openCalls.count == 1)
    #expect(!result.message.contains("Open Library"))
}

@Test("library.scan_all terminates without human recovery when automatic panel open is exhausted")
func testLibraryScanPanelOpenExhaustionIsTerminal() async throws {
    let openCalls = CallCounter()
    let runtime = AccessibilityChannel.Runtime.axBacked(
        isTrusted: { true },
        isLogicProRunning: { true },
        hasVisibleWindow: { true },
        logicRuntime: makeLibraryPanelLogicRuntime(
            panelInitiallyOpen: false,
            openCalls: openCalls,
            openSucceeds: false
        )
    )
    let channel = AccessibilityChannel(runtime: runtime)

    let result = await channel.execute(operation: "library.scan_all", params: ["mode": "ax"])
    let object = decodeAccessibilityJSON(result.message)

    #expect(!result.isSuccess)
    #expect(openCalls.count == 1)
    #expect(object["error"] as? String == "library_panel_unavailable")
    #expect(object["precondition"] as? String == "panel_closed_after_automatic_open")
    let terminal = try #require(object["terminal"] as? Bool)
    let panelOpenAttempted = try #require(object["panel_open_attempted"] as? Bool)
    let attemptsExhausted = try #require(object["automatic_precondition_attempts_exhausted"] as? Bool)
    let safeToRetry = try #require(object["safe_to_retry"] as? Bool)
    let humanInterventionRequired = try #require(object["human_intervention_required"] as? Bool)
    #expect(terminal)
    #expect(panelOpenAttempted)
    #expect(attemptsExhausted)
    #expect(!safeToRetry)
    #expect(!humanInterventionRequired)
    #expect(object["human_intervention_requests"] as? Int == 0)
    #expect(object["human_dependent_transitions"] as? Int == 0)
    #expect(!result.message.contains("Open Library"))
}

@Test("library.scan_all disk fallback never opens the Library panel")
func testLibraryDiskFallbackDoesNotOpenClosedPanel() async throws {
    let openCalls = CallCounter()
    let runtime = AccessibilityChannel.Runtime.axBacked(
        isTrusted: { true },
        isLogicProRunning: { true },
        hasVisibleWindow: { true },
        logicRuntime: makeLibraryPanelLogicRuntime(
            panelInitiallyOpen: false,
            openCalls: openCalls
        ),
        scanLibraryDisk: {
            throw NSError(domain: "LibraryDiskScannerTests", code: 1)
        }
    )
    let channel = AccessibilityChannel(runtime: runtime)

    let result = await channel.execute(operation: "library.scan_all", params: ["mode": "disk"])
    let object = decodeAccessibilityJSON(result.message)

    #expect(!result.isSuccess)
    #expect(openCalls.count == 0)
    #expect(object["error"] as? String == "library_panel_unavailable")
    #expect(object["precondition"] as? String == "panel_closed_without_automatic_open")
    let panelOpenAttempted = try #require(object["panel_open_attempted"] as? Bool)
    #expect(!panelOpenAttempted)
    #expect(object["human_intervention_requests"] as? Int == 0)
}

@Test("library.scan_all reports an automatic open before unreadable-root termination")
func testLibraryScanUnreadableRootReportsAutomaticOpenAttempt() async throws {
    let openCalls = CallCounter()
    let runtime = AccessibilityChannel.Runtime.axBacked(
        isTrusted: { true },
        isLogicProRunning: { true },
        hasVisibleWindow: { true },
        logicRuntime: makeLibraryPanelLogicRuntime(
            panelInitiallyOpen: false,
            openCalls: openCalls,
            inventoryReadable: false
        )
    )
    let channel = AccessibilityChannel(runtime: runtime)

    let result = await channel.execute(operation: "library.scan_all", params: ["mode": "ax"])
    let object = decodeAccessibilityJSON(result.message)

    #expect(!result.isSuccess)
    #expect(openCalls.count == 1)
    #expect(object["precondition"] as? String == "inventory_root_unavailable")
    let panelOpenAttempted = try #require(object["panel_open_attempted"] as? Bool)
    #expect(panelOpenAttempted)
    #expect(object["human_intervention_requests"] as? Int == 0)
}

@Test("library.list automatically opens a closed Library panel")
func testLibraryListAutomaticallyOpensClosedPanel() async {
    let openCalls = CallCounter()
    let runtime = AccessibilityChannel.Runtime.axBacked(
        isTrusted: { true },
        isLogicProRunning: { true },
        logicRuntime: makeLibraryPanelLogicRuntime(
            panelInitiallyOpen: false,
            openCalls: openCalls
        )
    )
    let channel = AccessibilityChannel(runtime: runtime)

    let result = await channel.execute(operation: "library.list", params: [:])

    #expect(result.isSuccess)
    #expect(openCalls.count == 1)
    #expect(!result.message.contains("Open Library"))
}

@Test("library.list ignores a non-Library AXBrowser and opens the exact Library panel")
func testLibraryListDoesNotTreatForeignBrowserAsLibrary() async {
    let openCalls = CallCounter()
    let runtime = AccessibilityChannel.Runtime.axBacked(
        isTrusted: { true },
        isLogicProRunning: { true },
        logicRuntime: makeLibraryPanelLogicRuntime(
            panelInitiallyOpen: false,
            openCalls: openCalls,
            foreignBrowserVisibleWhenLibraryClosed: true
        )
    )
    let channel = AccessibilityChannel(runtime: runtime)

    let result = await channel.execute(operation: "library.list", params: [:])

    #expect(result.isSuccess)
    #expect(openCalls.count == 1)
    #expect(result.message.contains("Bass"))
    #expect(!result.message.contains("Files"))
}

@Test("library.list terminates without human recovery when automatic panel open is exhausted")
func testLibraryListPanelOpenExhaustionIsTerminal() async throws {
    let openCalls = CallCounter()
    let runtime = AccessibilityChannel.Runtime.axBacked(
        isTrusted: { true },
        isLogicProRunning: { true },
        logicRuntime: makeLibraryPanelLogicRuntime(
            panelInitiallyOpen: false,
            openCalls: openCalls,
            openSucceeds: false
        )
    )
    let channel = AccessibilityChannel(runtime: runtime)

    let result = await channel.execute(operation: "library.list", params: [:])
    let object = decodeAccessibilityJSON(result.message)

    #expect(!result.isSuccess)
    #expect(openCalls.count == 1)
    #expect(object["error"] as? String == "library_panel_unavailable")
    #expect(object["operation"] as? String == "library.list")
    #expect(object["precondition"] as? String == "panel_closed_after_automatic_open")
    let terminal = try #require(object["terminal"] as? Bool)
    let panelOpenAttempted = try #require(object["panel_open_attempted"] as? Bool)
    let humanInterventionRequired = try #require(object["human_intervention_required"] as? Bool)
    #expect(terminal)
    #expect(panelOpenAttempted)
    #expect(!humanInterventionRequired)
    #expect(object["human_intervention_requests"] as? Int == 0)
    #expect(object["human_dependent_transitions"] as? Int == 0)
    #expect(!result.message.contains("Open Library"))
}

@Test("library.list shares exclusive AX inventory ownership with list and scan operations")
func testLibraryListIsMutuallyExclusiveWithInventoryScans() async {
    let entered = ScanEnteredSignal()
    let runtime = AccessibilityChannel.Runtime.axBacked(
        isTrusted: { true },
        isLogicProRunning: { true },
        hasVisibleWindow: { true },
        logicRuntime: makeLibraryPanelLogicRuntime(
            panelInitiallyOpen: false,
            openSucceeds: false,
            openStarted: entered
        )
    )
    let channel = AccessibilityChannel(runtime: runtime)

    let firstList = Task.detached(priority: .userInitiated) {
        await channel.execute(operation: "library.list", params: [:])
    }
    #expect(entered.waitUntilEntered())

    for operation in ["library.list", "library.scan_all", "plugin.scan_presets"] {
        let params = operation == "library.scan_all" ? ["mode": "ax"] : [:]
        let result = await channel.execute(operation: operation, params: params)
        #expect(!result.isSuccess)
        #expect(result.message.contains("already in progress"))
    }

    let firstResult = await firstList.value
    #expect(!firstResult.message.contains("already in progress"))
}

/// Restores the pre-split cross-exclusion between `library.scan_all` and
/// `plugin.scan_presets` (both traverse Logic's AX tree; running them at the
/// same time launches two simultaneous traversals). Splitting the single
/// `scanInProgress` flag into two independent flags dropped the cross guard;
/// this pins the original truth table.
///
/// Determinism: scan A runs a fake tree probe (no live focus query, clicks or
/// sleeps) that parks in its first settle wait until the cross and self calls
/// have returned. A holds the inventory flag from before that suspension until
/// it returns, so B always observes it. If A ends before parking, the gate
/// reports that instead of hanging.
@Test("library.scan_all and plugin.scan_presets are mutually exclusive (restored cross-flag guard)")
func testLibraryAndPluginScansAreMutuallyExclusive() async {
    await withInventorySnapshot {
        let gate = ScanParkGate()
        let channel = makeParkedLibraryScanChannel(gate: gate, hasVisibleWindow: true)
        let scanA = startParkedLibraryScan(channel, gate: gate)

        let parked = await gate.waitUntilParked()
        #expect(parked, "scan A must reach its first settle wait")
        if parked {
            // CROSS (the regression): a plugin scan must be refused while a
            // library scan is suspended in-flight.
            let crossResult = await channel.execute(operation: "plugin.scan_presets", params: [:])
            #expect(!crossResult.isSuccess)
            #expect(crossResult.message.contains("already in progress"))

            // SELF: a second library scan is refused.
            let selfResult = await channel.execute(operation: "library.scan_all", params: ["mode": "ax"])
            #expect(!selfResult.isSuccess)
            #expect(selfResult.message.contains("already in progress"))
        }

        // Always release A; it finishes and is not itself the rejected scan.
        await gate.release()
        let aResult = await scanA.value
        #expect(!parked || aResult.isSuccess)
        #expect(!aResult.message.contains("already in progress"))
    }
}

/// The handshake cannot hang: a scan that ends before its first settle (here,
/// no visible window) resolves the waiter with `false` at once.
@Test("library scan handshake resolves when the scan ends before parking")
func testParkedLibraryScanHandshakeResolvesOnEarlyCompletion() async {
    await withInventorySnapshot {
        let gate = ScanParkGate()
        let channel = makeParkedLibraryScanChannel(gate: gate, hasVisibleWindow: false)
        let scanA = startParkedLibraryScan(channel, gate: gate)
        let parked = await gate.waitUntilParked()
        #expect(!parked)
        await gate.release()
        #expect(!(await scanA.value).isSuccess)
    }
}

/// `runLiveScan` writes `Resources/library-inventory.json`, a fixture other
/// suites read. Leave it byte-identical (or absent).
private func withInventorySnapshot(_ body: () async -> Void) async {
    let inventoryURL = URL(
        fileURLWithPath: FileManager.default.currentDirectoryPath + "/Resources/library-inventory.json"
    )
    let originalInventory = try? Data(contentsOf: inventoryURL)
    await body()
    if let originalInventory {
        try? originalInventory.write(to: inventoryURL, options: .atomic)
    } else {
        try? FileManager.default.removeItem(at: inventoryURL)
    }
}

private func makeParkedLibraryScanChannel(gate: ScanParkGate, hasVisibleWindow: Bool) -> AccessibilityChannel {
    let probe = TreeProbe(
        childrenAt: { path in
            switch path.count {
            case 0: return ["Bass", "Drums"]
            case 1: return ["Sub", "Funky"]
            default: return []
            }
        },
        focusOK: { true },
        mutationSinceLastCheck: { false },
        sleep: { _ in await gate.settle() },
        visitedHash: { $0.joined(separator: "\u{0001}").hashValue }
    )
    return AccessibilityChannel(runtime: .axBacked(
        isTrusted: { true },
        isLogicProRunning: { true },
        hasVisibleWindow: { hasVisibleWindow },
        logicRuntime: makeLibraryPanelLogicRuntime(),
        libraryTreeProbe: { _ in probe }
    ))
}

private func startParkedLibraryScan(_ channel: AccessibilityChannel, gate: ScanParkGate) -> Task<ChannelResult, Never> {
    Task.detached(priority: .userInitiated) {
        let result = await channel.execute(operation: "library.scan_all", params: ["mode": "ax"])
        await gate.scanEnded()
        return result
    }
}

/// Parks the first settle wait until `release()`. Waiters resolve `true` once
/// the scan parks, `false` if it ends (or the waiting task is cancelled) first.
private actor ScanParkGate {
    private var parked = false
    private var ended = false
    private var released = false
    private var held: CheckedContinuation<Void, Never>?
    private var waiters: [CheckedContinuation<Bool, Never>] = []

    func settle() async {
        guard !parked else { return }
        parked = true
        resolveWaiters(true)
        if released { return }
        await withCheckedContinuation { held = $0 }
    }

    func scanEnded() {
        ended = true
        resolveWaiters(parked)
    }

    func waitUntilParked() async -> Bool {
        if parked { return true }
        if ended { return false }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if Task.isCancelled { continuation.resume(returning: false) } else { waiters.append(continuation) }
            }
        } onCancel: {
            Task { await self.resolveWaiters(false) }
        }
    }

    func release() {
        released = true
        held?.resume()
        held = nil
    }

    private func resolveWaiters(_ value: Bool) {
        let pending = waiters
        waiters.removeAll()
        pending.forEach { $0.resume(returning: value) }
    }
}

private final class AXPressLog: @unchecked Sendable {
    private(set) var ids: [Int] = []
    func add(_ id: Int) { ids.append(id) }
}

/// #475 — selecting a track must never toggle the user's mix.
///
/// The selection ladder's last rung pressed every child of the track header in order and stopped at
/// the first one that accepted the press. Measured on Logic 12.3 those children are, in order:
/// "Has Focus" (radio), "Individual Track Zoom" (splitter), a disclosure triangle, then Mute, Solo,
/// Record Enable and Input Monitoring (checkboxes), two sliders, and the name field — and every
/// pressable one accepts AXPress. So a header whose radio declined would see the ladder press a zoom
/// splitter, a stack disclosure, and then Mute, reporting success because the press was accepted.
@Test func testTrackSelectFallbackNeverPressesMuteOrOtherStateControls() async throws {
    let builder = FakeAXRuntimeBuilder()
    let app = builder.element(6200)
    let window = builder.element(6201)
    let trackList = builder.element(6202)
    let header = builder.element(6203)
    let focus = builder.element(6204)
    let splitter = builder.element(6205)
    let mute = builder.element(6206)
    let name = builder.element(6207)

    builder.setAttribute(app, kAXMainWindowAttribute as String, window)
    builder.setChildren(window, [trackList])
    builder.setAttribute(trackList, kAXRoleAttribute as String, kAXListRole as String)
    builder.setAttribute(trackList, kAXIdentifierAttribute as String, "Track Headers")
    builder.setChildren(trackList, [header])
    builder.setAttribute(header, kAXRoleAttribute as String, kAXLayoutItemRole as String)
    builder.setAttribute(header, kAXTitleAttribute as String, "Track 1")

    // The measured order, with the roles that matter.
    builder.setAttribute(focus, kAXRoleAttribute as String, kAXRadioButtonRole as String)
    builder.setAttribute(focus, kAXDescriptionAttribute as String, "Has Focus")
    builder.setAttribute(splitter, kAXRoleAttribute as String, kAXSplitterRole as String)
    builder.setAttribute(splitter, kAXDescriptionAttribute as String, "Individual Track Zoom")
    builder.setAttribute(mute, kAXRoleAttribute as String, kAXCheckBoxRole as String)
    builder.setAttribute(mute, kAXDescriptionAttribute as String, "Mute")
    builder.setAttribute(name, kAXRoleAttribute as String, kAXTextFieldRole as String)
    builder.setAttribute(name, kAXDescriptionAttribute as String, "Sum 1")
    builder.setChildren(header, [focus, splitter, mute, name])

    let recorder = AXPressLog()
    let runtime = builder.makeLogicRuntime(
        appElement: app,
        setAttributeHandler: { _, _, _ in false },   // Steps 1-2 rejected
        performActionHandler: { element, action in
            guard action == (kAXPressAction as String) else { return false }
            let id = builder.elementID(element)
            recorder.add(id)
            // The focus radio declines, which is what used to send the ladder into the checkboxes.
            return id != builder.elementID(header) && id != builder.elementID(focus)
        }
    )

    _ = AXLogicProElements.selectTrackViaAX(at: 0, runtime: runtime)

    #expect(!recorder.ids.contains(builder.elementID(mute)))
    #expect(!recorder.ids.contains(builder.elementID(splitter)))
    // and it still reaches a control that could legitimately select
    #expect(recorder.ids.contains(builder.elementID(name)))
}

/// #604: the dismissal must report what it observed, never assert an outcome it did not look at.
///
/// The first cut said "The panel, if one opened, has been dismissed." unconditionally — the
/// keystroke goes out through System Events while the panel was opened through AX, so a denied
/// Automation permission leaves the panel up and the sentence still claimed it was gone.
@Test("issue604_dismissal_summary_reports_the_observation_not_the_hope")
func issue604DismissalSummaryReportsTheObservation() {
    let denied = AccessibilityChannel.PanelDismissal(
        panelsBefore: 1, panelsAfter: 1, escapeDelivered: false
    )
    #expect(denied.summary.contains("Escape could not be delivered"))
    #expect(!denied.summary.contains("cleared"))

    let cleared = AccessibilityChannel.PanelDismissal(
        panelsBefore: 1, panelsAfter: 0, escapeDelivered: true
    )
    #expect(cleared.summary.contains("Escape cleared the 1 panel-shaped window(s)"))

    let stubborn = AccessibilityChannel.PanelDismissal(
        panelsBefore: 2, panelsAfter: 1, escapeDelivered: true
    )
    #expect(stubborn.summary.contains("still open"))
    #expect(!stubborn.summary.contains("cleared"))

    let nothingThere = AccessibilityChannel.PanelDismissal(
        panelsBefore: 0, panelsAfter: 0, escapeDelivered: true
    )
    #expect(nothingThere.summary.contains("No panel-shaped window was open"))
    // The one thing it must never say when nothing was there: that it cleared something.
    #expect(!nothingThere.summary.contains("cleared"))
}

/// #685 — an intermittent AX read must not abandon the write partway.
///
/// Measured on the first call of a fresh process, four runs of four: the loop moved 58% to 87% of
/// the requested travel and returned success, leaving the fader somewhere nobody asked for. Two
/// exits were silent — `guard let next = read() else { break }` on a single nil, and a two-sample
/// stagnation counter that reads a slow round trip as a rail.
///
/// The fixture drops every third slider read. Before the fix the first drop ends the loop; the
/// fader stops short and `verified` is false.
@Test func testMixerWriteSurvivesAnIntermittentSliderRead() async throws {
    let builder = FakeAXRuntimeBuilder()
    let app = builder.element(6850)
    let window = builder.element(6851)
    builder.setAttribute(app, kAXMainWindowAttribute as String, window)
    let controls = attachTrackHeaderRail(
        builder, window: window, siblings: [], baseID: 6_860,
        volume: (value: 173, min: 0, max: 233),
        pan: (value: 64, min: 0, max: 127)
    )
    let channel = makeAXBackedAccessibilityChannel(
        builder: builder, app: app,
        logicRuntime: nudgeResponsiveLogicRuntime(builder, app: app, dropEveryNthSliderRead: 3)
    )

    // 0.5 is about seven detents away from the fader's starting raw 173, so the loop has to survive
    // several drops rather than one lucky read.
    let result = await channel.execute(operation: "mixer.set_volume", params: ["index": "0", "value": "0.5"])
    #expect(result.isSuccess)
    let obj = decodeAccessibilityJSON(result.message)

    let raw = (builder.attributeValue(controls.volume, kAXValueAttribute as String) as? NSNumber)?.doubleValue
        ?? (builder.attributeValue(controls.volume, kAXValueAttribute as String) as? Double) ?? -1
    #expect(raw >= 90 && raw <= 110,
            "the fader stopped short of the ~98 target detent at raw \(raw) — a dropped read ended the write")
    // Bound with `try #require` rather than compared against a boolean literal. That comparison is
    // always-pass on this toolchain and proves nothing, which is the dead-assertion shape the
    // repository's guard rejects — it caught this test's first draft doing exactly that.
    let verified = try #require(obj["verified"] as? Bool)
    #expect(verified, "a partial move was reported as verified")
    let reached = try #require(obj["reached_target"] as? Bool)
    #expect(reached, "the loop stopped short of the target")

    // The envelope has to make a shortfall visible without re-reading the fader. `nudge_steps`
    // alone cannot: a complete move and a partial one look identical in it.
    #expect(obj["detents_to_target"] != nil, "the envelope does not say how far it had to go")
    let required = (obj["detents_to_target"] as? NSNumber)?.doubleValue ?? -1
    let issued = (obj["nudge_steps"] as? NSNumber)?.doubleValue ?? -1
    #expect(required > 1, "the fixture did not actually require several detents")
    #expect(issued >= required - 1,
            "issued \(issued) of about \(required) detents — the loop gave up early")
}

/// #973 — the detent loop can only reach every tenth raw position, so a request between two
/// detents landed up to five raw units away: 0.5 dB near unity, more on a quiet fader, and pan off
/// by up to five of its 127 positions. A direct `AXValue` write moves the header slider one raw unit
/// toward the written value, so a bounded fine phase after the loop walks the rest of the way.
private func headerRaw(_ builder: FakeAXRuntimeBuilder, _ element: AXUIElement) -> Double {
    (builder.attributeValue(element, kAXValueAttribute as String) as? NSNumber)?.doubleValue
        ?? (builder.attributeValue(element, kAXValueAttribute as String) as? Double) ?? -1
}

private func expectVolumeActions(
    _ builder: FakeAXRuntimeBuilder, slider: AXUIElement, increasing: Bool,
    nudges: Int, reversing: Bool = false
) {
    let up = kAXIncrementAction as String, down = kAXDecrementAction as String
    var actions = Array(repeating: increasing ? up : down, count: nudges)
    if reversing { actions.append(increasing ? down : up) }
    #expect(builder.actionCalls.map(\.action) == actions)
    let elements = Array(repeating: builder.elementID(slider), count: actions.count)
    #expect(builder.actionCalls.map(\.elementID) == elements)
}

// A decrement from 3 stops at 0. An increment from there goes to 10,
// so a reverse action cannot restore 3 if the target was 2.
@Test(arguments: [
    (3.0, 2.0), (4.0, 3.0), (5.0, 3.0),
    (230.0, 231.0), (229.0, 230.0), (228.0, 230.0)
])
func testIssue1606ClippedStepCannotReversePastTheStartingPoint(start: Double, end: Double) async throws {
    for responsive in [false, true] {
        let builder = FakeAXRuntimeBuilder()
        let app = builder.element(1_606_430), window = builder.element(1_606_431)
        builder.setAttribute(app, kAXMainWindowAttribute as String, window)
        let controls = attachTrackHeaderRail(
            builder, window: window, siblings: [], baseID: 1_606_440,
            volume: (value: start, min: 0, max: 233),
            pan: (value: 64, min: 0, max: 127)
        )
        let samples = FirstNudgeReadback([], firstNudgeMoves: true)
        let runtime = nudgeResponsiveLogicRuntime(builder, app: app,
            valueWrites: responsive ? .oneRawTowardWritten : .ignored, transient: samples)
        let channel = makeAXBackedAccessibilityChannel(builder: builder, app: app, logicRuntime: runtime)
        let volume = AXValueExtractors.logicMixerFaderPositionToContract(end / 233.0)
        let result = await channel.execute(
            operation: "mixer.set_volume", params: ["index": "0", "value": String(volume)]
        )
        let receipt = decodeAccessibilityJSON(result.message)
        let expected = responsive ? end : start
        #expect(headerRaw(builder, controls.volume) == expected)
        #expect(headerRaw(builder, controls.pan) == 64)
        #expect(receipt["state"] as? String == "A")
        #expect(receipt["observed_raw"] as? Double == expected)
        let exact = try #require(receipt["reached_exact"] as? Bool)
        #expect(exact == responsive)
        #expect(receipt["nudge_steps"] as? Int == 0)
        #expect(builder.actionCalls.isEmpty)
        #expect(receipt["fine_steps"] as? Int == samples.fineWrites.count)
        #expect(samples.fineWrites.count == (responsive ? Int(abs(start - end)) : 1))
    }
}

@Test(arguments: [
    (start: 173.0, end: 149.0, nudges: 2, fine: 4, reversing: false),
    (start: 149.0, end: 173.0, nudges: 2, fine: 4, reversing: false),
    (start: 173.0, end: 147.0, nudges: 3, fine: 4, reversing: false),
    (start: 149.0, end: 175.0, nudges: 3, fine: 4, reversing: false),
    // Clipping makes the next detent closer even within a half step.
    (start: 13.0, end: 0.0, nudges: 2, fine: 0, reversing: false),
    (start: 220.0, end: 233.0, nudges: 2, fine: 0, reversing: false),
    (start: 3.0, end: 0.0, nudges: 1, fine: 0, reversing: false),
    (start: 230.0, end: 233.0, nudges: 1, fine: 0, reversing: false),
    (start: 5.0, end: 1.0, nudges: 1, fine: 1, reversing: false),
    (start: 228.0, end: 232.0, nudges: 1, fine: 1, reversing: false),
    // A first nudge can still cross. Its reversal is a separate action.
    (start: 101.0, end: 98.0, nudges: 1, fine: 3, reversing: true),
    (start: 95.0, end: 98.0, nudges: 1, fine: 3, reversing: true),
])
func testMixerVolumeCrossesToTheNearestDetent(
    start: Double, end: Double, nudges: Int, fine: Int, reversing: Bool
) async throws {
    let builder = FakeAXRuntimeBuilder()
    let app = builder.element(1_606_410)
    let window = builder.element(1_606_411)
    builder.setAttribute(app, kAXMainWindowAttribute as String, window)
    let controls = attachTrackHeaderRail(
        builder, window: window, siblings: [], baseID: 1_606_420,
        volume: (value: start, min: 0, max: 233),
        pan: (value: 64, min: 0, max: 127)
    )
    let channel = makeAXBackedAccessibilityChannel(
        builder: builder, app: app, logicRuntime: nudgeResponsiveLogicRuntime(builder, app: app)
    )
    let volume = AXValueExtractors.logicMixerFaderPositionToContract(end / 233.0)
    let result = await channel.execute(
        operation: "mixer.set_volume", params: ["index": "0", "value": String(volume)]
    )
    let receipt = decodeAccessibilityJSON(result.message)
    #expect(receipt["state"] as? String == "A")
    #expect(try #require(receipt["verified"] as? Bool))
    #expect(try #require(receipt["reached_exact"] as? Bool))
    #expect(headerRaw(builder, controls.volume) == end)
    #expect(headerRaw(builder, controls.pan) == 64)
    #expect(receipt["nudge_steps"] as? Int == nudges)
    #expect(receipt["fine_steps"] as? Int == fine)
    expectVolumeActions(builder, slider: controls.volume, increasing: start < end,
                        nudges: nudges, reversing: reversing)
}

@Test(arguments: [101.0, 95.0, 128.0, 68.0], [false, true])
func testIssue1606FirstNudgeDropoutStillResolvesTravel(_ start: Double, _ delayed: Bool) async throws {
    let builder = FakeAXRuntimeBuilder()
    let app = builder.element(1_606_710), window = builder.element(1_606_711)
    builder.setAttribute(app, kAXMainWindowAttribute as String, window)
    let controls = attachTrackHeaderRail(
        builder, window: window, siblings: [], baseID: 1_606_720,
        volume: (value: start, min: 0, max: 233),
        pan: (value: 64, min: 0, max: 127)
    )
    // Lose the whole read window. A delayed host also replays the starting
    // position twice before reporting the actual result of that action.
    let missing: [Double?] = [nil, nil, nil, nil]
    let samples = FirstNudgeReadback(missing + (delayed ? [start, start] : []), firstNudgeMoves: true)
    let runtime = nudgeResponsiveLogicRuntime(builder, app: app, valueWrites: .ignored, transient: samples)
    let channel = makeAXBackedAccessibilityChannel(builder: builder, app: app, logicRuntime: runtime)
    let result = await channel.execute(
        operation: "mixer.set_volume", params: ["index": "0", "value": "0.5"]
    )
    let receipt = decodeAccessibilityJSON(result.message)
    let near = abs(start - 98) < 5
    let expected = near ? start : 98
    #expect(headerRaw(builder, controls.volume) == expected)
    #expect(headerRaw(builder, controls.pan) == 64)
    #expect(receipt["state"] as? String == "A")
    #expect(receipt["observed_raw"] as? Double == expected)
    let exact = try #require(receipt["reached_exact"] as? Bool)
    if near {
        #expect(!exact)
    } else {
        #expect(exact)
    }
    #expect(receipt["nudge_steps"] as? Int == (near ? 1 : 3))
    #expect(receipt["fine_steps"] as? Int == samples.fineWrites.count)
    #expect(samples.fineWrites.count == (near ? 1 : 0))
    expectVolumeActions(builder, slider: controls.volume, increasing: start < 98,
                        nudges: near ? 1 : 3, reversing: near)
}

@Test(arguments: [
    [91.0, nil], [111.0, 111.0], [nil, nil, nil, nil], Array(repeating: 101.0 as Double?, count: 14),
])
func testIssue1606NoNewWriteWhenTheLostNudgeRemainsUnconfirmed(_ late: [Double?]) async throws {
    let builder = FakeAXRuntimeBuilder()
    let app = builder.element(1_606_810), window = builder.element(1_606_811)
    builder.setAttribute(app, kAXMainWindowAttribute as String, window)
    let controls = attachTrackHeaderRail(
        builder, window: window, siblings: [], baseID: 1_606_820,
        volume: (value: 101, min: 0, max: 233),
        pan: (value: 64, min: 0, max: 127)
    )
    let samples = FirstNudgeReadback([nil, nil, nil, nil] + late, firstNudgeMoves: true)
    let runtime = nudgeResponsiveLogicRuntime(builder, app: app, transient: samples)
    let channel = makeAXBackedAccessibilityChannel(builder: builder, app: app, logicRuntime: runtime)
    let result = await channel.execute(
        operation: "mixer.set_volume", params: ["index": "0", "value": "0.5"]
    )
    let receipt = decodeAccessibilityJSON(result.message)
    expectVolumeActions(builder, slider: controls.volume, increasing: false, nudges: 1)
    #expect(samples.fineWrites.count == 0)
    #expect(headerRaw(builder, controls.volume) == 91)
    #expect(receipt["state"] as? String == "B")
}

// The first decrement is ignored. A transient 102 can persist across the
// first fine write or even outlast the entire initial polling interval.
private let ignoredVolumeNudgeReadings: [[Double?]] = {
    var moving: [Double?] = (103...115).map { Double($0) }
    moving.append(102)
    var delayed: [Double?] = Array(repeating: 112, count: 14)
    delayed.append(102)
    var readings: [[Double?]] = [[102, nil, nil, nil, nil], moving, delayed, [111, 112, 112, 102, 102]]
    for count in [2, 4, 5, 12, 21, 30] { readings.append(Array(repeating: 102, count: count)) }
    return readings
}()

@Test(arguments: ignoredVolumeNudgeReadings, [
    (start: 112.0, responsive: true), (start: 112.0, responsive: false),
    (start: 84.0, responsive: true), (start: 84.0, responsive: false),
])
func testIssue1606FirstNudgeMustSettleBeforeSkippingCoarseMovement(
    _ values: [Double?], _ scenario: (start: Double, responsive: Bool)
) async throws {
    let (start, responsive) = scenario
    let builder = FakeAXRuntimeBuilder()
    let app = builder.element(1_606_510)
    let window = builder.element(1_606_511)
    builder.setAttribute(app, kAXMainWindowAttribute as String, window)
    let controls = attachTrackHeaderRail(
        builder, window: window, siblings: [], baseID: 1_606_520,
        volume: (value: start, min: 0, max: 233),
        pan: (value: 64, min: 0, max: 127)
    )
    // Reflect the same readings around the target to exercise both directions.
    let readings = start > 98 ? values : values.map { $0.map { 2 * 98 - $0 } }
    let samples = FirstNudgeReadback(readings)
    let runtime = nudgeResponsiveLogicRuntime(builder, app: app,
        valueWrites: responsive ? .oneRawTowardWritten : .ignored, transient: samples)
    let channel = makeAXBackedAccessibilityChannel(builder: builder, app: app, logicRuntime: runtime)
    let result = await channel.execute(
        operation: "mixer.set_volume", params: ["index": "0", "value": "0.5"]
    )
    let receipt = decodeAccessibilityJSON(result.message)
    let expected = responsive ? 98.0 : (start > 98 ? 102.0 : 94.0)
    expectVolumeActions(builder, slider: controls.volume, increasing: start < 98, nudges: 2)
    #expect(headerRaw(builder, controls.volume) == expected)
    #expect(headerRaw(builder, controls.pan) == 64)
    #expect(receipt["state"] as? String == "A")
    #expect(receipt["observed_raw"] as? Double == expected)
    let exact = try #require(receipt["reached_exact"] as? Bool)
    if responsive {
        #expect(exact)
    } else {
        #expect(!exact)
    }
    #expect(receipt["nudge_steps"] as? Int == 2)
    #expect(receipt["fine_steps"] as? Int == samples.fineWrites.count)
    #expect(samples.fineWrites.count == (responsive ? 4 : 2))
}

@Test(arguments: [101.0, 95.0], [false, true])
func testIssue1606ReversalRequiresCurrentMotion(_ start: Double, _ landed: Bool) async throws {
    let direction = start < 98 ? 1.0 : -1.0
    let crossing = start + direction * 10
    // A failed confirming read, a late read, a moving value at the settle
    // limit, and a repeated transient can all report a crossing.
    var moving: [Double?] = (0..<13).map { start + direction * Double(1 + $0 % 5) }
    moving.append(crossing)
    let delayed: [Double?] = Array(repeating: start, count: 14) + [crossing]
    var readings: [[Double?]] = [[crossing, nil, nil, nil, nil], delayed, moving, [crossing, crossing]]
    // The display may still show the start even after the long read.
    if landed { readings.append(Array(repeating: start, count: 15)) }
    // The fader can also appear to stop on the target while crossing it.
    readings.append([98, 98])
    for values in readings {
        let builder = FakeAXRuntimeBuilder()
        let app = builder.element(1_606_910), window = builder.element(1_606_911)
        builder.setAttribute(app, kAXMainWindowAttribute as String, window)
        let controls = attachTrackHeaderRail(
            builder, window: window, siblings: [], baseID: 1_606_920,
            volume: (value: start, min: 0, max: 233),
            pan: (value: 64, min: 0, max: 127)
        )
        let samples = FirstNudgeReadback(values, firstNudgeMoves: landed)
        let runtime = nudgeResponsiveLogicRuntime(builder, app: app, valueWrites: .ignored, transient: samples)
        let channel = makeAXBackedAccessibilityChannel(builder: builder, app: app, logicRuntime: runtime)
        let result = await channel.execute(
            operation: "mixer.set_volume", params: ["index": "0", "value": "0.5"]
        )
        let receipt = decodeAccessibilityJSON(result.message)
        expectVolumeActions(builder, slider: controls.volume, increasing: start < 98, nudges: 1, reversing: landed)
        #expect(headerRaw(builder, controls.volume) == start)
        #expect(headerRaw(builder, controls.pan) == 64)
        #expect(receipt["state"] as? String == "A")
        #expect(receipt["observed_raw"] as? Double == start)
        #expect(receipt["nudge_steps"] as? Int == 1)
        #expect(receipt["fine_steps"] as? Int == samples.fineWrites.count)
        #expect(samples.fineWrites.count == (landed ? 1 : 0))
    }
}

@Test(arguments: [111.0, 85.0], [
    "stale", "stalePair", "replayed", "replayedResponsive", "missing", "lagging",
    "lateReplay", "lateReplayResponsive", "dropout", "dropoutResponsive",
    "lateDropout", "lateDropoutResponsive", "alternating", "alternatingResponsive",
    "stillStale", "stillStaleResponsive", "returnsToStart",
    "partial", "partialResponsive", "partialPair", "partialPairResponsive",
    "partialLate", "partialLateResponsive", "partialRun", "partialRunResponsive",
])
func testIssue1606StaleSampleCannotChooseTheFartherDetent(_ start: Double, _ sample: String) async throws {
    let builder = FakeAXRuntimeBuilder()
    let app = builder.element(1_606_610)
    let window = builder.element(1_606_611)
    builder.setAttribute(app, kAXMainWindowAttribute as String, window)
    let controls = attachTrackHeaderRail(
        builder, window: window, siblings: [], baseID: 1_606_620,
        volume: (value: start, min: 0, max: 233),
        pan: (value: 64, min: 0, max: 127)
    )
    let nearer = start > 98 ? 101.0 : 95.0
    let direction = start > 98 ? -1.0 : 1.0
    let values: [Double?]
    switch sample {
    case "partial", "partialResponsive":
        // An intermediate value can outlive a dropped confirmation.
        values = [start + 5 * direction, nil, nil, nil, nil]
    case "partialPair", "partialPairResponsive":
        values = Array(repeating: start + 5 * direction, count: 2)
    case "partialRun", "partialRunResponsive":
        values = Array(repeating: start + 5 * direction, count: 12)
    case "partialLate", "partialLateResponsive":
        values = Array(repeating: start, count: 14) + [start + 5 * direction]
    case "stalePair":
        values = [nearer, nearer, start, start]
    case "lateReplay", "lateReplayResponsive":
        values = Array(repeating: nearer, count: 4) + Array(repeating: start, count: 4)
    case "replayed", "replayedResponsive":
        // A run of the original value can outlast the usual settle pair.
        values = [nearer, nearer] + Array(repeating: start, count: 12)
    case "returnsToStart":
        // The landing is visible in both polling windows and the first
        // confirmation. A late echo of the start cannot erase that movement.
        values = Array(repeating: nearer, count: 31) + [start, start]
    case "stillStale", "stillStaleResponsive":
        // The old value can outlast both fine polling windows.
        values = [nearer, nearer] + Array(repeating: start, count: 30)
    case "dropout", "dropoutResponsive":
        values = [nearer, nearer, nil, nil, nil, nil]
    case "lateDropout", "lateDropoutResponsive":
        values = Array(repeating: nearer, count: 8) + [nil, nil, nil, nil]
    case "alternating", "alternatingResponsive":
        values = [nearer, nearer] + Array(repeating: [nearer, start], count: 11).flatMap { $0 }
    case "lagging":
        // The display lags one fine movement behind the physical control.
        let second = nearer + direction, third = second + direction
        values = [nearer, nearer, nearer, second, second, second, third, third]
    default:
        values = [nearer, nearer, sample == "missing" ? nil : start]
    }
    let samples = FirstNudgeReadback(values, firstNudgeMoves: true)
    let responsive = sample == "lagging" || sample.hasSuffix("Responsive")
    let runtime = nudgeResponsiveLogicRuntime(builder, app: app,
        valueWrites: responsive ? .oneRawTowardWritten : .ignored, transient: samples)
    let channel = makeAXBackedAccessibilityChannel(builder: builder, app: app, logicRuntime: runtime)
    let result = await channel.execute(
        operation: "mixer.set_volume", params: ["index": "0", "value": "0.5"]
    )
    let receipt = decodeAccessibilityJSON(result.message)
    #expect(receipt["state"] as? String == "A")
    #expect(receipt["nudge_steps"] as? Int == 1)
    expectVolumeActions(builder, slider: controls.volume, increasing: start < 98, nudges: 1)
    let exact = try #require(receipt["reached_exact"] as? Bool)
    #expect(receipt["fine_steps"] as? Int == samples.fineWrites.count)
    if responsive {
        #expect(samples.fineWrites.count == 3)
        #expect(exact)
        #expect(headerRaw(builder, controls.volume) == 98)
    } else {
        #expect(samples.fineWrites.count == 1)
        #expect(!exact)
        #expect(headerRaw(builder, controls.volume) == nearer)
    }
    #expect(headerRaw(builder, controls.pan) == 64)
}

@Test(arguments: ["creation", "interruption", "early", "elapsed"])
func testIssue1606FaderWaitHonorsTheMonotonicDeadline(_ mode: String) {
    var now: UInt64 = 13
    var waits: [UInt32] = []
    var attempted = false
    MixerSettle.waitForFaderSample(
        2_000, now: { now },
        makeQueue: { mode == "creation" ? -1 : kqueue() },
        timer: { _, _ in
            attempted = true
            now += mode == "elapsed" ? 2_000_000 : 500_001
            return mode == "early" || mode == "elapsed"
        },
        fallback: { requested in
            waits.append(requested)
            // First fallback sleep is interrupted after only 250 microseconds.
            now += waits.count == 1 ? 250_000 : UInt64(requested) * 1_000
        }
    )
    if mode == "creation" {
        #expect(!attempted)
    } else {
        #expect(attempted)
    }
    #expect(now >= 2_000_013)
    switch mode {
    case "creation": #expect(waits == [2_000, 1_750])
    case "elapsed": #expect(waits.isEmpty)
    default: #expect(waits == [1_500, 1_250])
    }
}

@Test func testMixerWriteLandsExactlyBetweenDetents() async throws {
    let builder = FakeAXRuntimeBuilder()
    let app = builder.element(9730)
    let window = builder.element(9731)
    builder.setAttribute(app, kAXMainWindowAttribute as String, window)
    let controls = attachTrackHeaderRail(
        builder, window: window, siblings: [], baseID: 9_740,
        volume: (value: 173, min: 0, max: 233),
        pan: (value: 64, min: 0, max: 127)
    )
    let channel = makeAXBackedAccessibilityChannel(
        builder: builder, app: app, logicRuntime: nudgeResponsiveLogicRuntime(builder, app: app)
    )

    // Raw 147 sits between the detents the loop can reach from 173 (163, 153, 143).
    let volume = AXValueExtractors.logicMixerFaderPositionToContract(147.0 / 233.0)
    let volumeResult = await channel.execute(
        operation: "mixer.set_volume", params: ["index": "0", "value": String(volume)]
    )
    let volumeObj = decodeAccessibilityJSON(volumeResult.message)
    #expect(headerRaw(builder, controls.volume) == 147, "the fader stopped on a detent, not on raw 147")
    #expect(try #require(volumeObj["verified"] as? Bool))
    #expect(try #require(volumeObj["reached_exact"] as? Bool))
    #expect((volumeObj["fine_steps"] as? NSNumber)?.intValue == 4)
    #expect(volumeObj["write_method"] as? String == "ax_increment_decrement")

    // Pan 71 is seven right of centre 64; the loop can reach only 74 from there.
    let pan = (71.0 - 63.5) / 63.5
    let panResult = await channel.execute(operation: "mixer.set_pan", params: ["index": "0", "value": String(pan)])
    let panObj = decodeAccessibilityJSON(panResult.message)
    #expect(headerRaw(builder, controls.pan) == 71, "the pan stopped on a detent, not on raw 71")
    #expect(try #require(panObj["reached_exact"] as? Bool))
}

/// #973 — where a value write does not move the slider, the fine phase stops at once and the
/// detent result stands exactly as before: still verified within half a detent, and saying it is
/// not exact rather than claiming a precision it did not reach.
@Test func testMixerFinePhaseLeavesTheDetentResultWhereValueWritesDoNotMove() async throws {
    let builder = FakeAXRuntimeBuilder()
    let app = builder.element(9750)
    let window = builder.element(9751)
    builder.setAttribute(app, kAXMainWindowAttribute as String, window)
    let controls = attachTrackHeaderRail(
        builder, window: window, siblings: [], baseID: 9_760,
        volume: (value: 173, min: 0, max: 233),
        pan: (value: 64, min: 0, max: 127)
    )
    let channel = makeAXBackedAccessibilityChannel(
        builder: builder, app: app,
        logicRuntime: nudgeResponsiveLogicRuntime(builder, app: app, valueWrites: .ignored)
    )

    let volume = AXValueExtractors.logicMixerFaderPositionToContract(147.0 / 233.0)
    let result = await channel.execute(operation: "mixer.set_volume", params: ["index": "0", "value": String(volume)])
    let obj = decodeAccessibilityJSON(result.message)
    #expect(headerRaw(builder, controls.volume) == 143)
    #expect(try #require(obj["verified"] as? Bool))
    #expect(!(try #require(obj["reached_exact"] as? Bool)))
    #expect((obj["fine_steps"] as? NSNumber)?.intValue == 1, "a write that did not move was repeated")
}

/// #973 — on a normalized 0...1 header slider a "raw unit" is the whole travel, so the fine phase
/// must not run there and `reached_exact` must not call 0.6 and 0.9 the same position.
@Test func testMixerFinePhaseSkipsANormalizedSliderRange() async throws {
    let builder = FakeAXRuntimeBuilder()
    let app = builder.element(9770)
    let window = builder.element(9771)
    builder.setAttribute(app, kAXMainWindowAttribute as String, window)
    let controls = attachTrackHeaderRail(
        builder, window: window, siblings: [], baseID: 9_780,
        volume: (value: 0.6, min: 0, max: 1),
        pan: (value: 64, min: 0, max: 127)
    )
    let channel = makeAXBackedAccessibilityChannel(
        builder: builder, app: app, logicRuntime: nudgeResponsiveLogicRuntime(builder, app: app)
    )

    let result = await channel.execute(operation: "mixer.set_volume", params: ["index": "0", "value": "0.9"])
    let obj = decodeAccessibilityJSON(result.message)
    #expect(headerRaw(builder, controls.volume) == 0.6, "the fine phase moved a normalized slider")
    #expect((obj["fine_steps"] as? NSNumber)?.intValue == 0)
    #expect(!(try #require(obj["reached_exact"] as? Bool)), "0.6 was reported as exactly 0.9")
}

/// #973: reversing off a rail leaves pan with nine fine steps to cover.
/// Header volume avoids that crossing and reaches the same precision in one step.
@Test(arguments: [
    (control: "volume", start: 2.0, targetRaw: 1.25, expected: 1.0),
    (control: "volume", start: 231.0, targetRaw: 231.75, expected: 232.0),
    (control: "pan", start: 2.0, targetRaw: 1.25, expected: 1.0),
    (control: "pan", start: 125.0, targetRaw: 125.75, expected: 126.0),
])
func testMixerFinePhaseCoversADetentReversedOffARail(
    control: String, start: Double, targetRaw: Double, expected: Double
) async throws {
    let builder = FakeAXRuntimeBuilder()
    let app = builder.element(9790)
    let window = builder.element(9791)
    builder.setAttribute(app, kAXMainWindowAttribute as String, window)
    let controls = attachTrackHeaderRail(
        builder, window: window, siblings: [], baseID: 9_800,
        volume: (value: control == "volume" ? start : 173, min: 0, max: 233),
        pan: (value: control == "pan" ? start : 64, min: 0, max: 127)
    )
    let channel = makeAXBackedAccessibilityChannel(
        builder: builder, app: app, logicRuntime: nudgeResponsiveLogicRuntime(builder, app: app)
    )

    let value = control == "volume"
        ? AXValueExtractors.logicMixerFaderPositionToContract(targetRaw / 233.0)
        : (targetRaw - 63.5) / 63.5
    let result = await channel.execute(operation: "mixer.set_\(control)", params: ["index": "0", "value": String(value)])
    let obj = decodeAccessibilityJSON(result.message)
    #expect(headerRaw(builder, control == "volume" ? controls.volume : controls.pan) == expected)
    #expect(try #require(obj["reached_exact"] as? Bool))
    let volume = control == "volume"
    #expect(obj["observed_raw"] as? Double == expected)
    #expect(obj["nudge_steps"] as? Int == (volume ? 0 : 1))
    #expect(obj["fine_steps"] as? Int == (volume ? 1 : 9))
    #expect(builder.actionCalls.count == (volume ? 0 : 2))
}

/// #973 review — a hypothetical Logic whose value write moves ten raw units. A write that leaves
/// the slider further from the target is reported, even inside the half-detent tolerance.
@Test func testMixerFinePhaseReportsAWriteThatMovedAway() async throws {
    let builder = FakeAXRuntimeBuilder()
    let app = builder.element(9810)
    let window = builder.element(9811)
    builder.setAttribute(app, kAXMainWindowAttribute as String, window)
    let controls = attachTrackHeaderRail(
        builder, window: window, siblings: [], baseID: 9_820,
        volume: (value: 173, min: 0, max: 233),
        pan: (value: 64, min: 0, max: 127)
    )
    let channel = makeAXBackedAccessibilityChannel(
        builder: builder, app: app,
        logicRuntime: nudgeResponsiveLogicRuntime(builder, app: app, valueWrites: .tenRawTowardWritten)
    )

    let volume = AXValueExtractors.logicMixerFaderPositionToContract(147.0 / 233.0)
    let result = await channel.execute(operation: "mixer.set_volume", params: ["index": "0", "value": String(volume)])
    let obj = decodeAccessibilityJSON(result.message)
    #expect(headerRaw(builder, controls.volume) == 153)
    #expect(obj["state"] as? String == "B")
    #expect(obj["reason"] as? String == "readback_mismatch")
    #expect((obj["observed_raw"] as? NSNumber)?.doubleValue == 153)
    #expect(obj["reason_detail"] is String)
    #expect((obj["fine_steps"] as? NSNumber)?.intValue == 1)
}

/// #973 review — the loop read a write moving away and the final read then failed. The loop's read
/// is still an observation, so it is a mismatch that names the lost read, not a bare
/// `readback_unavailable`.
@Test func testMixerFinePhaseReportsAWriteSeenMovingAwayWhenTheFinalReadFails() async throws {
    let builder = FakeAXRuntimeBuilder()
    let app = builder.element(9850)
    let window = builder.element(9851)
    builder.setAttribute(app, kAXMainWindowAttribute as String, window)
    let controls = attachTrackHeaderRail(
        builder, window: window, siblings: [], baseID: 9_860,
        volume: (value: 173, min: 0, max: 233),
        pan: (value: 64, min: 0, max: 127)
    )
    let channel = makeAXBackedAccessibilityChannel(
        builder: builder, app: app,
        logicRuntime: nudgeResponsiveLogicRuntime(
            builder, app: app, valueWrites: .tenRawTowardWritten, sliderReadsFailAfterValueWrite: true
        )
    )

    let volume = AXValueExtractors.logicMixerFaderPositionToContract(147.0 / 233.0)
    let result = await channel.execute(operation: "mixer.set_volume", params: ["index": "0", "value": String(volume)])
    let obj = decodeAccessibilityJSON(result.message)
    #expect(headerRaw(builder, controls.volume) == 153)
    #expect(obj["state"] as? String == "B")
    #expect(obj["reason"] as? String == "readback_mismatch")
    #expect(obj["observed_raw"] is NSNull)
    // Required first: measured here, an expectation comparing an optional-chained `contains` with a
    // Bool literal recorded no issue when the detail was nil, so the omission it was meant to catch passed.
    let detail = try #require(obj["reason_detail"] as? String, "a write seen moving away went unreported")
    #expect(detail.contains("the final read failed"))
    #expect((obj["fine_steps"] as? NSNumber)?.intValue == 1)
}

/// #973 review — on a normalized slider one detent clamps to a rail, so a request for that rail is
/// reached exactly, and `reached_exact` says so by equality rather than by rounding.
@Test(arguments: [(start: 0.4, requested: 1.0), (start: 0.6, requested: 0.0)])
func testMixerNormalizedSliderReportsAnExactRail(start: Double, requested: Double) async throws {
    let builder = FakeAXRuntimeBuilder()
    let app = builder.element(9870)
    let window = builder.element(9871)
    builder.setAttribute(app, kAXMainWindowAttribute as String, window)
    let controls = attachTrackHeaderRail(
        builder, window: window, siblings: [], baseID: 9_880,
        volume: (value: start, min: 0, max: 1),
        pan: (value: 64, min: 0, max: 127)
    )
    let channel = makeAXBackedAccessibilityChannel(
        builder: builder, app: app, logicRuntime: nudgeResponsiveLogicRuntime(builder, app: app)
    )

    let result = await channel.execute(operation: "mixer.set_volume", params: ["index": "0", "value": String(requested)])
    let obj = decodeAccessibilityJSON(result.message)
    #expect(headerRaw(builder, controls.volume) == requested)
    #expect((obj["fine_steps"] as? NSNumber)?.intValue == 0)
    #expect(try #require(obj["reached_exact"] as? Bool), "an exact rail was reported as not exact")
}

/// #973 review — the case that tells equality from rounding: a request for 0.9 clamps to the 1.0
/// rail, which rounds to the same whole number, so only equality reports it as not exact.
@Test func testMixerNormalizedSliderReportsARailPastTheRequestAsNotExact() async throws {
    let builder = FakeAXRuntimeBuilder()
    let app = builder.element(9890)
    let window = builder.element(9891)
    builder.setAttribute(app, kAXMainWindowAttribute as String, window)
    let controls = attachTrackHeaderRail(
        builder, window: window, siblings: [], baseID: 9_900,
        volume: (value: 0.4, min: 0, max: 1),
        pan: (value: 64, min: 0, max: 127)
    )
    let channel = makeAXBackedAccessibilityChannel(
        builder: builder, app: app, logicRuntime: nudgeResponsiveLogicRuntime(builder, app: app)
    )

    let result = await channel.execute(operation: "mixer.set_volume", params: ["index": "0", "value": "0.9"])
    let obj = decodeAccessibilityJSON(result.message)
    #expect(headerRaw(builder, controls.volume) == 1.0)
    #expect((obj["fine_steps"] as? NSNumber)?.intValue == 0)
    let reachedExact = try #require(obj["reached_exact"] as? Bool)
    #expect(!reachedExact, "a rail past the request was reported as exact")
}

/// #973 review — moving to the other side of the target at the same distance is a rounding tie,
/// not a worse position, so the detent tolerance still decides the result.
@Test func testMixerFinePhaseTreatsAnEqualDistanceMoveAsATie() async throws {
    let builder = FakeAXRuntimeBuilder()
    let app = builder.element(9830)
    let window = builder.element(9831)
    builder.setAttribute(app, kAXMainWindowAttribute as String, window)
    let controls = attachTrackHeaderRail(
        builder, window: window, siblings: [], baseID: 9_840,
        volume: (value: 173, min: 0, max: 233),
        pan: (value: 64, min: 0, max: 127)
    )
    let channel = makeAXBackedAccessibilityChannel(
        builder: builder, app: app,
        logicRuntime: nudgeResponsiveLogicRuntime(builder, app: app, valueWrites: .tenRawTowardWritten)
    )

    let volume = AXValueExtractors.logicMixerFaderPositionToContract(148.0 / 233.0)
    let result = await channel.execute(operation: "mixer.set_volume", params: ["index": "0", "value": String(volume)])
    let obj = decodeAccessibilityJSON(result.message)
    #expect(headerRaw(builder, controls.volume) == 153)
    #expect(obj["state"] as? String == "A")
    #expect(obj["reason_detail"] == nil)
}

// MARK: - #304 set_tempo must not read its own typed text as the project's tempo

/// The tempo fixture, plus a one-button top-level `AXDialog` alert that is either already present
/// or is raised by the write. Logic raises exactly this shape when a project holds more than one
/// tempo event: measured live 2026-09-14, the field kept the typed 144, the tempo map stayed at
/// 120 on both rows, and `경고` said to use the Tempo List editor instead.
private func makeTempoFixtureWithAlert(
    builder: FakeAXRuntimeBuilder,
    tempoValue: Double,
    alertPresent: Bool
) -> (app: AXUIElement, slider: AXUIElement, alert: AXUIElement) {
    let fixture = makeTempoSliderFixture(builder: builder, tempoValue: tempoValue)
    let alert = builder.element(7190)
    let alertButton = builder.element(7191)
    builder.setAttribute(alert, kAXRoleAttribute as String, kAXWindowRole as String)
    builder.setAttribute(alert, kAXSubroleAttribute as String, kAXDialogSubrole as String)
    builder.setAttribute(alert, kAXModalAttribute as String, true)
    builder.setChildren(alert, [alertButton])
    builder.setAttribute(alertButton, kAXRoleAttribute as String, kAXButtonRole as String)
    builder.setAttribute(alertButton, kAXTitleAttribute as String, "확인")

    // The arrange window must answer AXModal EXPLICITLY. A window that returns no value for it
    // retires the whole poll as unreadable, and an unreadable poll finds no alert — the fixture
    // would then pass for the wrong reason.
    let window = builder.element(7101)
    builder.setAttribute(window, kAXRoleAttribute as String, kAXWindowRole as String)
    builder.setAttribute(window, kAXModalAttribute as String, false)
    builder.setAttribute(
        fixture.app,
        kAXWindowsAttribute as String,
        alertPresent ? [alert, window] : [window]
    )
    return (fixture.app, fixture.slider, alert)
}

@Test func testSetTempoRefusesWhenLogicAnswersTheWriteWithAnAlert() async {
    // The defect this pins: every success branch verified by reading the SAME field it had just
    // typed into. A field holding "144" is not the project holding 144 — and when Logic refuses,
    // it says so with a modal rather than by changing the field back. Reported State A with
    // verified:true while the tempo map did not move.
    let builder = FakeAXRuntimeBuilder()
    let fixture = makeTempoFixtureWithAlert(builder: builder, tempoValue: 120.0, alertPresent: false)
    let alert = fixture.alert
    let window = builder.element(7101)
    let channel = makeAXBackedAccessibilityChannel(
        builder: builder,
        app: fixture.app,
        logicRuntime: builder.makeLogicRuntime(
            appElement: fixture.app,
            setAttributeHandler: { element, attribute, value in
                // The write "lands" in the field, and raises the alert — Logic's actual answer.
                guard element == fixture.slider, attribute == kAXValueAttribute as String else { return false }
                builder.setAttribute(fixture.slider, kAXValueAttribute as String, value)
                builder.setAttribute(fixture.app, kAXWindowsAttribute as String, [alert, window])
                return true
            },
            performActionHandler: { element, _ in
                if element == fixture.slider {
                    builder.setAttribute(fixture.app, kAXWindowsAttribute as String, [alert, window])
                }
                return true
            }
        )
    )

    let result = await channel.execute(operation: "transport.set_tempo", params: ["tempo": "144"])

    let obj = decodeAccessibilityJSON(result.message)
    #expect(!result.isSuccess)
    #expect(!((obj["success"] as? Bool)!))
    #expect(obj["error"] as? String == "readback_lost_after_write")
    #expect(obj["blocking_modal"] as? String == "informational_alert")
    // An annotation, not a causal claim. This says only that no blocker was OBSERVED before —
    // the refusal itself rests on the blocker being present NOW, whoever raised it.
    #expect(!((obj["blocker_present_before_write"] as? Bool)!))
    #expect(obj["blocker_scan_before_write"] as? String == "complete")
    // `readback_lost_after_write` is in `terminalErrorCodes`, a set whose own comment said these
    // codes were exclusive to `logic_plugins.*`. This operation now emits one, so the reason that
    // is still safe gets asserted rather than re-argued: `transport.set_tempo` routes to
    // `[.accessibility]` alone, and a single-channel chain's State C envelope is returned verbatim,
    // so the caller receives THIS envelope rather than a `channels_exhausted` wrapper.
    #expect(HonestContract.terminalErrorCodes.contains("readback_lost_after_write"))
    #expect(ChannelRouter.v2RoutingTable["transport.set_tempo"] == [ChannelID.accessibility])
    #expect(obj["state"] as? String == "C")
    #expect((obj["write_attempted"] as? Bool)!)
    #expect(obj["verified"] == nil)
}

@Test func testSetTempoWritesNothingWhileABlockerIsUp() async {
    // While a blocker is up the tempo cannot be read as the project's, so nothing is written.
    let builder = FakeAXRuntimeBuilder()
    let fixture = makeTempoFixtureWithAlert(builder: builder, tempoValue: 120.0, alertPresent: true)
    let channel = makeAXBackedAccessibilityChannel(
        builder: builder,
        app: fixture.app,
        logicRuntime: nudgeResponsiveLogicRuntime(builder, app: fixture.app)
    )

    let result = await channel.execute(operation: "transport.set_tempo", params: ["tempo": "130"])

    let obj = decodeAccessibilityJSON(result.message)
    #expect(!result.isSuccess)
    #expect(obj["error"] as? String == "unsupported_state")
    #expect(!((obj["write_attempted"] as? Bool)!))
    #expect((builder.attributeValue(fixture.slider, kAXValueAttribute as String) as? NSNumber)?.doubleValue == 120)
}

/// Measured on Logic 13.0: with two events the control bar shows a whole number that the map did not take.
@Test("several tempo events are refused before anything is written", arguments: ["130", "121", "120.5"])
func testSetTempoRefusesSeveralTempoEvents(tempo: String) async {
    let builder = FakeAXRuntimeBuilder()
    let fixture = makeTempoSliderFixture(builder: builder, tempoValue: 120.0, events: [120, 120])
    let channel = makeAXBackedAccessibilityChannel(
        builder: builder,
        app: fixture.app,
        logicRuntime: nudgeResponsiveLogicRuntime(builder, app: fixture.app)
    )

    let result = await channel.execute(operation: "transport.set_tempo", params: ["tempo": tempo])

    let obj = decodeAccessibilityJSON(result.message)
    #expect(!result.isSuccess)
    #expect(obj["error"] as? String == "not_supported")
    #expect(obj["tempo_events"] as? Int == 2)
    #expect(!((obj["write_attempted"] as? Bool)!))
    #expect(builder.setCalls.isEmpty)
    #expect(builder.actionCalls.isEmpty)
    #expect((builder.attributeValue(fixture.slider, kAXValueAttribute as String) as? NSNumber)?.doubleValue == 120)
}

/// The reading of 2026-12-23: the control bar shows 130, the map is at 120, and no alert is up yet.
@Test func testSetTempoDoesNotBelieveTheControlBarOverTheTempoList() async {
    let builder = FakeAXRuntimeBuilder()
    let fixture = makeTempoSliderFixture(builder: builder, tempoValue: 120.0)
    let channel = makeAXBackedAccessibilityChannel(
        builder: builder,
        app: fixture.app,
        logicRuntime: nudgeResponsiveLogicRuntime(builder, app: fixture.app)
    )

    let written = await channel.execute(operation: "transport.set_tempo", params: ["tempo": "130"])
    let after = decodeAccessibilityJSON(written.message)
    #expect((builder.attributeValue(fixture.slider, kAXValueAttribute as String) as? NSNumber)?.doubleValue == 130)
    #expect(!written.isSuccess)
    #expect(after["error"] as? String == "readback_mismatch")
    #expect((after["observed"] as? Double) == 120)
    #expect((after["control_bar_tempo"] as? Double) == 130)

    // The control goes on showing 130; asking for it again is not "already there".
    let again = decodeAccessibilityJSON(
        await channel.execute(operation: "transport.set_tempo", params: ["tempo": "130"]).message)
    #expect(again["error"] as? String == "unsupported_state")
    #expect(!((again["write_attempted"] as? Bool)!))
}

/// A tempo below 100 has fewer digits in the Tempo List; the tenths are counted from the right.
@Test("tenths are found whatever the number of whole digits", arguments: [(120.0, 4), (97.0, 3), (8.0, 2)])
func testSetTempoFindsTheTenths(start: Double, digit: Int) async {
    let builder = FakeAXRuntimeBuilder()
    let presses = Presses()
    let fixture = makeTempoSliderFixture(builder: builder, tempoValue: start)
    let shown = builder.element(7_290)
    let tenths = builder.makeAXRuntime().children(shown)[digit]
    let channel = makeAXBackedAccessibilityChannel(
        builder: builder,
        app: fixture.app,
        logicRuntime: builder.makeLogicRuntime(appElement: fixture.app, setAttributeHandler: nil, performActionHandler: { element, action in
            presses.add(element)
            guard element == tenths, action == kAXIncrementAction as String,
                  let now = builder.attributeValue(fixture.slider, kAXValueAttribute as String) as? Double else { return true }
            builder.setAttribute(fixture.slider, kAXValueAttribute as String, NSNumber(value: now + 0.1))
            builder.setAttribute(shown, kAXDescriptionAttribute as String, String(format: "%.4f", now + 0.1))
            return true
        })
    )

    let result = await channel.execute(operation: "transport.set_tempo", params: ["tempo": "\(start + 0.2)"])

    let obj = decodeAccessibilityJSON(result.message)
    #expect(obj["state"] as? String == "A")
    #expect(abs(((obj["observed"] as? Double) ?? 0) - (start + 0.2)) < 0.0005)
    #expect(presses.elements == [tenths, tenths])
    #expect(builder.setCalls.isEmpty)
}

/// Logic's tempo controls as measured on Logic 13.0, in thousandths: 10 BPM and 1 BPM on the control bar,
/// 0.1, 0.01 and 0.001 in the Tempo List, the range 5 to 990 where a step outside changes nothing.
@Test func testTempoStepsReachEveryTargetInsideTheRange() {
    let edges = [5_000, 5_001, 5_999, 9_500, 9_999, 10_000, 97_000, 98_999, 99_000, 99_001, 99_999, 100_000, 100_001,
                 100_999, 120_000, 120_500, 133_250, 500_005, 989_001, 989_999, 990_000]
    let spread = (0..<400).map { (5_000 + $0 * 374_761 % 985_001, 5_000 + $0 * 668_265 % 985_001) }
    for (start, target) in edges.flatMap({ start in edges.map { (start, $0) } }) + spread {
        var value = start, steps = 0
        while let step = AccessibilityChannel.tempoStep(from: value, to: target), steps < 200 {
            #expect([1, 10, 100, 1_000, 10_000].contains(abs(step)))
            #expect((5_000...990_000).contains(value + step), "\(start) to \(target): \(value) by \(step)")
            #expect(abs(target - value - step) < abs(target - value), "\(start) to \(target): \(value) by \(step)")
            value += step
            steps += 1
        }
        #expect(value == target, "\(start) to \(target) ended at \(value)")
        if abs(target - start) == 1 { #expect(steps == 1) }
        #expect(steps <= 98 + 4 * 9, "\(start) to \(target) took \(steps)")
    }
}

/// The same through the operation, with the digits Logic hides and brings back, first the requests that
/// failed on Logic 13.0 on 2026-12-23.
@Test("every step goes toward the target and stays in Logic's range", arguments: [
    (5.0, 120.5), (5.0, 9.5), (990.0, 97.5), (990.0, 133.25), (97.0, 99.999), (99.999, 100.0), (100.999, 99.0),
    (100.0, 99.0), (99.0, 100.0), (100.0, 120.5), (120.0, 5.0),
    (5.0, 5.001), (5.001, 5.0), (100.0, 99.999), (989.999, 990.0), (990.0, 989.999), (999.0 / 100, 10.001), (120.5, 990.0), (9.999, 10.0), (120.0, 127.659574),
])
func testSetTempoStepsTowardTheTarget(start: Double, target: Double) async {
    final class Path: @unchecked Sendable { var values: [Int] = [] }
    let path = Path()
    let builder = FakeAXRuntimeBuilder()
    let fixture = makeTempoSliderFixture(builder: builder, tempoValue: start)
    let shown = builder.element(7_290)
    let now: @Sendable () -> Int = {
        Int((((builder.attributeValue(fixture.slider, kAXValueAttribute as String) as? Double) ?? 0) * 1_000).rounded())
    }
    let move: @Sendable (Int) -> Void = { by in
        let next = now() + by
        path.values.append(next)
        guard (5_000...990_000).contains(next) else { return }
        let text = String(format: "%.4f", Double(next) / 1_000)
        // The control bar keeps a Float.
        builder.setAttribute(fixture.slider, kAXValueAttribute as String, NSNumber(value: Double(Float(Double(next) / 1_000))))
        builder.setAttribute(shown, kAXDescriptionAttribute as String, text)
        builder.setChildren(shown, (0..<text.count - 1).map { index in
            let digit = builder.element(7_400 + index)
            builder.setRole(digit, kAXSliderRole as String)
            builder.setAttribute(digit, kAXDescriptionAttribute as String, "Segment \(index)")
            return digit
        })
    }
    let channel = makeAXBackedAccessibilityChannel(
        builder: builder,
        app: fixture.app,
        logicRuntime: builder.makeLogicRuntime(
            appElement: fixture.app,
            setAttributeHandler: { element, _, value in
                guard element == fixture.slider, let wanted = (value as? NSNumber)?.doubleValue else { return true }
                move(wanted * 1_000 > Double(now()) ? 1_000 : -1_000)
                return true
            },
            performActionHandler: { element, action in
                let sign = action == kAXIncrementAction as String ? 1 : -1
                if element == fixture.slider { move(sign * 10_000); return true }
                let row = builder.makeAXRuntime().children(shown)
                if let index = row.firstIndex(of: element), let size = [3: 100, 2: 10, 1: 1][row.count - index] {
                    move(sign * size)
                }
                return true
            }
        )
    )

    let result = await channel.execute(operation: "transport.set_tempo", params: ["tempo": "\(target)"])

    let goal = Int((target * 1_000).rounded()), first = Int((start * 1_000).rounded())
    let obj = decodeAccessibilityJSON(result.message)
    #expect(obj["state"] as? String == "A", "\(result.message)")
    #expect(Int((((obj["observed"] as? Double) ?? 0) * 1_000).rounded()) == goal)
    #expect(path.values.last == goal)
    #expect(path.values.allSatisfy { $0 >= min(first, goal) && $0 <= max(first, goal) }, "\(path.values)")
}

/// The second step lands elsewhere, or the control cannot be read after it: nothing follows it.
@Test("a step that does not read as expected is the last one", arguments: [true, false])
func testSetTempoStopsAtTheFirstUnexpectedReading(readable: Bool) async {
    let builder = FakeAXRuntimeBuilder()
    let presses = Presses()
    let fixture = makeTempoSliderFixture(builder: builder, tempoValue: 120.0)
    let channel = makeAXBackedAccessibilityChannel(
        builder: builder,
        app: fixture.app,
        logicRuntime: builder.makeLogicRuntime(appElement: fixture.app, setAttributeHandler: nil, performActionHandler: { element, _ in
            presses.add(element)
            guard element == fixture.slider else { return true }
            let first = (builder.attributeValue(element, kAXValueAttribute as String) as? Double) == 120
            if first || readable {
                builder.setAttribute(element, kAXValueAttribute as String, NSNumber(value: first ? 130.0 : 133.0))
                builder.setAttribute(builder.element(7_290), kAXDescriptionAttribute as String, first ? "130.0000" : "133.0000")
            } else {
                builder.removeAttribute(element, kAXValueAttribute as String)
            }
            return true
        })
    )

    let result = await channel.execute(operation: "transport.set_tempo", params: ["tempo": "160"])

    let obj = decodeAccessibilityJSON(result.message)
    #expect(obj["state"] as? String == (readable ? "C" : "B"))
    #expect(obj["steps_sent"] as? Int == 2)
    #expect((obj["last_confirmed"] as? Double) == 130)
    #expect((obj["requested"] as? Double) == 160)
    #expect((obj["observed"] as? Double) == (readable ? 133 : 130))
    #expect(presses.elements == [fixture.slider, fixture.slider])
}

/// Measured on Logic 13.0: right after a whole step the event's row cannot be read, then it still shows the old tempo.
/// When the row stays away the whole step is not taken back or repeated, and the answer is State B.
@Test("the row is waited for before the first decimal", arguments: [true, false])
func testSetTempoWaitsForTheRowBeforeTheFirstDecimal(comesBack: Bool) async {
    final class Reads: @unchecked Sendable { var left = 0 }
    let presses = Presses()
    let reads = Reads()
    let builder = FakeAXRuntimeBuilder()
    let fixture = makeTempoSliderFixture(builder: builder, tempoValue: 120.0)
    let shown = builder.element(7_290)
    let tenths = builder.makeAXRuntime().children(shown)[4]
    let channel = makeAXBackedAccessibilityChannel(
        builder: builder,
        app: fixture.app,
        logicRuntime: builder.makeLogicRuntime(
            appElement: fixture.app,
            attributeValueHandler: { element, attribute in
                guard element == shown, attribute == kAXDescriptionAttribute as String, reads.left > 0 else { return AnyObject??.none }
                guard comesBack else { return .some(nil) }
                reads.left -= 1
                return reads.left > 3 ? .some(nil) : .some("120.0000" as NSString)
            },
            setAttributeHandler: nil,
            performActionHandler: { element, _ in
                presses.add(element)
                if element == fixture.slider {
                    builder.setAttribute(element, kAXValueAttribute as String, NSNumber(value: 130.0))
                    builder.setAttribute(shown, kAXDescriptionAttribute as String, "130.0000")
                    reads.left = 6
                } else if element == tenths {
                    #expect(reads.left == 0)
                    builder.setAttribute(fixture.slider, kAXValueAttribute as String, NSNumber(value: 130.1))
                    builder.setAttribute(shown, kAXDescriptionAttribute as String, "130.1000")
                }
                return true
            }
        )
    )

    let result = await channel.execute(operation: "transport.set_tempo", params: ["tempo": "130.1"])

    let obj = decodeAccessibilityJSON(result.message)
    guard comesBack else {
        #expect(obj["state"] as? String == "B", "\(result.message)")
        #expect(obj["steps_sent"] as? Int == 1)
        #expect((obj["last_confirmed"] as? Double) == 130)
        #expect(presses.elements == [fixture.slider])
        return
    }
    #expect(obj["state"] as? String == "A", "\(result.message)")
    #expect(obj["steps_sent"] as? Int == 2)
    #expect((obj["observed"] as? Double) == 130.1)
    #expect(presses.elements == [fixture.slider, tenths])
}

/// The write went out and the Tempo List cannot be read any more: not confirmed, not repeated.
@Test func testSetTempoIsStateBWhenTheTempoListIsGoneAfterTheWrite() async {
    let builder = FakeAXRuntimeBuilder()
    let presses = Presses()
    let fixture = makeTempoSliderFixture(builder: builder, tempoValue: 120.0)
    let window = builder.element(7101), bar = builder.element(7102)
    let channel = makeAXBackedAccessibilityChannel(
        builder: builder,
        app: fixture.app,
        logicRuntime: builder.makeLogicRuntime(appElement: fixture.app, setAttributeHandler: nil, performActionHandler: { element, _ in
            presses.add(element)
            guard element == fixture.slider else { return true }
            builder.setAttribute(element, kAXValueAttribute as String, NSNumber(value: 130.0))
            builder.setChildren(window, [bar])
            return true
        })
    )

    let result = await channel.execute(operation: "transport.set_tempo", params: ["tempo": "130"])

    let obj = decodeAccessibilityJSON(result.message)
    #expect(obj["state"] as? String == "B")
    #expect(obj["reason"] as? String == "readback_unavailable")
    #expect((obj["control_bar_tempo"] as? Double) == 130)
    #expect((obj["write_attempted"] as? Bool)!)
    #expect(presses.elements == [fixture.slider])
}

/// The playhead stands in the second event's range, where the control shows the requested tempo.
@Test func testSetTempoSecondEventsTempoIsNotTheProjects() async {
    let builder = FakeAXRuntimeBuilder()
    let fixture = makeTempoSliderFixture(builder: builder, tempoValue: 110.0, events: [120, 110])
    let channel = makeAXBackedAccessibilityChannel(builder: builder, app: fixture.app)

    let result = await channel.execute(operation: "transport.set_tempo", params: ["tempo": "110"])

    let obj = decodeAccessibilityJSON(result.message)
    #expect(!result.isSuccess)
    #expect(obj["tempo_events"] as? Int == 2)
    #expect(!((obj["write_attempted"] as? Bool)!))
}

/// A dialog that comes up after the write is named and left to its owner, one or two of them.
@Test("a dialog after the write stays open", arguments: [1, 2])
func testSetTempoLeavesADialogAfterTheWriteAlone(dialogs: Int) async {
    let builder = FakeAXRuntimeBuilder()
    let presses = Presses()
    let fixture = makeTempoFixtureWithAlert(builder: builder, tempoValue: 120.0, alertPresent: false)
    let window = builder.element(7101), second = builder.element(7_195), button = builder.element(7_196)
    builder.setRole(second, kAXWindowRole as String)
    builder.setAttribute(second, kAXSubroleAttribute as String, kAXDialogSubrole as String)
    builder.setAttribute(second, kAXModalAttribute as String, true)
    builder.setChildren(second, [button])
    builder.setRole(button, kAXButtonRole as String)
    builder.setAttribute(button, kAXTitleAttribute as String, "확인")
    let shown = (dialogs == 1 ? [fixture.alert] : [fixture.alert, second]) + [window]
    let channel = makeAXBackedAccessibilityChannel(
        builder: builder,
        app: fixture.app,
        logicRuntime: builder.makeLogicRuntime(
            appElement: fixture.app,
            setAttributeHandler: { _, _, _ in true },
            performActionHandler: { element, _ in
                presses.add(element)
                guard element == fixture.slider else { return true }
                builder.setAttribute(fixture.slider, kAXValueAttribute as String, NSNumber(value: 130.0))
                builder.setAttribute(fixture.app, kAXWindowsAttribute as String, shown)
                return true
            }
        )
    )

    let result = await channel.execute(operation: "transport.set_tempo", params: ["tempo": "130"])

    let obj = decodeAccessibilityJSON(result.message)
    #expect(!result.isSuccess)
    #expect(obj["error"] as? String == "readback_lost_after_write")
    #expect(obj["blocking_modal"] is String)
    #expect(presses.elements == [fixture.slider])
}

/// The old code answered 120 to 120.5 as verified, within one BPM, when nothing had moved.
@Test("without the Tempo List nothing is written", arguments: ["130", "120.5"])
func testSetTempoWritesNothingWithoutTheTempoList(tempo: String) async {
    let builder = FakeAXRuntimeBuilder()
    let fixture = makeTempoSliderFixture(builder: builder, tempoValue: 120.0, events: [])
    let channel = makeAXBackedAccessibilityChannel(
        builder: builder,
        app: fixture.app,
        logicRuntime: nudgeResponsiveLogicRuntime(builder, app: fixture.app)
    )

    let result = await channel.execute(operation: "transport.set_tempo", params: ["tempo": tempo])

    let obj = decodeAccessibilityJSON(result.message)
    #expect(!result.isSuccess)
    #expect(!((obj["write_attempted"] as? Bool)!))
    #expect((builder.attributeValue(fixture.slider, kAXValueAttribute as String) as? NSNumber)?.doubleValue == 120)
}

@Test func testSetTempoRefusesWhenTheModalScanCannotComplete() async {
    // The blocker a review found in the first version, pinned. `ModalReconciliation.classify`
    // answers `.none` for an UNREADABLE read — every signal it takes defaults to false — so a gate
    // that asks only for the kind cannot tell "nothing is blocking" from "the scan failed", and the
    // original false State A survives every failed after-read. A window that refuses to answer
    // AXModal is exactly that case.
    let builder = FakeAXRuntimeBuilder()
    let fixture = makeTempoSliderFixture(builder: builder, tempoValue: 120.0)
    let unreadable = builder.element(7195)
    builder.setAttribute(unreadable, kAXRoleAttribute as String, kAXWindowRole as String)
    builder.setAttribute(unreadable, kAXSubroleAttribute as String, kAXDialogSubrole as String)
    // No AXModal value at all: the read fails rather than answering false.
    builder.setAttribute(fixture.app, kAXWindowsAttribute as String, [unreadable, builder.element(7101)])
    let channel = makeAXBackedAccessibilityChannel(
        builder: builder,
        app: fixture.app,
        logicRuntime: nudgeResponsiveLogicRuntime(builder, app: fixture.app)
    )

    let result = await channel.execute(operation: "transport.set_tempo", params: ["tempo": "130"])

    let obj = decodeAccessibilityJSON(result.message)
    #expect(!result.isSuccess)
    #expect(obj["error"] as? String == "readback_lost_after_write")
    #expect(obj["blocking_modal"] as? String == "unreadable_modal_scan")
    // An unreadable scan SAW nothing. Reporting it as a blocker sighting would put an observation
    // in the response that nobody made, which is the shape of the defect this whole change is about.
    #expect(!((obj["blocker_present_before_write"] as? Bool)!))
    #expect(obj["blocker_scan_before_write"] as? String == "unreadable")
    #expect(obj["verified"] == nil)
}

/// #904: the qualification oracles for Cycle and Count In read the receipt this channel emits, so
/// they are checked against that receipt rather than against a fixture written from the oracle.
/// The control is titled in English and in Korean; the receipt's `button` and `control` carry the
/// operation's `reportAs` token either way, and the oracle must accept both runs and refuse the
/// same receipt once its `control` carries the Korean label instead.
@Test(arguments: [
    ("transport.toggle_cycle", "Cycle"),
    ("transport.toggle_cycle", "사이클"),
    ("transport.toggle_count_in", "Count In"),
    ("transport.toggle_count_in", "카운트 인"),
])
func semanticOracleAcceptsTheControlBarToggleReceipt(operation: String, title: String) async throws {
    let builder = FakeAXRuntimeBuilder()
    let app = builder.element(190)
    let window = builder.element(191)
    let controlBar = builder.element(192)
    let checkbox = builder.element(193)

    builder.setAttribute(app, kAXMainWindowAttribute as String, window)
    builder.setChildren(window, [controlBar])
    builder.setAttribute(controlBar, kAXRoleAttribute as String, kAXGroupRole as String)
    builder.setAttribute(controlBar, kAXDescriptionAttribute as String, "Control Bar")
    builder.setChildren(controlBar, [checkbox])
    builder.setAttribute(checkbox, kAXRoleAttribute as String, kAXCheckBoxRole as String)
    builder.setAttribute(checkbox, kAXTitleAttribute as String, title)
    builder.setAttribute(checkbox, kAXValueAttribute as String, NSNumber(value: false))

    let logicRuntime = builder.makeLogicRuntime(
        appElement: app,
        setAttributeHandler: nil,
        performActionHandler: { element, action in
            if element == checkbox && action == kAXPressAction as String {
                builder.setAttribute(checkbox, kAXValueAttribute as String, NSNumber(value: true))
            }
            return true
        }
    )
    let channel = makeAXBackedAccessibilityChannel(
        builder: builder,
        app: app,
        logicRuntime: logicRuntime,
        controlBarMouseRuntime: ControlBarMouseRecorder().runtime()
    )

    let result = await channel.execute(operation: operation, params: [:])
    let object = decodeAccessibilityJSON(result.message)
    #expect(result.isSuccess)
    #expect(object["state"] as? String == "A")

    let oracle = operation == "transport.toggle_cycle"
        ? SemanticOracleTable.transportToggleCycle
        : SemanticOracleTable.transportToggleCountIn
    let verdict = try #require(
        oracle.evaluate(responseData: Data(result.message.utf8), readbackData: Data("{}".utf8))
    )
    #expect(verdict)

    // The same receipt with `control` set to the label the oracle used to expect must be refused,
    // so accepting the honest receipt is not the oracle having stopped reading the field.
    var forged = try #require(
        try JSONSerialization.jsonObject(with: Data(result.message.utf8)) as? [String: Any]
    )
    forged["control"] = operation == "transport.toggle_cycle" ? "사이클" : "카운트 인"
    let forgedVerdict = try #require(
        oracle.evaluate(
            responseData: try JSONSerialization.data(withJSONObject: forged),
            readbackData: Data("{}".utf8)
        )
    )
    #expect(!forgedVerdict)
}

// MARK: - #1097: a target selected alongside another row is not a verified selection

/// Two track headers, each with a name field, and a selection model: selecting a header through
/// `AXSelectedChildren` on the rail or `AXPress` on the header marks it selected and, unless
/// `additive`, every other header unselected. `additive` is what Logic did after the CGEvent rung's
/// Option-Command-S (lpm-evidence/1029/probe-kc-ko.json): the selection was added to.
private struct Issue1097Rail {
    let builder: FakeAXRuntimeBuilder
    let app: AXUIElement
    let headers: [AXUIElement]
    let nameFields: [AXUIElement]
    let runtime: AXLogicProElements.Runtime

    init(selected: [Bool?], additive: Bool) {
        let builder = FakeAXRuntimeBuilder()
        let app = builder.element(9700)
        let window = builder.element(9701)
        let rail = builder.element(9702)
        let headers = selected.indices.map { builder.element(9710 + $0) }
        let nameFields = selected.indices.map { builder.element(9720 + $0) }
        builder.setAttribute(app, kAXMainWindowAttribute as String, window)
        builder.setChildren(window, [rail])
        // #1600: track.select reads Logic's focus first and refuses when an editor cannot be ruled out.
        builder.setAttribute(app, kAXFocusedUIElementAttribute as String, rail)
        builder.setAttribute(rail, kAXRoleAttribute as String, kAXListRole as String)
        builder.setAttribute(rail, kAXIdentifierAttribute as String, "Track Headers")
        builder.setChildren(rail, headers)
        for (offset, header) in headers.enumerated() {
            builder.setAttribute(header, kAXRoleAttribute as String, kAXLayoutItemRole as String)
            builder.setAttribute(header, kAXTitleAttribute as String, "Track \(offset + 1)")
            if let state = selected[offset] {
                builder.setAttribute(header, kAXSelectedAttribute as String, state)
            }
            builder.setChildren(header, [nameFields[offset]])
            builder.setAttribute(nameFields[offset], kAXRoleAttribute as String, kAXStaticTextRole as String)
            builder.setAttribute(nameFields[offset], kAXValueAttribute as String, "Track \(offset + 1)")
        }
        let select: @Sendable ([AXUIElement]) -> Void = { chosen in
            for header in headers {
                if chosen.contains(where: { CFEqual($0, header) }) {
                    builder.setAttribute(header, kAXSelectedAttribute as String, true)
                } else if !additive {
                    builder.setAttribute(header, kAXSelectedAttribute as String, false)
                }
            }
        }
        self.builder = builder
        self.app = app
        self.headers = headers
        self.nameFields = nameFields
        self.runtime = builder.makeLogicRuntime(
            appElement: app,
            setAttributeHandler: { element, attribute, value in
                if CFEqual(element, rail), attribute == kAXSelectedChildrenAttribute as String {
                    select(((value as? NSArray) as? [AnyObject] ?? []).map { $0 as! AXUIElement })
                    return true
                }
                builder.setAttribute(element, attribute, value)
                return true
            },
            performActionHandler: { element, action in
                if action == kAXPressAction as String, headers.contains(where: { CFEqual($0, element) }) {
                    select([element])
                }
                return true
            }
        )
    }

    func selected() -> [Bool?] {
        headers.map { (builder.attributeValue($0, kAXSelectedAttribute as String) as? NSNumber)?.boolValue }
    }

    func name(_ index: Int) -> String? {
        builder.attributeValue(nameFields[index], kAXValueAttribute as String) as? String
    }
}

@Test func issue1097VerificationRequiresTheTargetAlone() async {
    let together = Issue1097Rail(selected: [true, true], additive: true)
    let both = await AccessibilityChannel.verifyTrackSelection(index: 0, runtime: together.runtime)
    let bothRefused = both == .notExclusive(alsoSelected: [1], unreadable: [])
    #expect(bothRefused, "\(both)")

    let unread = Issue1097Rail(selected: [true, nil], additive: true)
    let unknown = await AccessibilityChannel.verifyTrackSelection(index: 0, runtime: unread.runtime)
    let unknownRefused = unknown == .notExclusive(alsoSelected: [], unreadable: [1])
    #expect(unknownRefused, "\(unknown)")

    let alone = Issue1097Rail(selected: [true, false], additive: true)
    let verified = await AccessibilityChannel.verifyTrackSelection(index: 0, runtime: alone.runtime)
    let aloneVerified = verified == .verified
    #expect(aloneVerified, "\(verified)")
}

@Test func issue1097SelectAddedToAnotherRowIsNotStateA() async {
    let rail = Issue1097Rail(selected: [false, true], additive: true)
    let channel = makeAXBackedAccessibilityChannel(builder: rail.builder, app: rail.app, logicRuntime: rail.runtime)
    let result = await channel.execute(operation: "track.select", params: ["index": "0"])
    let states = rail.selected()
    let added = states == [true, true]
    #expect(added, "the fixture's additive selection did not happen: \(states)")
    #expect(!result.message.contains("\"verified\":true"), "\(result.message)")
    #expect(result.message.contains("\"also_selected\":[1]"), "\(result.message)")
}

@Test func issue1097SelectThatReplacesTheSelectionIsStateA() async {
    let rail = Issue1097Rail(selected: [false, true], additive: false)
    let channel = makeAXBackedAccessibilityChannel(builder: rail.builder, app: rail.app, logicRuntime: rail.runtime)
    let result = await channel.execute(operation: "track.select", params: ["index": "0"])
    let replaced = rail.selected() == [true, false]
    #expect(replaced, "\(rail.selected())")
    #expect(result.message.contains("\"verified\":true"), "\(result.message)")
}

@Test func issue1097RenameWritesNothingWhileAnotherTrackStaysSelected() async throws {
    let rail = Issue1097Rail(selected: [true, true], additive: true)
    let channel = makeAXBackedAccessibilityChannel(builder: rail.builder, app: rail.app, logicRuntime: rail.runtime)
    let result = await channel.execute(operation: "track.rename", params: ["index": "0", "name": "Lead"])
    let body = decodeAccessibilityJSON(result.message)
    #expect(!result.isSuccess, "\(result.message)")
    #expect(result.message.contains("selection_not_exclusive"), "\(result.message)")
    let terminal = try #require(body["terminal"] as? Bool)
    let humanRequired = try #require(body["human_intervention_required"] as? Bool)
    let writeAttempted = try #require(body["write_attempted"] as? Bool)
    #expect(terminal)
    #expect(body["terminal_scope"] as? String == "mcp_request_only")
    #expect(!humanRequired)
    #expect(body["human_intervention_requests"] as? Int == 0)
    #expect(body["human_dependent_transitions"] as? Int == 0)
    #expect(!writeAttempted)
    let hint = body["hint"] as? String ?? ""
    #expect(!hint.localizedCaseInsensitiveContains("deselect"))
    #expect(!hint.localizedCaseInsensitiveContains("retry"))
    let untouched = rail.name(0) == "Track 1"
    #expect(untouched, "the name field was written: \(String(describing: rail.name(0)))")
    let confirmed = rail.builder.actionCalls.contains {
        $0.elementID == rail.builder.elementID(rail.nameFields[0]) && $0.action == kAXConfirmAction as String
    }
    #expect(!confirmed)
}

@Test func issue1097RenameSelectsTheTargetAloneBeforeWriting() async {
    let rail = Issue1097Rail(selected: [true, true], additive: false)
    let channel = makeAXBackedAccessibilityChannel(builder: rail.builder, app: rail.app, logicRuntime: rail.runtime)
    let result = await channel.execute(operation: "track.rename", params: ["index": "0", "name": "Lead"])
    #expect(result.isSuccess, "\(result.message)")
    let alone = rail.selected() == [true, false]
    #expect(alone, "\(rail.selected())")
    let renamed = rail.name(0) == "Lead"
    #expect(renamed, "\(String(describing: rail.name(0)))")
}

// MARK: - post-write modal rescan (#1721 review)

private final class TempoScanScript: @unchecked Sendable {
    private let lock = NSLock()
    private var calls = 0
    /// Returns the 1-based count of this read.
    func next() -> Int { lock.lock(); defer { lock.unlock() }; calls += 1; return calls }
    var count: Int { lock.lock(); defer { lock.unlock() }; return calls }
    private var failed = 0
    func noteFailure() { lock.lock(); failed += 1; lock.unlock() }
    var failures: Int { lock.lock(); defer { lock.unlock() }; return failed }
}

@Test func testSetTempoRefusesWhenTheTempoRevertsDuringTheRescan() async {
    // TEMPO-02: the slider reads the target, the first post-write scan is incomplete, and the
    // slider reverts before the clean rescan. The earlier read must not certify State A.
    let builder = FakeAXRuntimeBuilder()
    let fixture = makeTempoFixtureWithAlert(builder: builder, tempoValue: 120.0, alertPresent: false)
    let window = builder.element(7101)
    let flaky = builder.element(7197)
    builder.setAttribute(flaky, kAXRoleAttribute as String, kAXWindowRole as String)
    builder.setAttribute(fixture.app, kAXWindowsAttribute as String, [window, flaky])
    let script = TempoScanScript()
    let channel = makeAXBackedAccessibilityChannel(
        builder: builder,
        app: fixture.app,
        logicRuntime: builder.makeLogicRuntime(
            appElement: fixture.app,
            attributeValueHandler: { element, attribute in
                guard element == flaky, attribute == (kAXModalAttribute as String) else {
                    return AnyObject??.none
                }
                // After the increment lands, the first AXModal read fails and Logic reverts to 120.
                if script.count > 0, script.failures == 0 {
                    script.noteFailure()
                    builder.setAttribute(fixture.slider, kAXValueAttribute as String, NSNumber(value: 120.0))
                    return AnyObject??.none
                }
                return .some(kCFBooleanFalse)
            },
            setAttributeHandler: { _, _, _ in false },
            performActionHandler: { element, action in
                if element == fixture.slider, action == (kAXIncrementAction as String) {
                    _ = script.next()
                    let value = (builder.attributeValue(element, kAXValueAttribute as String) as? Double) ?? 0
                    builder.setAttribute(element, kAXValueAttribute as String, NSNumber(value: value + 10))
                }
                return true
            }
        )
    )

    let result = await channel.execute(operation: "transport.set_tempo", params: ["tempo": "130"])

    let obj = decodeAccessibilityJSON(result.message)
    #expect(!result.isSuccess)
    #expect(obj["state"] as? String == "C")
    #expect(obj["error"] as? String == "readback_mismatch")
    #expect((obj["observed"] as? Double) == 120)
}
