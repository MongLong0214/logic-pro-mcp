@preconcurrency import ApplicationServices
import Foundation
import MCP
import Testing
@testable import LogicProMCP

private final class PluginBindingFixture: @unchecked Sendable {
    let builder = FakeAXRuntimeBuilder()
    let app: AXUIElement
    let window: AXUIElement
    let rail: AXUIElement
    let mixer: AXUIElement
    let headers: [AXUIElement]
    let strips: [AXUIElement]

    init(headerNames: [String] = (0..<9).map { "Track \($0)" } + ["Bass"],
         stripNames: [String] = (0..<9).map { "Track \($0)" } + ["Aux 1", "Aux 2", "Bass"]) {
        let b = builder
        app = b.element(30000)
        window = b.element(30001)
        rail = b.element(30002)
        mixer = b.element(30003)
        headers = headerNames.enumerated().map { index, name in
            let header = b.element(30100 + index)
            let field = b.element(30200 + index)
            b.setAttribute(header, kAXRoleAttribute as String, kAXLayoutItemRole as String)
            b.setAttribute(field, kAXRoleAttribute as String, kAXTextFieldRole as String)
            b.setAttribute(field, kAXDescriptionAttribute as String, name)
            b.setAttribute(field, kAXValueAttribute as String, "0")
            b.setChildren(header, [field])
            return header
        }
        strips = stripNames.enumerated().map { index, name in
            let strip = b.element(30300 + index)
            let field = b.element(30400 + index)
            b.setAttribute(strip, kAXRoleAttribute as String, kAXLayoutItemRole as String)
            b.setAttribute(strip, kAXDescriptionAttribute as String, "1008 40 \(index)")
            b.setAttribute(field, kAXRoleAttribute as String, kAXTextFieldRole as String)
            b.setAttribute(field, kAXDescriptionAttribute as String, "이름")
            b.setAttribute(field, kAXValueAttribute as String, name)
            b.setChildren(strip, [field])
            return strip
        }
        b.setAttribute(window, kAXRoleAttribute as String, kAXWindowRole as String)
        b.setAttribute(rail, kAXRoleAttribute as String, kAXListRole as String)
        b.setAttribute(rail, kAXIdentifierAttribute as String, "Track Headers")
        b.setAttribute(mixer, kAXRoleAttribute as String, kAXLayoutAreaRole as String)
        b.setAttribute(mixer, kAXIdentifierAttribute as String, "Mixer")
        b.setAttribute(mixer, kAXDescriptionAttribute as String, "Mixer")
        b.setChildren(rail, headers)
        b.setChildren(mixer, strips)
        b.setChildren(window, [rail, mixer])
        b.setAttribute(app, kAXWindowsAttribute as String, [window])
        b.setAttribute(app, kAXMainWindowAttribute as String, window)
    }

    var runtime: AXLogicProElements.Runtime { builder.makeLogicRuntime(appElement: app) }
    var readOnlyRuntime: AXLogicProElements.Runtime {
        AXLogicProElements.Runtime(
            logicProPID: { 4242 }, ax: builder.makeAXRuntime(appElement: app,
                setAttributeHandler: { _, _, _ in Issue.record("unexpected AX write"); return false },
                performActionHandler: { _, _ in Issue.record("unexpected AX action"); return false }),
            executeAppleScript: { _ in Issue.record("unexpected AppleScript"); return .error("unexpected script") },
            onScreenWindowList: { [] },
            postPopupMenuEscape: { Issue.record("unexpected Escape") },
            focusedApplicationPID: { 4242 }
        )
    }
    func resolve(_ track: Int = 9) -> AXPluginTrackBinding.Binding? {
        AXPluginTrackBinding.resolve(track: track, mixer: mixer, runtime: runtime)
    }
    func resolveTarget(_ track: Int) -> AXPluginTrackBinding.Binding? {
        AXPluginTrackBinding.resolvePluginTarget(track: track, mixer: mixer, runtime: runtime)
    }
}

private final class PluginBindingReadCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var reads = 0

    func next() -> Int {
        lock.lock()
        defer { lock.unlock() }
        reads += 1
        return reads
    }

    var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return reads
    }
}

/// `worstCaseLoad` runs the wait as if its wall-clock timeout had already
/// passed, so only `SettleBudget.defaultMinSamples` keeps it observing.
@Test(arguments: ["name", "children"], [false, true])
func pluginTrackBindingWaitRecoversOnlyTheSameElementsAfterTransientReads(_ stage: String, worstCaseLoad: Bool) async throws {
    try await SettleBudget.$assumeTimeoutElapsed.withValue(worstCaseLoad) {
        try await pluginTrackBindingRecovers(stage)
    }
}

private func pluginTrackBindingRecovers(_ stage: String) async throws {
    let f = PluginBindingFixture()
    let binding = try #require(f.resolve())
    let counter = PluginBindingReadCounter()
    let name = f.builder.element(30411)
    let failure = AXHelpers.AXStatusError(raw: AXError.cannotComplete.rawValue)
    let runtime = f.builder.makeLogicRuntime(appElement: f.app,
        attributeValueResultHandler: { element, attribute in
            guard stage == "name", CFEqual(element, name), attribute == kAXValueAttribute as String else { return nil }
            return counter.next() == 1 ? .failure(failure) : nil
        }, childrenResultHandler: { element in
            guard stage == "children", CFEqual(element, binding.strip) else { return nil }
            return counter.next() == 1 ? .failure(failure) : nil
        }, setAttributeHandler: nil, performActionHandler: nil)

    #expect(await AXPluginTrackBinding.waitUntilStable(binding, runtime: runtime, intervalMs: 1))
    #expect(counter.count >= 2, "a failed observation must be followed by a fresh successful read")
    #expect(CFEqual(binding.header, f.headers[9]) && CFEqual(binding.strip, f.strips[11]))
    #expect(f.builder.setCalls.isEmpty && f.builder.actionCalls.isEmpty)
}

@Test(arguments: ["name", "children"])
func pluginTrackBindingWaitRefusesPersistentRequiredReadFailure(_ stage: String) async throws {
    let f = PluginBindingFixture()
    let binding = try #require(f.resolve())
    let name = f.builder.element(30411)
    let failure = AXHelpers.AXStatusError(raw: AXError.cannotComplete.rawValue)
    let runtime = f.builder.makeLogicRuntime(appElement: f.app,
        attributeValueResultHandler: { element, attribute in
            stage == "name" && CFEqual(element, name) && attribute == kAXValueAttribute as String
                ? .failure(failure) : nil
        }, childrenResultHandler: { element in
            stage == "children" && CFEqual(element, binding.strip) ? .failure(failure) : nil
        }, setAttributeHandler: nil, performActionHandler: nil)

    #expect(!(await AXPluginTrackBinding.waitUntilStable(binding, runtime: runtime, timeoutMs: 20, intervalMs: 1)))
    #expect(f.builder.setCalls.isEmpty && f.builder.actionCalls.isEmpty)
}

@Test(arguments: ["header", "strip"])
func pluginTrackBindingWaitRefusesSameNameElementReplacement(_ stage: String) async throws {
    let f = PluginBindingFixture()
    let binding = try #require(f.resolve())
    let replacement = f.builder.element(30500)
    f.builder.setAttribute(replacement, kAXRoleAttribute as String, kAXLayoutItemRole as String)
    if stage == "header" {
        f.builder.setChildren(replacement, [f.builder.element(30209)])
        f.builder.setChildren(f.rail, Array(f.headers.dropLast()) + [replacement])
    } else {
        f.builder.setChildren(replacement, [f.builder.element(30411)])
        f.builder.setChildren(f.mixer, Array(f.strips.dropLast()) + [replacement])
    }
    #expect(f.resolve()?.trackName == binding.trackName, "replacement retains the name but not the acquired CF identity")
    #expect(!(await AXPluginTrackBinding.waitUntilStable(binding, runtime: f.runtime, timeoutMs: 20, intervalMs: 1)))
    #expect(f.builder.setCalls.isEmpty && f.builder.actionCalls.isEmpty)
}

@Test func pluginTrackBindingWaitRefusesCancellationEvenWithReadableOriginalElements() async throws {
    let f = PluginBindingFixture()
    let binding = try #require(f.resolve())
    let task = Task {
        // Enter the helper only after cancellation, without scheduler or elapsed-time assertions.
        while !Task.isCancelled { await Task.yield() }
        return await AXPluginTrackBinding.waitUntilStable(binding, runtime: f.runtime, timeoutMs: 20, intervalMs: 1)
    }
    task.cancel()
    #expect(!(await task.value))
    #expect(f.builder.setCalls.isEmpty && f.builder.actionCalls.isEmpty)
}

@Test func pluginTrackBindingJoinsArrangeNineToMixerElevenPastAuxes() throws {
    let f = PluginBindingFixture()
    let binding = try #require(f.resolve())
    #expect(binding.trackIndex == 9)
    #expect(binding.trackName == "Bass")
    #expect(binding.mixerStripIndex == 11)
    #expect(CFEqual(binding.header, f.headers[9]))
    #expect(CFEqual(binding.strip, f.strips[11]))
    #expect(AXPluginTrackBinding.isStable(binding, runtime: f.runtime))
    #expect(f.builder.setCalls.isEmpty && f.builder.actionCalls.isEmpty)
}

@Test func pluginTrackBindingAllowsRealStripReorderButNotSameNameReplacement() throws {
    let f = PluginBindingFixture()
    let binding = try #require(f.resolve())
    let reordered = [f.strips[11]] + Array(f.strips.dropLast())
    f.builder.setChildren(f.mixer, reordered)
    #expect(f.resolve()?.mixerStripIndex == 0)
    #expect(AXPluginTrackBinding.isStable(binding, runtime: f.runtime))
    let replacement = f.builder.element(30500)
    f.builder.setAttribute(replacement, kAXRoleAttribute as String, kAXLayoutItemRole as String)
    f.builder.setChildren(replacement, [f.builder.element(30411)])
    f.builder.setChildren(f.mixer, [replacement] + Array(reordered.dropFirst()))
    #expect(!AXPluginTrackBinding.isStable(binding, runtime: f.runtime))
}

@Test(arguments: [
    ("q\u{0301}\u{0323}", "q\u{0323}\u{0301}"),
    ("q\u{0323}\u{0301}", "q\u{0301}\u{0323}"),
    (" Bass ", "Bass "),
])
func pluginTrackBindingRetainedElementsDoNotHideRawNameDrift(_ names: (String, String)) throws {
    try #require(!names.0.utf8.elementsEqual(names.1.utf8))
    let f = PluginBindingFixture(headerNames: [names.0], stripNames: [names.0])
    let runtime = f.readOnlyRuntime
    let binding = try #require(AXPluginTrackBinding.resolve(track: 0, mixer: f.mixer, runtime: runtime))
    #expect(binding.trackName.utf8.elementsEqual(names.0.utf8))
    #expect(AXPluginTrackBinding.isStable(binding, runtime: runtime), "unchanged raw bytes remain stable")

    // Change the displayed names on the acquired elements, not their CF identities or positions.
    f.builder.setAttribute(f.builder.element(30200), kAXDescriptionAttribute as String, names.1)
    f.builder.setAttribute(f.builder.element(30400), kAXValueAttribute as String, names.1)
    let fresh = try #require(AXPluginTrackBinding.resolve(track: 0, mixer: f.mixer, runtime: runtime))
    #expect(CFEqual(fresh.header, binding.header) && CFEqual(fresh.strip, binding.strip))
    #expect(fresh.trackName.utf8.elementsEqual(names.1.utf8))
    #expect(!AXPluginTrackBinding.isStable(binding, runtime: runtime),
            "retained AX identities cannot substitute canonically equivalent or normalized-equal name bytes")
    #expect(AXPluginTrackBinding.isStable(fresh, runtime: runtime))
    #expect(f.builder.setCalls.isEmpty && f.builder.actionCalls.isEmpty)

    let collision = PluginBindingFixture(headerNames: [names.0, names.1], stripNames: [names.0])
    let first = AXPluginTrackBinding.resolve(track: 0, mixer: collision.mixer, runtime: collision.readOnlyRuntime)
    let second = AXPluginTrackBinding.resolve(track: 1, mixer: collision.mixer, runtime: collision.readOnlyRuntime)
    let firstMatch = try #require(first)
    #expect(CFEqual(firstMatch.strip, collision.strips[0]))
    #expect(firstMatch.trackName.utf8.elementsEqual(names.0.utf8))
    #expect(second == nil, "a byte-distinct sibling cannot use the other track's strip")
    #expect(collision.builder.setCalls.isEmpty && collision.builder.actionCalls.isEmpty)
}

@Test(arguments: [" Bass ", "\tBass\n", "Bass "], [false, true])
func pluginTrackBindingKeepsByteDistinctStripSiblingSeparate(_ rawName: String, reverse: Bool) throws {
    let names = reverse ? ["Bass", rawName] : [rawName, "Bass"]
    let f = PluginBindingFixture(headerNames: [rawName], stripNames: names)
    let binding = try #require(f.resolve(0))
    let exactIndex = reverse ? 1 : 0
    #expect(CFEqual(binding.strip, f.strips[exactIndex]),
            "only the exact-byte strip matches; trimming cannot select its sibling")
    #expect(binding.mixerStripIndex == exactIndex)
    #expect(f.builder.setCalls.isEmpty && f.builder.actionCalls.isEmpty)
}

@Test(arguments: [" Bass ", "\tBass\n", "Bass "])
func pluginTrackBindingPreservesUniqueExactRawJoin(_ rawName: String) throws {
    let f = PluginBindingFixture(headerNames: [rawName], stripNames: [rawName])
    let binding = try #require(f.resolve(0))
    #expect(CFEqual(binding.header, f.headers[0]))
    #expect(CFEqual(binding.strip, f.strips[0]))
    #expect(f.builder.setCalls.isEmpty && f.builder.actionCalls.isEmpty)
}

@Test(arguments: [" Bass ", "\tBass\n", "Bass "])
func pluginTrackBindingRefusesNormalizedOnlyCrossSurfaceJoin(_ rawName: String) {
    let f = PluginBindingFixture(headerNames: [rawName], stripNames: ["Bass"])
    let runtime = f.readOnlyRuntime
    #expect(AXPluginTrackBinding.resolve(track: 0, mixer: f.mixer, runtime: runtime) == nil,
            "a trim-equal observation is not the issued track's exact name evidence")
    #expect(f.builder.setCalls.isEmpty && f.builder.actionCalls.isEmpty)
}

@Test(arguments: [" Bass ", "\tBass\n", "Bass "], [false, true])
func pluginTrackBindingKeepsByteDistinctArrangeSiblingSeparate(_ rawName: String, reverse: Bool) throws {
    let names = reverse ? ["Bass", rawName] : [rawName, "Bass"]
    let f = PluginBindingFixture(headerNames: names, stripNames: ["Bass"])
    let first = AXPluginTrackBinding.resolve(track: 0, mixer: f.mixer, runtime: f.readOnlyRuntime)
    let second = AXPluginTrackBinding.resolve(track: 1, mixer: f.mixer, runtime: f.readOnlyRuntime)
    let exact = try #require(reverse ? first : second)
    #expect(CFEqual(exact.strip, f.strips[0]))
    #expect(exact.trackName.utf8.elementsEqual("Bass".utf8))
    #expect((reverse ? second : first) == nil,
            "the padded Arrange sibling cannot substitute the unpadded strip")
    #expect(f.builder.setCalls.isEmpty && f.builder.actionCalls.isEmpty)
}

@Test(arguments: [(false, false), (true, false), (true, true)])
func pluginTrackBindingRawInventoryRequiresExactCrossSurfaceEvidence(
    _ configuration: (identical: Bool, mismatchedOwner: Bool)
) async throws {
    try await FeatureFlags.withAdr002TargetRefForTests(true) {
        let identical = configuration.identical
        let rawName = " Bass "
        let f = PluginBindingFixture(headerNames: [rawName], stripNames: [identical ? rawName : "Bass"])
        let b = f.builder
        let group = b.element(30700)
        let bypass = b.element(30701)
        let open = b.element(30702)
        b.setAttribute(group, kAXRoleAttribute as String, kAXGroupRole as String)
        b.setAttribute(group, kAXDescriptionAttribute as String, "Gain")
        b.setAttribute(group, kAXPositionAttribute as String, axPoint(100, 300))
        b.setAttribute(group, kAXSizeAttribute as String, axSize(58, 16))
        b.setAttribute(bypass, kAXRoleAttribute as String, kAXCheckBoxRole as String)
        b.setAttribute(bypass, kAXDescriptionAttribute as String, "바이패스")
        b.setAttribute(bypass, kAXValueAttribute as String, 0)
        b.setAttribute(open, kAXRoleAttribute as String, kAXButtonRole as String)
        b.setAttribute(open, kAXDescriptionAttribute as String, "열기")
        b.setChildren(group, [bypass, open])
        b.setChildren(f.strips[0], b.makeAXRuntime().children(f.strips[0]) + [group])
        b.setAttribute(f.window, kAXTitleAttribute as String, "Session - Tracks")
        b.setAttribute(
            f.window,
            kAXDocumentAttribute as String,
            URL(fileURLWithPath: "/tmp/Session.logicx").absoluteString
        )
        if configuration.mismatchedOwner {
            let owner = b.element(30703)
            b.setAttribute(owner, kAXRoleAttribute as String, kAXWindowRole as String)
            b.setAttribute(
                owner,
                kAXDocumentAttribute as String,
                URL(fileURLWithPath: "/tmp/Other.logicx").absoluteString
            )
            b.setAttribute(f.mixer, kAXWindowAttribute as String, owner)
            b.setAttribute(f.app, kAXWindowsAttribute as String, [f.window, owner])
        }
        let runtime = f.readOnlyRuntime
        let inventory = await AccessibilityChannel.defaultGetPluginInventory(
            params: ["track": "0"], runtime: runtime,
            revealMixer: { _ in (f.mixer, .alreadyVisible) }
        )
        #expect(inventory.isSuccess)
        let inventoryBody = try #require(sharedJSONObject(inventory.message))
        if !identical {
            #expect(inventoryBody["state"] as? String == "B")
            #expect(inventoryBody["plugins_unknown_reason"] as? String == "ax_subtree_unreadable")
            #expect(inventoryBody["plugins"] == nil)
            #expect(b.setCalls.isEmpty && b.actionCalls.isEmpty)
            return
        }
        try #require(inventoryBody["state"] as? String == "A")
        let complete = try #require(inventoryBody["complete"] as? Bool)
        #expect(complete)
        let observedName = try #require(inventoryBody["track_name"] as? String)
        #expect(observedName.utf8.elementsEqual(rawName.utf8))

        if configuration.mismatchedOwner {
            #expect(inventoryBody["project_name"] == nil)
            #expect(inventoryBody["project_file_path"] == nil)
        }

        let cache = StateCache()
        let track = AXValueExtractors.extractTrackState(from: f.headers[0], index: 0, runtime: runtime.ax)
        #expect(track.name.utf8.elementsEqual(rawName.utf8))
        await cache.updateTracks([track])
        let registry = TargetRegistry()
        let published = await PluginsDispatcher.addInventoryTargetReferences(
            to: toolTextResult(inventory.message), cache: cache, targetRegistry: registry
        )
        let publishedBody = try #require(sharedJSONObject(sharedToolText(published)))
        let plugins = try #require(publishedBody["plugins"] as? [[String: Any]])
        try #require(plugins.count == 1)
        if configuration.mismatchedOwner {
            #expect(plugins[0]["plugin_insert_ref"] == nil)
            return
        }
        let rawReference = try #require(plugins[0]["plugin_insert_ref"] as? String)
        let reference = TargetReference(rawValue: rawReference)
        let binding = try #require(await registry.resolve(reference))
        #expect(binding.descriptor.trackName.utf8.elementsEqual(rawName.utf8))
        let result = await TargetRefResolver.resolveMutationIndex(
            ["target_ref": .string(rawReference)], targetRegistry: registry, cache: cache,
            operation: "plugin.set_param_verified", requiredKind: .pluginInsert,
            invalidIndexResult: toolInvalidParamsResult("fixture requires an insert reference"),
            liveTrackName: { AXLogicProElements.trackName(at: $0, runtime: runtime) },
            liveTrackNames: { AXLogicProElements.trackNames(runtime: runtime) }
        )
        if case .success(let resolved) = result {
            #expect(resolved.index == 0)
            #expect(resolved.reference == reference)
        } else {
            Issue.record("a raw-name inventory insert reference must resolve against the same observed track")
        }
        #expect(b.setCalls.isEmpty && b.actionCalls.isEmpty)
    }
}

@Test func pluginTrackBindingRetainsTheAcquiredMixerWhenAnotherMixerIsDiscoverable() throws {
    let f = PluginBindingFixture()
    // Multi-window Arrange discovery requires the real Group rail, not the legacy AXList
    // fixture that only worked through the single-window fallback.
    f.builder.setAttribute(f.rail, kAXRoleAttribute as String, kAXGroupRole as String)
    f.builder.setAttribute(f.rail, kAXDescriptionAttribute as String, "트랙 헤더")
    let floatingWindow = f.builder.element(30600)
    let floatingMixer = f.builder.element(30601)
    let floatingStrip = f.builder.element(30602)
    let name = f.builder.element(30603)
    f.builder.setAttribute(floatingWindow, kAXRoleAttribute as String, kAXWindowRole as String)
    f.builder.setAttribute(floatingMixer, kAXRoleAttribute as String, kAXLayoutAreaRole as String)
    f.builder.setAttribute(floatingMixer, kAXDescriptionAttribute as String, "Mixer")
    f.builder.setAttribute(floatingStrip, kAXRoleAttribute as String, kAXLayoutItemRole as String)
    f.builder.setAttribute(name, kAXRoleAttribute as String, kAXTextFieldRole as String)
    f.builder.setAttribute(name, kAXDescriptionAttribute as String, "이름")
    f.builder.setAttribute(name, kAXValueAttribute as String, "Bass")
    f.builder.setChildren(floatingStrip, [name])
    f.builder.setChildren(floatingMixer, [floatingStrip])
    f.builder.setChildren(floatingWindow, [floatingMixer])
    f.builder.setAttribute(f.app, kAXWindowsAttribute as String, [floatingWindow, f.window])
    let binding = try #require(AXPluginTrackBinding.resolve(track: 9, mixer: floatingMixer, runtime: f.runtime))
    let globallyDiscovered = try #require(AXLogicProElements.getMixerArea(runtime: f.runtime))
    #expect(CFEqual(globallyDiscovered, f.mixer), "global discovery still prefers Arrange's embedded Mixer")
    #expect(CFEqual(binding.mixer, floatingMixer))
    let owner = try #require(AXPluginTrackBinding.owningWindow(binding, runtime: f.runtime))
    #expect(CFEqual(owner, floatingWindow), "the owning window is not the globally preferred Arrange window")
    #expect(AXPluginTrackBinding.isStable(binding, runtime: f.runtime),
            "validation must stay within the acquired Mixer, not silently choose the embedded copy")
    f.builder.setAttribute(name, kAXValueAttribute as String, "Bass DI")
    #expect(!AXPluginTrackBinding.isStable(binding, runtime: f.runtime))
}

@Test func pluginTrackBindingOwningWindowUsesReadableAXWindowAttribute() throws {
    let f = PluginBindingFixture()
    let binding = try #require(f.resolve())
    f.builder.setAttribute(f.mixer, kAXWindowAttribute as String, f.window)
    let runtime = f.builder.makeLogicRuntime(appElement: f.app,
        attributeValueResultHandler: { element, attribute in
            CFEqual(element, f.mixer) && attribute == kAXParentAttribute as String
                ? .failure(AXHelpers.AXStatusError(raw: AXError.cannotComplete.rawValue)) : nil
        }, setAttributeHandler: nil, performActionHandler: nil)
    let owner = try #require(AXPluginTrackBinding.owningWindow(binding, runtime: runtime))
    #expect(CFEqual(owner, f.window), "readable AXWindow does not need the fallback parent read")
}

@Test func pluginTrackBindingOwningWindowRefusesMalformedWindowInsteadOfParentFallback() throws {
    let f = PluginBindingFixture()
    let binding = try #require(f.resolve())
    f.builder.setAttribute(f.mixer, kAXWindowAttribute as String, "not an AXWindow")
    #expect(AXPluginTrackBinding.owningWindow(binding, runtime: f.runtime) == nil,
            "the valid parent cannot replace a malformed AXWindow observation")
}

@Test(arguments: [false, true])
func pluginTrackBindingOwningWindowRefusesMalformedWindowsArray(_ malformedMember: Bool) throws {
    let f = PluginBindingFixture()
    let binding = try #require(f.resolve())
    if malformedMember {
        f.builder.setAttribute(f.app, kAXWindowsAttribute as String, [f.window as Any, "not a window"])
    } else {
        f.builder.setAttribute(f.app, kAXWindowsAttribute as String, "not an array")
    }
    #expect(AXPluginTrackBinding.owningWindow(binding, runtime: f.runtime) == nil,
            "a readable owner appearing in a partially malformed window list is not membership proof")
}

@Test(arguments: ["window", "parent", "parent_role", "windows"])
func pluginTrackBindingOwningWindowRefusesFailedRequiredRead(_ stage: String) throws {
    let f = PluginBindingFixture()
    let binding = try #require(f.resolve())
    let target = stage == "parent_role" ? f.window : stage == "windows" ? f.app : f.mixer
    let key = stage == "window" ? kAXWindowAttribute as String
        : stage == "parent" ? kAXParentAttribute as String
        : stage == "parent_role" ? kAXRoleAttribute as String : kAXWindowsAttribute as String
    let runtime = f.builder.makeLogicRuntime(appElement: f.app,
        attributeValueResultHandler: { element, attribute in
            CFEqual(element, target) && attribute == key
                ? .failure(AXHelpers.AXStatusError(raw: AXError.cannotComplete.rawValue)) : nil
        }, setAttributeHandler: nil, performActionHandler: nil)
    #expect(AXPluginTrackBinding.owningWindow(binding, runtime: runtime) == nil)
}

@Test func pluginTrackBindingOwningWindowRefusesDetachedWindowOrUnknownParent() throws {
    let f = PluginBindingFixture()
    let binding = try #require(f.resolve())
    #expect(AXPluginTrackBinding.owningWindow(binding, runtime: f.runtime) != nil)
    f.builder.setAttribute(f.app, kAXWindowsAttribute as String, [AXUIElement]())
    #expect(AXPluginTrackBinding.owningWindow(binding, runtime: f.runtime) == nil,
            "a retained parent/window element is not evidence that its window is still live")
    f.builder.setAttribute(f.app, kAXWindowsAttribute as String, [f.window])
    let unknown = f.builder.element(30604)
    f.builder.setAttribute(f.mixer, kAXParentAttribute as String, unknown)
    #expect(AXPluginTrackBinding.owningWindow(binding, runtime: f.runtime) == nil)
    f.builder.setAttribute(unknown, kAXRoleAttribute as String, kAXGroupRole as String)
    f.builder.setAttribute(unknown, kAXParentAttribute as String, unknown)
    #expect(AXPluginTrackBinding.owningWindow(binding, runtime: f.runtime) == nil,
            "parent cycles cannot invent a window owner")
}

@Test func pluginTrackBindingRefusesDuplicateTargetEvenAtMatchingOrdinal() {
    #expect(PluginBindingFixture(headerNames: ["Bass", "Bass"], stripNames: ["Bass", "Bass"]).resolve(0) == nil)
    #expect(PluginBindingFixture(headerNames: ["Bass"], stripNames: ["Bass", "Bass"]).resolve(0) == nil)
    #expect(PluginBindingFixture(headerNames: ["Bass", "Bass"], stripNames: ["Bass"]).resolve(0) == nil)
    let unrelated = PluginBindingFixture(headerNames: ["Drums", "Drums", "Bass"], stripNames: ["Drums", "Drums", "Aux", "Bass"])
    #expect(unrelated.resolve(2)?.mixerStripIndex == 3)
}

@Test func pluginTrackBindingRefusesMissingTargetAndUnknownSiblingName() {
    #expect(PluginBindingFixture(headerNames: ["Bass"], stripNames: ["Bass DI"]).resolve(0) == nil)
    let f = PluginBindingFixture()
    f.builder.setAttribute(f.builder.element(30400), kAXDescriptionAttribute as String, "Unqualified")
    #expect(f.resolve() == nil, "an unnamed sibling might be a second Bass")
    #expect(f.resolve(-1) == nil)
    #expect(f.resolve(42) == nil)
}

@Test func pluginTrackBindingRefusesUnknownOrConflictingArrangeNames() {
    let f = PluginBindingFixture()
    f.builder.setChildren(f.headers[0], [])
    #expect(f.resolve() == nil, "an unnamed Arrange sibling might be a second Bass")
    // The existing Arrange reader also measures names quoted in a header's own description.
    f.builder.setAttribute(f.headers[0], kAXDescriptionAttribute as String, "1개의 ‘Track 0’ 트랙")
    #expect(f.resolve()?.mixerStripIndex == 11)
    let rival = f.builder.element(30502)
    f.builder.setAttribute(rival, kAXRoleAttribute as String, kAXTextFieldRole as String)
    f.builder.setAttribute(rival, kAXDescriptionAttribute as String, "Bass DI")
    f.builder.setAttribute(rival, kAXValueAttribute as String, "0")
    f.builder.setChildren(f.headers[9], [f.builder.element(30209), rival])
    #expect(f.resolve() == nil, "different header name fields cannot be resolved by tree order")
}

@Test func pluginTrackBindingPreservesTitleOnlyArrangeHeaderNames() {
    let f = PluginBindingFixture()
    f.builder.setChildren(f.headers[0], [])
    f.builder.setAttribute(f.headers[0], kAXTitleAttribute as String, "Track 0")
    #expect(f.resolve()?.mixerStripIndex == 11)
}

@Test func pluginTrackBindingPreservesTitleFallbackReadFailure() {
    let f = PluginBindingFixture()
    f.builder.setChildren(f.headers[0], [])
    f.builder.setAttribute(f.headers[0], kAXTitleAttribute as String, "Track 0")
    let runtime = f.builder.makeLogicRuntime(appElement: f.app,
        attributeValueResultHandler: { element, attribute in
            CFEqual(element, f.headers[0]) && attribute == kAXTitleAttribute as String
                ? .failure(AXHelpers.AXStatusError(raw: AXError.cannotComplete.rawValue)) : nil
        }, setAttributeHandler: nil, performActionHandler: nil)
    #expect(AXPluginTrackBinding.resolve(track: 9, mixer: f.mixer, runtime: runtime) == nil)
    guard case .failure = AXValueExtractors.extractTrackNameResult(from: f.headers[0], runtime: runtime.ax) else {
        Issue.record("the title fallback must preserve the AX error")
        return
    }
}

@Test(arguments: ["header_name", "strip_name", "strip_role", "mixer_children", "rail_children", "windows"])
func pluginTrackBindingRefusesFailedRequiredReads(_ stage: String) {
    let f = PluginBindingFixture()
    let target = stage == "header_name" ? f.builder.element(30200)
        : stage == "strip_name" ? f.builder.element(30400)
        : stage == "strip_role" ? f.strips[0] : f.app
    let key = stage == "header_name" ? kAXDescriptionAttribute as String
        : stage == "strip_name" ? kAXValueAttribute as String
        : stage == "strip_role" ? kAXRoleAttribute as String : kAXWindowsAttribute as String
    let failure = AXHelpers.AXStatusError(raw: AXError.cannotComplete.rawValue)
    let runtime = f.builder.makeLogicRuntime(appElement: f.app,
        attributeValueResultHandler: { element, attribute in
            ["header_name", "strip_name", "strip_role", "windows"].contains(stage)
                && CFEqual(element, target) && attribute == key ? .failure(failure) : nil
        }, childrenResultHandler: { element in
            if stage == "mixer_children", CFEqual(element, f.mixer) { return .failure(failure) }
            if stage == "rail_children", CFEqual(element, f.rail) { return .failure(failure) }
            return nil
        }, setAttributeHandler: nil, performActionHandler: nil)
    #expect(AXPluginTrackBinding.resolve(track: 9, mixer: f.mixer, runtime: runtime) == nil)
}

@Test func pluginTrackBindingRejectsNameDriftAndReplacedArrangeHeader() throws {
    let f = PluginBindingFixture()
    let binding = try #require(f.resolve())
    f.builder.setAttribute(f.builder.element(30411), kAXValueAttribute as String, "Bass DI")
    #expect(!AXPluginTrackBinding.isStable(binding, runtime: f.runtime))
    f.builder.setAttribute(f.builder.element(30411), kAXValueAttribute as String, "Bass")
    let replacement = f.builder.element(30501)
    f.builder.setAttribute(replacement, kAXRoleAttribute as String, kAXLayoutItemRole as String)
    f.builder.setChildren(replacement, [f.builder.element(30209)])
    f.builder.setChildren(f.rail, Array(f.headers.dropLast()) + [replacement])
    #expect(!AXPluginTrackBinding.isStable(binding, runtime: f.runtime))
}

// R1116-001: raw names are identity inputs, not display strings to trim or normalize.
@Test(arguments: [false, true])
func plugin1116PaddedBindingNeverChoosesUnpaddedDecoy(_ decoyFirst: Bool) {
    let names = decoyFirst ? ["Bass", " Bass "] : [" Bass ", "Bass"]
    let f = PluginBindingFixture(headerNames: [" Bass "], stripNames: names)
    if let binding = f.resolve(0) {
        let paddedIndex = decoyFirst ? 1 : 0
        #expect(CFEqual(binding.strip, f.strips[paddedIndex]))
        #expect(binding.mixerStripIndex == paddedIndex)
        #expect(Array(binding.trackName.utf8) == Array(" Bass ".utf8))
    }
    #expect(f.builder.setCalls.isEmpty && f.builder.actionCalls.isEmpty)
}

@Test func plugin1116SinglePaddedBindingRemainsUsable() throws {
    let f = PluginBindingFixture(headerNames: [" Bass "], stripNames: [" Bass "])
    let binding = try #require(f.resolve(0))
    #expect(CFEqual(binding.header, f.headers[0]))
    #expect(CFEqual(binding.strip, f.strips[0]))
    #expect(Array(binding.trackName.utf8) == Array(" Bass ".utf8))
    #expect(AXPluginTrackBinding.isStable(binding, runtime: f.runtime))
    #expect(f.builder.setCalls.isEmpty && f.builder.actionCalls.isEmpty)
}

@Test(arguments: ["padding", "unicode"], [false, true])
func plugin1116ByteDistinctNamesRemainUniqueAtBothSides(_ kind: String, _ reverse: Bool) throws {
    let names = kind == "padding" ? [" Bass ", "Bass"] : ["\u{00E9}", "e\u{0301}"]
    #expect(Array(names[0].utf8) != Array(names[1].utf8))
    let strips = reverse ? Array(names.reversed()) : names
    let f = PluginBindingFixture(headerNames: names, stripNames: strips)
    for track in names.indices {
        let binding = try #require(f.resolve(track))
        let stripIndex = reverse ? 1 - track : track
        #expect(CFEqual(binding.header, f.headers[track]))
        #expect(CFEqual(binding.strip, f.strips[stripIndex]))
        #expect(binding.mixerStripIndex == stripIndex)
        #expect(Array(binding.trackName.utf8) == Array(names[track].utf8))
    }
    #expect(f.builder.setCalls.isEmpty && f.builder.actionCalls.isEmpty)
}

@Test(arguments: ["field", "static", "quoted", "title"])
func plugin1116ArrangeNameFallbackPreservesPaddedBytes(_ source: String) throws {
    let f = PluginBindingFixture(headerNames: [" Bass "], stripNames: [" Bass "])
    if source != "field" {
        f.builder.setChildren(f.headers[0], [])
        if source == "static" {
            let text = f.builder.element(30520)
            f.builder.setAttribute(text, kAXRoleAttribute as String, kAXStaticTextRole as String)
            f.builder.setAttribute(text, kAXValueAttribute as String, " Bass ")
            f.builder.setChildren(f.headers[0], [text])
        } else if source == "quoted" {
            f.builder.setAttribute(f.headers[0], kAXDescriptionAttribute as String, "1개의 ‘ Bass ’ 트랙")
        } else {
            f.builder.setAttribute(f.headers[0], kAXTitleAttribute as String, " Bass ")
        }
    }
    let name = try #require(try AXValueExtractors.extractTrackNameResult(
        from: f.headers[0], runtime: f.runtime.ax
    ).get())
    #expect(Array(name.utf8) == Array(" Bass ".utf8))
    #expect(f.builder.setCalls.isEmpty && f.builder.actionCalls.isEmpty)
}

@Test(arguments: ["padding", "unicode"])
func plugin1116RetainedBindingRefusesByteDistinctNameDrift(_ kind: String) throws {
    let original = kind == "padding" ? "Bass" : "\u{00E9}"
    let changed = kind == "padding" ? " Bass " : "e\u{0301}"
    let f = PluginBindingFixture(headerNames: [original], stripNames: [original])
    let binding = try #require(f.resolve(0))
    f.builder.setAttribute(f.builder.element(30200), kAXDescriptionAttribute as String, changed)
    f.builder.setAttribute(f.builder.element(30400), kAXValueAttribute as String, changed)
    #expect(!AXPluginTrackBinding.isStable(binding, runtime: f.runtime))
    #expect(f.builder.setCalls.isEmpty && f.builder.actionCalls.isEmpty)
}

@Test(arguments: ["padding", "unicode"])
func plugin1116ReferenceGuardRefusesByteDistinctName(_ kind: String) throws {
    let live = kind == "padding" ? " Bass " : "\u{00E9}"
    let expected = kind == "padding" ? "Bass" : "e\u{0301}"
    let f = PluginBindingFixture(headerNames: [live], stripNames: [live])
    let refusal = try #require(AccessibilityChannel.targetTrackNameGuard(
        operation: "logic_plugins.insert_verified", track: 0, expectedTrackName: expected,
        identity: [:], runtime: f.runtime
    ))
    let object = try #require(JSONSerialization.jsonObject(with: Data(refusal.message.utf8)) as? [String: Any])
    #expect(object["state"] as? String == "C")
    #expect(object["error"] as? String == "stale_target_reference")
    let attempted = try #require(object["write_attempted"] as? Bool)
    #expect(!attempted)
    #expect(f.builder.setCalls.isEmpty && f.builder.actionCalls.isEmpty)
}

@Test(arguments: ["padding", "unicode"])
func plugin1116ReferenceGuardAllowsSameByteName(_ kind: String) {
    let name = kind == "padding" ? " Bass " : "e\u{0301}"
    let f = PluginBindingFixture(headerNames: [name], stripNames: [name])
    #expect(AccessibilityChannel.targetTrackNameGuard(
        operation: "logic_plugins.insert_verified", track: 0, expectedTrackName: name,
        identity: [:], runtime: f.runtime
    ) == nil)
    #expect(f.builder.setCalls.isEmpty && f.builder.actionCalls.isEmpty)
}

@Test(arguments: ["padding", "unicode"])
func plugin1116ReferenceGuardAllowsByteUniqueSiblings(_ kind: String) {
    let names = kind == "padding" ? [" Bass ", "Bass"] : ["\u{00E9}", "e\u{0301}"]
    let f = PluginBindingFixture(headerNames: names, stripNames: names)
    for track in names.indices {
        #expect(AccessibilityChannel.targetTrackNameGuard(
            operation: "logic_plugins.insert_verified", track: track, expectedTrackName: names[track],
            identity: [:], runtime: f.runtime
        ) == nil)
    }
    #expect(f.builder.setCalls.isEmpty && f.builder.actionCalls.isEmpty)
}

@Test(arguments: [false, true])
func plugin1116InventoryNeverAttributesDecoySlotsToPaddedTrack(_ decoyFirst: Bool) async throws {
    let names = decoyFirst ? ["Bass", " Bass "] : [" Bass ", "Bass"]
    let f = PluginBindingFixture(headerNames: [" Bass "], stripNames: names)
    for index in f.strips.indices {
        let slot = f.builder.element(30530 + index * 10)
        let bypass = f.builder.element(30531 + index * 10)
        let open = f.builder.element(30532 + index * 10)
        f.builder.setAttribute(slot, kAXRoleAttribute as String, kAXGroupRole as String)
        f.builder.setAttribute(slot, kAXDescriptionAttribute as String,
                               names[index].utf8.elementsEqual(" Bass ".utf8) ? "Gain" : "Compressor")
        f.builder.setAttribute(slot, kAXPositionAttribute as String, axPoint(100 + CGFloat(index) * 100, 300))
        f.builder.setAttribute(slot, kAXSizeAttribute as String, axSize(58, 16))
        f.builder.setAttribute(bypass, kAXRoleAttribute as String, kAXCheckBoxRole as String)
        f.builder.setAttribute(bypass, kAXDescriptionAttribute as String, "바이패스")
        f.builder.setAttribute(bypass, kAXValueAttribute as String, 0)
        f.builder.setAttribute(open, kAXRoleAttribute as String, kAXButtonRole as String)
        f.builder.setAttribute(open, kAXDescriptionAttribute as String, "열기")
        f.builder.setChildren(slot, [bypass, open])
        f.builder.setChildren(f.strips[index], [f.builder.element(30400 + index), slot])
    }
    let visibleMixer = try #require(AccessibilityChannel.mixerWithoutReveal(runtime: f.runtime)?.mixer)
    try #require(CFEqual(visibleMixer, f.mixer), "the production reveal fallback must be unreachable")
    let result = await AccessibilityChannel.defaultGetPluginInventory(params: ["track": "0"], runtime: f.runtime)
    let object = try #require(JSONSerialization.jsonObject(with: Data(result.message.utf8)) as? [String: Any])
    if object["state"] as? String == "A" {
        #expect(object["mixer_strip_index"] as? Int == (decoyFirst ? 1 : 0))
        let name = try #require(object["track_name"] as? String)
        #expect(Array(name.utf8) == Array(" Bass ".utf8))
        let plugins = try #require(object["plugins"] as? [[String: Any]])
        #expect(plugins.first?["name"] as? String == "Gain")
    } else {
        #expect(object["state"] as? String == "B", "safe unread binding is permitted, wrong-strip State A is not")
    }
    #expect(f.builder.setCalls.isEmpty && f.builder.actionCalls.isEmpty)
}

@Test func plugin1116SinglePaddedInventoryRemainsUsable() async throws {
    let f = PluginBindingFixture(headerNames: [" Bass "], stripNames: [" Bass "])
    let slot = f.builder.element(30560)
    f.builder.setAttribute(slot, kAXRoleAttribute as String, kAXButtonRole as String)
    f.builder.setAttribute(slot, kAXDescriptionAttribute as String, "오디오 플러그인")
    f.builder.setAttribute(slot, kAXHelpAttribute as String, "오디오 이펙트 슬롯. 오디오 이펙트를 삽입합니다.")
    f.builder.setAttribute(slot, kAXPositionAttribute as String, axPoint(100, 300))
    f.builder.setAttribute(slot, kAXSizeAttribute as String, axSize(58, 16))
    f.builder.setChildren(f.strips[0], [f.builder.element(30400), slot])
    let visibleMixer = try #require(AccessibilityChannel.mixerWithoutReveal(runtime: f.runtime)?.mixer)
    try #require(CFEqual(visibleMixer, f.mixer), "the production reveal fallback must be unreachable")
    let result = await AccessibilityChannel.defaultGetPluginInventory(params: ["track": "0"], runtime: f.runtime)
    let object = try #require(JSONSerialization.jsonObject(with: Data(result.message.utf8)) as? [String: Any])
    #expect(object["state"] as? String == "A")
    let complete = try #require(object["complete"] as? Bool)
    #expect(complete)
    let name = try #require(object["track_name"] as? String)
    #expect(Array(name.utf8) == Array(" Bass ".utf8))
    let plugins = try #require(object["plugins"] as? [[String: Any]])
    #expect(plugins.count == 1)
    #expect(plugins.first?["read_status"] as? String == "empty")
    #expect(f.builder.setCalls.isEmpty && f.builder.actionCalls.isEmpty)
}

@Test(arguments: ["field", "static"])
func plugin1116ArrangeCensusRefusesByteDistinctReadings(_ source: String) throws {
    let names = ["\u{00E9}", "e\u{0301}"]
    #expect(Array(names[0].utf8) != Array(names[1].utf8))
    let f = PluginBindingFixture(headerNames: [names[0]], stripNames: [names[0]])
    let readings = names.enumerated().map { index, name in
        let element = f.builder.element(30570 + index)
        f.builder.setAttribute(element, kAXRoleAttribute as String,
                               source == "field" ? kAXTextFieldRole as String : kAXStaticTextRole as String)
        if source == "field" {
            f.builder.setAttribute(element, kAXDescriptionAttribute as String, name)
            f.builder.setAttribute(element, kAXValueAttribute as String, "0")
        } else {
            f.builder.setAttribute(element, kAXValueAttribute as String, name)
        }
        return element
    }
    f.builder.setChildren(f.headers[0], readings)
    let name = try AXValueExtractors.extractTrackNameResult(from: f.headers[0], runtime: f.runtime.ax).get()
    #expect(name == nil, "canonically equal but byte-distinct readings cannot identify one name")
    #expect(f.builder.setCalls.isEmpty && f.builder.actionCalls.isEmpty)
}

@Test(arguments: ["field", "static"])
func plugin1116ArrangeCensusAllowsSameByteReadings(_ source: String) throws {
    let observed = "e\u{0301}"
    let f = PluginBindingFixture(headerNames: [observed], stripNames: [observed])
    let readings = (0..<2).map { index in
        let element = f.builder.element(30580 + index)
        f.builder.setAttribute(element, kAXRoleAttribute as String,
                               source == "field" ? kAXTextFieldRole as String : kAXStaticTextRole as String)
        if source == "field" {
            f.builder.setAttribute(element, kAXDescriptionAttribute as String, observed)
            f.builder.setAttribute(element, kAXValueAttribute as String, "0")
        } else {
            f.builder.setAttribute(element, kAXValueAttribute as String, observed)
        }
        return element
    }
    f.builder.setChildren(f.headers[0], readings)
    let name = try #require(try AXValueExtractors.extractTrackNameResult(
        from: f.headers[0], runtime: f.runtime.ax
    ).get())
    #expect(Array(name.utf8) == Array(observed.utf8))
    #expect(f.builder.setCalls.isEmpty && f.builder.actionCalls.isEmpty)
}

// MARK: - strip: stereo_out

@Test func outputStripBindsTheUniqueStereoOutByNameAndShape() throws {
    let f = PluginBindingFixture(stripNames: (0..<9).map { "Track \($0)" } + ["Bass", "Stereo Out", "Master"])
    let binding = try #require(f.resolveTarget(AXPluginTrackBinding.outputStripTrack))
    #expect(binding.trackIndex == AXPluginTrackBinding.outputStripTrack)
    #expect(binding.trackName == "Stereo Out")
    #expect(CFEqual(binding.strip, f.strips[10]) && CFEqual(binding.header, f.strips[10]))
    #expect(!binding.ambiguousEditorTitle)
    #expect(AXPluginTrackBinding.isStable(binding, runtime: f.runtime))
    #expect(f.builder.setCalls.isEmpty && f.builder.actionCalls.isEmpty)
}

@Test(arguments: [("two_outputs", "output_strip_not_unique"), ("track_named_alike", "output_strip_name_shared"),
                  ("strip_with_output_slot", "output_strip_shape_unproven"),
                  ("strip_with_input_slot", "output_strip_shape_unproven"),
                  ("strip_with_send_slot", "output_strip_shape_unproven"),
                  ("no_output", "output_strip_absent")])
func outputStripRefusesWhatItCannotProve(_ name: String, _ reason: String) throws {
    let stripNames = (0..<9).map { "Track \($0)" } + ["Bass", name == "no_output" ? "Aux 1" : "Stereo Out"]
        + (name == "two_outputs" ? ["Stereo Out"] : [])
    let headerNames = (0..<9).map { "Track \($0)" } + [name == "track_named_alike" ? "Stereo Out" : "Bass"]
    let f = PluginBindingFixture(headerNames: headerNames, stripNames: stripNames)
    // An Aux the user named Stereo Out has slots the real output strip does not have.
    let slots = ["strip_with_output_slot": ("Output slot. Click and hold to choose the channel strip output.", "Stereo Output"),
                 "strip_with_input_slot": ("Input slot. Choose the channel strip input source.", "Bus 1"),
                 "strip_with_send_slot": ("Send slot. Route signal.", "send button")]
    if let (help, description) = slots[name] {
        let slot = f.builder.element(30600)
        f.builder.setButton(slot, description: description, help: help, x: 0, y: 120, width: 60, height: 20)
        f.builder.setChildren(f.strips[10], [f.builder.element(30410), slot])
    }
    var refusal: String?
    #expect(AXPluginTrackBinding.resolvePluginTarget(track: AXPluginTrackBinding.outputStripTrack, mixer: f.mixer,
        runtime: f.runtime, onRefusal: { refusal = $0 }) == nil, "\(name)")
    #expect(refusal == reason, "\(name)")
}

@Test("strip: stereo_out maps to the output strip, and nothing else does")
func outputStripParamMapsToTheOutputStrip() {
    #expect(PluginsDispatcher.outputStripTrack(["strip": .string("stereo_out")]) == AXPluginTrackBinding.outputStripTrack)
    #expect(PluginsDispatcher.outputStripTrack(["strip": .string("Stereo Out")]) == nil)
    #expect(PluginsDispatcher.outputStripTrack(["track": .int(0)]) == nil)
}

@Test("strip beside another selector, on another command, with another value, or its raw index is refused",
      arguments: ["with_track", "with_unreadable_track", "with_target_ref", "raw_index", "other_command", "other_value"])
func outputStripSelectorRefusals(_ name: String) {
    var command = "set_param_verified"
    var params: [String: Value] = ["strip": .string("stereo_out"), "insert": .int(0)]
    switch name {
    case "with_track": params["track"] = .int(3)
    case "with_unreadable_track": params["track"] = .string("2a")
    case "with_target_ref": params["target_ref"] = .string("ins_x")
    case "raw_index": params = ["track": .int(AXPluginTrackBinding.outputStripTrack)]
    case "other_command": command = "insert_verified"
    default: params["strip"] = .string("master")
    }
    #expect(PluginsDispatcher.outputStripSelectorProblem(command: command, params: params) != nil)
}

@Test("strip alone passes on the three commands that take it",
      arguments: ["get_inventory", "set_param_verified", "set_eq_band_verified"])
func outputStripSelectorAccepted(_ command: String) {
    #expect(PluginsDispatcher.outputStripSelectorProblem(command: command,
        params: ["strip": .string("stereo_out"), "insert": .int(1)]) == nil)
    #expect(PluginsDispatcher.outputStripSelectorProblem(command: command, params: ["track": .int(2)]) == nil)
}

@Test("a slot read that fails is not an absent slot")
func outputStripWithUnreadableSlotsIsNotProved() {
    let f = PluginBindingFixture(stripNames: ["Bass", "Stereo Out"])
    let base = f.runtime.ax
    let strip = f.strips[1]
    let unreadable = AXHelpers.Runtime(
        axApp: base.axApp, attributeValue: base.attributeValue, setAttributeValue: base.setAttributeValue,
        children: base.children, performAction: base.performAction, childCount: base.childCount,
        childrenResult: { CFEqual($0, strip) ? .failure(.init(raw: AXError.cannotComplete.rawValue)) : .success(base.children($0)) },
        attributeValueResult: base.attributeValueResult)
    #expect(AXPluginTrackBinding.isOutputStripShape(strip, runtime: base))
    #expect(!AXPluginTrackBinding.isOutputStripShape(strip, runtime: unreadable))
}

@Test("the output strip's number is no track for any other surface")
func outputStripNumberIsNoTrackElsewhere() {
    let f = PluginBindingFixture(stripNames: (0..<9).map { "Track \($0)" } + ["Bass", "Stereo Out", "Master"])
    var refusals: [String] = []
    let index = AXPluginTrackBinding.outputStripTrack
    #expect(f.resolve(index) == nil)
    // logic_mixer finds the strip of an insert, removal, output, Aux or side-chain request here.
    #expect(AXPluginTrackBinding.requestedStrip(track: index, mixer: f.mixer, runtime: f.runtime,
                                                onRefusal: { refusals.append($0) }) == nil)
    #expect(refusals == ["track_index_absent"])
}

@Test("strip reaches the channel as the output strip; its number from a client does not",
      arguments: ["get_inventory", "set_param_verified", "set_eq_band_verified"])
func outputStripThroughTheHandler(_ command: String) async throws {
    let base: [String: Value] = [
        "insert": .int(1), "plugin": .string("logic.stock.effect.compressor"), "param": .string("threshold"),
        "band": .string("peak_2"), "parameter": .string("gain"), "value": .double(1), "unit": .string("normalized"),
        "mode": .string("duplicate_applyback"), "project_expected_path": .string("/tmp/Session.logicx"),
    ]
    func send(_ selector: [String: Value]) async -> (refused: Bool, tracks: [String?]) {
        let channel = MockChannel(id: .accessibility)
        let router = ChannelRouter()
        await router.register(channel)
        let params = (command == "get_inventory" ? [:] : base).merging(selector) { _, new in new }
        let result = await PluginsDispatcher.handle(verifiedGate: VerifiedOpGate(), command: command, params: params,
                                                    router: router, cache: StateCache())
        return (result.isError == true, await channel.executedOps.map { $0.1["track"] })
    }
    let index = AXPluginTrackBinding.outputStripTrack
    #expect(await send(["strip": .string("stereo_out")]).tracks == [String(index)])
    for raw in [Value.int(index), .string(String(index)), .double(Double(index))] {
        for key in ["track", "index", "track_index"] {
            let sent = await send([key: raw])
            #expect(sent.refused && sent.tracks.isEmpty, "\(key) \(raw)")
        }
    }
}
