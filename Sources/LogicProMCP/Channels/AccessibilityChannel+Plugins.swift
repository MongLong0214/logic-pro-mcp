import ApplicationServices
import AppKit
import Foundation

/// Plugin insert surface (plugin.insert): name to spec resolution and live AX/CGEvent insert via the target slot popup menu.
extension AccessibilityChannel {
    /// Every stock insert path, as the categories Logic actually shows plus one localized leaf.
    ///
    /// The category and plug-in steps are ENGLISH and stay English. Read off a running Korean
    /// Logic 12.3 on 2026-09-18, the insert menu answers `Channel EQ | Gain | Compressor | ... |
    /// Dynamics | EQ | ... | Utility | Audio Units` -- every one of them in English, with only
    /// `최근 사용` localized. So the `["유틸리티", "Gain", "스테레오"]` paths this function used to
    /// carry could never match: `유틸리티` is not in that menu. What IS localized is the format
    /// submenu, which answers `스테레오 | 듀얼 모노`, and that is the only step a LabelSet is
    /// needed for.
    ///
    /// Four hand-written paths covered two languages and would have needed 2^n for ten. These
    /// cover all ten with one base each, and the leaf comes from Apple's own row.
    private static func insertPaths(_ bases: [[String]]) -> [[String]] {
        bases.flatMap { base in
            AXLocalePolicy.pluginFormatStereo.labels.map { base + [$0] }
        }
    }

    /// The catalog's effects, read once and without touching disk: the lookup needs a name and a
    /// category, not the census of what this Mac has installed.
    private static let insertCatalog: [StockPluginCatalogEntry] =
        StockPluginCatalog.defaultSnapshot(census: .deterministic()).entries
            .filter { $0.type != .instrument && $0.type != .midiEffect }

    private static func insertKey(_ name: String) -> String {
        name.lowercased().filter { !$0.isWhitespace }
    }

    /// The name an insert slot SHOWS when it is not the plug-in's full name. Measured, never guessed:
    /// Logic 13.0 (ko) shows Pitch Correction as `PitchCor` in the slot and in the Mixer's AX group
    /// description. A plug-in not listed here is read back under its full name.
    static let slotDisplayNames: [String: [String]] = [
        "Pitch Correction": ["PitchCor"],
        // Measured in the insert slot of a stereo strip, one stock effect after the other (13.0.1 en, 2026-12-29).
        "Linear Phase EQ": ["Linear EQ"], "Single Band EQ": ["Single EQ"], "Adaptive Limiter": ["AdLimit"],
        "Multipressor": ["Multipr"], "Delay Designer": ["Delay D"], "Microphaser": ["McrPhas"], "Modulation Delay": ["ModDel"],
        "Ringshifter": ["Ringshift"], "Rotor Cabinet": ["Rotor"], "Scanner Vibrato": ["ScanVib"], "Clip Distortion": ["ClipDist"],
        "EVOC 20 Filterbank": ["EVOC FB"], "Spectral Gate": ["SpecGate"], "Direction Mixer": ["DirMix"],
        "Stereo Spread": ["Spread"], "Pitch Shifter": ["PShft"], "Vocal Transformer": ["VocalTrf"],
        "Distortion II": ["Dist II"], "Phase Distortion": ["PhaseDist"], "Test Oscillator": ["TestOsc"], "Beat Breaker": ["Beat Break"],
        "Correlation Meter": ["Correlatio"], "Level Meter": ["Level Mtr"], "Loudness Meter": ["Loudness"],
        "Amp Designer": ["Amp"], "Bass Amp Designer": ["Bass Amp"],
        "Vintage Console EQ": ["Cnsl EQ"], "Vintage Graphic EQ": ["Graph EQ"], "Vintage Tube EQ": ["Tube EQ"],
        // #1417 — measured on Logic 13.0 (ko-KR): a Sample Delay slot reads back "SmpleDly".
        "Sample Delay": ["SmpleDly"],
        // #1430: measured in the insert slots on a mono-to-stereo track.
        "Space Designer": ["Space D"],
        "Stereo Delay": ["St-Delay"],
    ]

    /// A stock Audio FX name to its menu paths, built from measured data (PluginInsertMenuCanon).
    /// A name or category the canon has not measured gives nil: the caller refuses, nothing is guessed.
    static func pluginInsertSpec(named rawName: String) -> PluginInsertSpec? {
        let key = insertKey(rawName)
        guard !key.isEmpty,
              let entry = insertCatalog.first(where: { insertKey($0.displayName) == key }),
              PluginInsertMenuCanon.measuredPluginNames.contains(entry.displayName),
              PluginInsertMenuCanon.measuredRootCategories.contains(entry.category) else {
            return nil
        }
        // Channel EQ is also offered at the top of the root menu; the path it always had stays.
        var bases = [[entry.category, entry.displayName]]
        if entry.displayName == "Channel EQ" { bases.insert(["Channel EQ"], at: 0) }
        return PluginInsertSpec(
            canonicalName: entry.displayName,
            aliases: [entry.displayName] + (slotDisplayNames[entry.displayName] ?? []),
            menuPaths: insertPaths(bases)
        )
    }

    // The insert itself can occupy Logic through the ordinary two-second
    // grace. Reserve bounded time for the chain census before admitting the
    // leaf. The choice still uses the original admission deadline.
    static func admitPluginInsertChoice() -> Bool {
        OperationTraceContext.current?.reserveMenuCleanup?()
        return OperationTraceContext.admitMenuChoice()
    }

    static func defaultInsertPlugin(
        params: [String: String],
        runtime: AXLogicProElements.Runtime = .production,
        selectPlugin: ((PluginInsertSpec, AXUIElement, String?, AXHelpers.Runtime) async -> MenuSelectionOutcome)? = nil,
        rollback: (AXLogicProElements.Runtime) async -> PluginInsertUndo = undoPluginInsert,
        readbackTimeoutMs: Int = 2_000,
        beforePress: () -> Void = {}
    ) async -> ChannelResult {
        let requestedTrack = (params["track"] ?? params["track_index"] ?? params["index"]).flatMap(Int.init)
        guard AXMixerStripBinding.current != nil || (requestedTrack ?? -1) >= 0 else {
            return .error(HonestContract.encodeStateC(
                error: .invalidParams,
                hint: "insert_plugin requires explicit 'track' (Int >= 0) or a 'target_ref'"
            ))
        }
        let expectedBus = params["expected_input_bus"].flatMap(Int.init)
        if params["expected_input_bus"] != nil, !(1...256).contains(expectedBus ?? 0) {
            return .error(HonestContract.encodeStateC(
                error: .invalidParams, hint: "expected_input_bus must be a bus number from 1 to 256",
                extras: ["write_attempted": false]
            ))
        }
        // Optional: without one the plug-in goes into the first empty Audio FX slot.
        var requestedSlot: Int?
        if let slotRaw = params["slot"] ?? params["insert"] {
            guard let parsed = Int(slotRaw), parsed >= 0 else {
                return .error(HonestContract.encodeStateC(
                    error: .invalidParams,
                    hint: "insert_plugin 'slot' must be an Int >= 0 when given"
                ))
            }
            requestedSlot = parsed
        }
        // #871 — the channel configuration, when the caller names one. Optional: a strip that
        // offers exactly one, or offers the spec's preference, needs no choice made. It becomes
        // REQUIRED in effect on a strip that offers several and none preferred — the case that was
        // simply unreachable before, because the caller had no way to express it.
        let configuration = (params["configuration"] ?? params["channel_configuration"])?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard let pluginName = params["plugin_name"] ?? params["plugin"] ?? params["name"],
              let spec = pluginInsertSpec(named: pluginName) else {
            let requestedPluginName: Any
            if let rawPluginName = params["plugin_name"] ?? params["plugin"] ?? params["name"] {
                requestedPluginName = rawPluginName
            } else {
                requestedPluginName = NSNull()
            }
            return .error(HonestContract.encodeStateC(
                error: .invalidParams,
                hint: "unsupported plugin for insert_plugin: its menu path is not in the measured canon (stock Audio FX only)",
                extras: ["requested_plugin_name": requestedPluginName]
            ))
        }
        guard let app = AXLogicProElements.appRoot(runtime: runtime),
              let window = AXLogicProElements.mainWindow(runtime: runtime),
              case let .success(document) = AXLogicProElements.projectPickerDocumentRead(window, runtime: runtime) else {
            return .error(HonestContract.encodeStateC(
                error: .elementNotFound, hint: "Cannot retain the Mixer document for insert_plugin",
                extras: ["write_attempted": false]
            ))
        }
        let mixerLookup = AXLogicProElements.mixerAreaLookup(in: window, runtime: runtime)
        guard mixerLookup.mixer != nil || mixerLookup.childrenUnread else {
            return .error(HonestContract.encodeStateC(
                error: .elementNotFound,
                hint: "Cannot locate visible mixer for insert_plugin"
            ))
        }
        // #982: a Mixer whose children did not read is refused for that reason, not reported as a
        // Mixer too small for the requested track or as no Mixer at all.
        guard let mixer = mixerLookup.mixer,
              let enumeration = AXLogicProElements.stripEnumeration(in: mixer, runtime: runtime.ax) else {
            return .error(HonestContract.encodeStateC(
                error: .elementNotFound,
                hint: "refusing insert_plugin: the mixer's children did not read, so no strip can be "
                    + "addressed. They are unknown, not absent.",
                extras: ["track": requestedTrack ?? NSNull(), "mixer_children_unread": true, "write_attempted": false]
            ))
        }
        guard enumeration.unreadableChildren == 0 else {
            return .error(HonestContract.encodeStateC(
                error: .elementNotFound,
                hint: "refusing insert_plugin: \(enumeration.unreadableChildren) mixer child(ren) "
                    + "would not report a role, so the strips cannot be told apart.",
                extras: [
                    "track": requestedTrack ?? NSNull(),
                    "visible_strips": enumeration.strips.count,
                    "unreadable_mixer_children": enumeration.unreadableChildren,
                    "write_attempted": false,
                ]
            ))
        }
        let strips = enumeration.strips
        var unproved = ""
        guard let target = AXPluginTrackBinding.requestedStrip(
            track: requestedTrack ?? -1, mixer: mixer, runtime: runtime, onRefusal: { unproved = $0 }),
              strips.indices.contains(target.index), CFEqual(strips[target.index], target.strip) else {
            return .error(HonestContract.encodeStateC(
                error: .elementNotFound,
                hint: "refusing insert_plugin: \(AXPluginTrackBinding.unprovedStripHint)",
                extras: ["track": requestedTrack ?? NSNull(), "strip_unproved_reason": unproved,
                         "visible_strips": strips.count, "write_attempted": false]
            ))
        }
        // `track` is what the caller named; `position` is where its strip stands now, for the reads
        // that compare the whole strip list with the one at the press.
        let track: Any = requestedTrack ?? NSNull(), position = target.index
        let strip = target.strip
        guard var slots = verifiedInsertSlots(in: strip, runtime: runtime.ax) else {
            return .error(HonestContract.encodeStateC(
                error: .elementNotFound,
                hint: "refusing insert_plugin: the strip's children did not read, so its insert slots "
                    + "are unknown, not absent.",
                extras: ["track": track, "slot": requestedSlot ?? NSNull(), "strip_children_unread": true,
                         "write_attempted": false]
            ))
        }
        // The census this insert is authorised against: every row, with its read status. Verdicts
        // below compare complete snapshots of this strip against it, never names alone.
        let baseline = slots.map(InsertSlotSnapshot.init)
        // Logic 13.0 (build 7801, measured) keeps one more, clipped row directly below the last
        // insert when every full row is taken. It is the next slot for this insert only, on that
        // host only, and it is re-read before the press.
        var appendStub: AXLogicProElements.PluginInsertSlot?
        if requestedSlot.map({ $0 == slots.count }) ?? !slots.contains(where: { $0.isEmpty }),
           !slots.contains(where: { $0.readStatus == .unclassified }),
           let host = trailingRowHost(runtime), host != .older,
           let children = AXLogicProElements.childrenIfRead(strip, runtime: runtime.ax),
           let stub = AXLogicProElements.trailingAppendStub(after: slots, children: children, runtime: runtime.ax) {
            if case .unmeasured(let build) = host {
                return .error(HonestContract.encodeStateC(
                    error: .elementNotFound,
                    hint: "The trailing insert row is unmeasured on build \(build). A press could replace "
                        + "an existing insert. Run Scripts/livekit/measure_trailing_row.py on a disposable fixture.",
                    extras: ["track": track, "slot": requestedSlot ?? NSNull(),
                             "trailing_row_unmeasured_build": build, "write_attempted": false]
                ))
            }
            slots.append(stub)
            appendStub = stub
        }
        guard !slots.isEmpty, requestedSlot.map({ $0 < slots.count }) ?? true else {
            // #234 — a zero-slot strip names the insert_section_not_enumerable
            // condition (retaining visible_slots:0); an out-of-range index on a
            // non-empty chain keeps the generic wording.
            let detail = AccessibilityChannel.slotAddressingFailureDetail(
                requestedIndex: requestedSlot ?? 0, slotCount: slots.count
            )
            return .error(HonestContract.encodeStateC(
                error: .elementNotFound,
                hint: slots.isEmpty
                    ? "\(detail.observed). \(AccessibilityChannel.insertSectionNotEnumerableRecoveryHint)"
                    : "plugin slot out of range for visible mixer strip",
                extras: ["track": track, "slot": requestedSlot ?? NSNull(), "visible_slots": slots.count]
            ))
        }
        guard !slots.contains(where: { $0.readStatus == .unclassified }) else {
            return .error(HonestContract.encodeStateC(
                error: .elementNotFound,
                hint: "refusing insert_plugin: "
                    + AccessibilityChannel.stripInsertsUnclassifiedMessage
                    + ", so the target slot cannot be named.",
                extras: ["track": track, "slot": requestedSlot ?? NSNull(), "inserts_unclassified": true,
                         "write_attempted": false]
            ))
        }
        // No slot named: the first verified-empty one. Every slot is classified by now, so "first
        // empty" cannot skip an occupied slot whose name did not read.
        guard let slotIndex = requestedSlot ?? slots.firstIndex(where: { $0.isEmpty }) else {
            return .error(HonestContract.encodeStateC(
                error: .elementNotFound,
                hint: "no_free_slot: every visible Audio FX slot on this strip is occupied",
                extras: ["track": track, "visible_slots": slots.count, "write_attempted": false]
            ))
        }
        let targetSlot = slots[slotIndex]
        guard targetSlot.isEmpty else {
            return .error(HonestContract.encodeStateC(
                error: .slotOccupied,
                hint: "slot_occupied: refusing to replace existing plugin",
                extras: [
                    "track": track,
                    "slot": slotIndex,
                    "existing_plugin_name": targetSlot.name ?? NSNull(),
                    "write_attempted": false,
                ]
            ))
        }
        let stripNames = strips.map { AXPluginInstanceIdentity.nameForComparison($0, runtime: runtime.ax) }
        let editorNames = strips.map { AXPluginInstanceIdentity.stripName($0, runtime: runtime.ax) }

        // A first insert can replace a strip, but cannot transfer the operation to
        // another Mixer, Arrange window or document with the same channel names.
        func ownsMixer() -> Bool {
            guard let current = AXLogicProElements.mainWindow(runtime: runtime), CFEqual(current, window),
                  let area = AXLogicProElements.mixerAreaLookup(in: current, runtime: runtime).mixer,
                  CFEqual(area, mixer),
                  case let .success(now) = AXLogicProElements.projectPickerDocumentRead(current, runtime: runtime)
            else { return false }
            return now == document
        }
        func currentStrips() -> [AXUIElement]? {
            guard ownsMixer(), let census = AXLogicProElements.stripEnumeration(in: mixer, runtime: runtime.ax),
                  census.unreadableChildren == 0, census.strips.indices.contains(position) else { return nil }
            return census.strips
        }
        func populationDiffers(_ why: String) { Log.info("Insert population differs: \(why)", subsystem: "ax") }
        let population = PluginDrawing.read(mixer, runtime: runtime, onRefusal: populationDiffers)
        func samePopulation(_ current: [AXUIElement]) -> Bool {
            guard let population else { return current.elementsEqual(strips, by: { CFEqual($0, $1) }) }
            guard CFEqual(population.window, window),
                  population.drawing.elements.elementsEqual(strips, by: { CFEqual($0, $1) }),
                  let next = population.after(position: position, slot: slotIndex, runtime: runtime,
                                              onRefusal: populationDiffers),
                  next.drawing.elements.elementsEqual(current, by: { CFEqual($0, $1) }),
                  let name = next.chains[position][slotIndex]?.name else { return false }
            return spec.matches(name)
        }
        // #1618 also measured an isolated rebuild of the one bus receiver.
        var receiver = strip
        var selectionPressed = false
        func receiverIsCurrent() -> Bool {
            guard let expectedBus else { return true }
            guard let current = currentStrips() else { return false }
            if !CFEqual(current[position], receiver) {
                guard selectionPressed, samePopulation(current) else { return false }
                receiver = current[position]
            }
            for (index, peer) in current.enumerated() where index != position {
                let input = AXLogicProElements.inputSlotReading(in: peer, runtime: runtime.ax)
                if input == .unreadable || busNumber(feeding: input) == expectedBus { return false }
            }
            guard busNumber(feeding: AXLogicProElements.inputSlotReading(in: receiver, runtime: runtime.ax)) == expectedBus,
                  let final = currentStrips(), final.count == current.count else { return false }
            return zip(current, final).allSatisfy { CFEqual($0, $1) }
        }
        func stableOrdinal() -> [AXUIElement]? {
            guard stripNames[position] != nil, let current = currentStrips(),
                  current.map({ AXPluginInstanceIdentity.nameForComparison($0, runtime: runtime.ax) }) == stripNames else { return nil }
            return current
        }
        var lostReceiver = false
        func readChain() -> [InsertSlotSnapshot]? {
            guard !lostReceiver, receiverIsCurrent() else {
                lostReceiver = true
                return nil
            }
            guard let current = currentStrips(), expectedBus == nil || CFEqual(current[position], receiver),
                  let rows = verifiedInsertSlots(in: current[position], runtime: runtime.ax),
                  !rows.contains(where: { $0.readStatus == .unclassified }), ownsMixer() else { return nil }
            return rows.map(InsertSlotSnapshot.init)
        }

        let appendFrame = appendStub.flatMap {
            AXLogicProElements.elementFrame($0.element, runtime: runtime.ax)
        }
        let preInsertWindows = insertEditorWindowBaseline(runtime: runtime)
        beforePress()
        func currentSlot() -> AXLogicProElements.PluginInsertSlot? {
            guard let current = currentStrips(), CFEqual(current[position], strip),
                  let fresh = verifiedInsertSlots(in: strip, runtime: runtime.ax),
                  fresh.map(InsertSlotSnapshot.init) == baseline else { return nil }
            if appendStub == nil { return fresh.indices.contains(slotIndex) ? fresh[slotIndex] : nil }
            guard let appendFrame,
                  let children = AXLogicProElements.childrenIfRead(strip, runtime: runtime.ax),
                  let stub = AXLogicProElements.trailingAppendStub(after: fresh, children: children, runtime: runtime.ax),
                  AXLogicProElements.elementFrame(stub.element, runtime: runtime.ax) == appendFrame else { return nil }
            return stub
        }
        if let expectedBus, !receiverIsCurrent() {
            return .error(HonestContract.encodeStateC(
                error: .routingDependencyUnknown,
                hint: "The selected strip is not the only confirmed receiver of the requested input bus.",
                extras: ["track": track, "expected_input_bus": expectedBus, "write_attempted": false]
            ))
        }
        guard findAudioPluginRootMenu(in: app, runtime: runtime.ax) == nil else {
            return .error(HonestContract.encodeStateC(error: .unsupportedState,
                hint: "A plug-in menu is already open.", extras: ["write_attempted": false]))
        }
        guard let fresh = currentSlot(), fresh.isEmpty, CFEqual(fresh.element, targetSlot.element),
              ownsMixer(), pluginOperationIsCurrent() else {
            var details: [String: Any] = ["track": track, "slot": slotIndex, "write_attempted": false]
            if appendStub != nil { details["append_target_changed"] = true }
            return .error(HonestContract.encodeStateC(
                error: .elementNotFound, hint: "The Mixer document or insert target changed before the slot press",
                extras: details
            ))
        }
        _ = AXHelpers.performAction(targetSlot.element, kAXPressAction, runtime: runtime.ax)
        guard ownsMixer() else {
            return .error(HonestContract.encodeStateC(
                error: .elementNotFound, hint: "Lost the Mixer document before plug-in selection",
                extras: ["track": track, "slot": slotIndex, "write_attempted": false]
            ))
        }
        func maySelect() -> Bool {
            guard ownsMixer(), pluginOperationIsCurrent() else { return false }
            guard expectedBus != nil else { return true }
            guard !lostReceiver, receiverIsCurrent(), let slot = currentSlot(),
                  slot.isEmpty, CFEqual(slot.element, targetSlot.element) else {
                lostReceiver = true
                return false
            }
            return pluginOperationIsCurrent()
        }
        var acquired: AXUIElement?
        let selection: MenuSelectionOutcome
        if let selectPlugin {
            selection = maySelect() && admitPluginInsertChoice()
                ? await selectPlugin(spec, app, configuration, runtime.ax) : .noPathWalked([])
        } else {
            selection = await selectLivePluginFromOpenMenu(
                spec: spec, app: app, configuration: configuration, runtime: runtime.ax,
                acquired: { acquired = $0 }, beforeSelection: maySelect)
        }
        if selection.succeeded { selectionPressed = true }
        guard selection.succeeded else {
            if !OperationTraceContext.canPrepareMenu {
                // A global popup sweep could dismiss a replacement opened by the user.
                if let acquired, ownsMixer(), let live = findAudioPluginRootMenu(in: app, runtime: runtime.ax),
                   CFEqual(live, acquired) {
                    _ = AXHelpers.performAction(acquired, kAXCancelAction, runtime: runtime.ax)
                }
                return .error(HonestContract.encodeStateC(error: OperationTraceContext.menuChoiceError,
                    hint: "Stopped before selecting the plug-in.",
                    extras: ["track": track, "slot": slotIndex, "write_attempted": false]))
            }
            // #1016 — the slot press opened a menu, and this refusal leaves it on screen unless it
            // is closed here. A blind Escape said nothing about whether it worked, and an open Logic
            // popup menu stops Logic answering AppleEvents, so the next call failed for a reason
            // that looked unrelated. The cleanup counts Logic's popup-level windows, cancels them,
            // and says what it saw: `window_count_unavailable` is unknown, never clean.
            let popupCleanup = livePluginPopupMenuCleaner(runtime)
            // #855 — the failure names WHICH step failed and, for the one that actually bites, what
            // the menu offered instead. All three used to be "plugin menu selection failed", and a
            // caller reading that had no way to tell a wrong category name from a channel
            // configuration this strip does not have.
            var refusalExtras: [String: Any] = [
                "track": track,
                "slot": slotIndex,
                "plugin_name": spec.canonicalName,
                "menu_failure": menuFailureLabel(selection),
                "menu_paths_tried": spec.menuPaths.map { $0.joined(separator: " > ") },
                "menu_leaf_offered": menuLeafOffered(selection),
                "requested_configuration": configuration ?? "",
            ]
            refusalExtras.merge(pluginPopupMenuStateFields(popupCleanup)) { _, new in new }
            if !popupCleanup.isClean {
                refusalExtras["recovery_hint"] = "Automatic popup cleanup could not establish a clean "
                    + "Logic popup-menu state after this refusal; the operation terminated because an "
                    + "open menu can block Logic's AppleEvent handler."
            }
            if lostReceiver, let expectedBus {
                refusalExtras["expected_input_bus"] = expectedBus
                refusalExtras["menu_failure"] = "receiver_unverified"
                return .error(HonestContract.encodeStateC(
                    error: .routingDependencyUnknown,
                    hint: "The receiver or empty slot changed while its plug-in menu was open.",
                    extras: refusalExtras))
            }
            return .error(HonestContract.encodeStateC(
                error: .axWriteFailed,
                hint: menuSelectionHint(selection, spec: spec),
                extras: refusalExtras
            ))
        }

        // The reported name and chain verdict must describe the same complete inventory.
        let deadline = Date().addingTimeInterval(Double(readbackTimeoutMs) / 1000)
        var afterSnapshot = readChain()
        while afterSnapshot.flatMap({ $0.indices.contains(slotIndex) ? $0[slotIndex].name : nil }) == nil,
              !lostReceiver, Date() < deadline, ownsMixer(), pluginOperationIsCurrent() {
            try? await Task.sleep(for: .milliseconds(100))
            afterSnapshot = readChain()
        }
        let observed = afterSnapshot.flatMap { $0.indices.contains(slotIndex) ? $0[slotIndex].name : nil }
        var extras: [String: Any] = [
            "track": track,
            "mixer_strip_index": position,
            "slot": slotIndex,
            "plugin_name": spec.canonicalName,
            "observed_plugin_name": observed ?? NSNull(),
            "verify_source": "ax_plugin_slot",
            // #855 — WHICH channel configuration was pressed. It is not always the one the spec
            // prefers: on a mono strip the only configuration on offer is `Mono`, and reporting the
            // request back instead of the choice would hide the entire behaviour this fix adds.
            "menu_leaf_chosen": menuLeafChosen(selection),
        ]
        // The press did nothing that shows: its menu may still be open.
        if observed == nil {
            extras.merge(pluginPopupMenuStateFields(livePluginPopupMenuCleaner(runtime))) { _, new in new }
        }
        // The whole chain of this strip is read back, with each row's read status: inserting must not
        // have moved, replaced or hidden any plug-in that was already there. An unreadable row is not
        // an empty one, and an unreadable row cannot show it is unchanged.
        let outcome = classifyInsertChain(before: baseline, after: afterSnapshot, slot: slotIndex, spec: spec)
        extras["slots_before"] = slots.map { $0.name.map { $0 as Any } ?? NSNull() }
        extras["slots_after"] = afterSnapshot.map { $0.map { $0.name.map { $0 as Any } ?? NSNull() } } ?? NSNull()
        switch outcome {
        case .mounted, .unchanged, .wrongPluginAtTarget: extras["preexisting_slots_unchanged"] = true
        case .unexpectedChange: extras["preexisting_slots_unchanged"] = false
        case .unreadable: extras["preexisting_slots_unchanged"] = NSNull()
        }
        func unverifiedReceiver() -> ChannelResult {
            extras["write_attempted"] = true
            extras.removeValue(forKey: "inverse")
            extras["safe_to_retry"] = false
            extras["rollback_attempted"] = false
            extras["rollback_not_attempted_reason"] = "receiver_unverified"
            return .success(HonestContract.encodeStateB(reason: .readbackUnavailable, extras: extras))
        }
        if let expectedBus {
            extras["expected_input_bus"] = expectedBus
            guard !lostReceiver, receiverIsCurrent() else { return unverifiedReceiver() }
        }
        if let observed, spec.matches(observed), outcome == .mounted {
            guard let confirmed = currentStrips(), samePopulation(confirmed) else {
                extras["target_not_stable"] = true
                return unverifiedReceiver()
            }
            // Only now is the requested plug-in confirmed at the requested slot of the retained
            // strip, so only now may the editor it opened be closed. The editor is matched by the
            // REQUESTED plug-in's full name, never by what a slot read back, and only while this
            // ordinal still names the same strip in an unchanged Mixer strip list.
            if let requestedTrack, stableOrdinal() != nil {
                // #1618 — the call that undoes this insert, only while the ordinal still names the strip.
                extras["inverse"] = [
                    "tool": "logic_mixer", "command": "remove_plugin",
                    "params": ["track": requestedTrack, "slot": slotIndex, "plugin_name": spec.canonicalName,
                               "confirmed": true] as [String: Any],
                ] as [String: Any]
            }
            // The ordinal may remain stable even when the editor title
            // could identify a sibling. Only editor and focus actions need
            // the extra uniqueness proof.
            func stillOwnsEditor() -> Bool {
                guard let stripName = editorNames[position],
                      let current = stableOrdinal(),
                      current.elementsEqual(confirmed, by: { CFEqual($0, $1) }),
                      zip(current, editorNames).allSatisfy({ strip, original in
                          guard let name = AXPluginInstanceIdentity.stripName(strip, runtime: runtime.ax) else { return false }
                          return original?.utf8.elementsEqual(name.utf8) == true
                      }),
                      editorNames.filter({
                          $0?.trimmingCharacters(in: .whitespacesAndNewlines) ==
                              stripName.trimmingCharacters(in: .whitespacesAndNewlines)
                      }).count == 1 else { return false }
                let canonical = VerifiedPluginCatalog.pluginID(forObservedName: spec.canonicalName)
                return insertEditorHasUniqueSlot(in: current[position], index: slotIndex, runtime: runtime.ax) { name in
                    spec.matches(name) || (canonical != nil && VerifiedPluginCatalog.pluginID(forObservedName: name) == canonical)
                } && ownsMixer() && pluginOperationIsCurrent()
            }
            if stillOwnsEditor() {
                extras.merge(closeEditorsOpenedByInsert(
                    since: preInsertWindows, pluginID: spec.canonicalName,
                    trackName: editorNames[position], observedPluginName: spec.canonicalName,
                    targetIsCurrent: stillOwnsEditor,
                    runtime: runtime
                )) { $1 }
            } else {
                extras["post_insert_editor_cleanup_observed"] = false
                extras["post_insert_editor_cleanup_reason"] = "target_not_stable"
            }
            if (extras["post_insert_editor_close_attempts"] as? Int ?? 0) > 0 {
                guard let final = currentStrips(), samePopulation(final), readChain() == afterSnapshot
                else { return unverifiedReceiver() }
            }
            if let expectedBus {
                guard !lostReceiver, receiverIsCurrent() else { return unverifiedReceiver() }
                extras["observed_input_bus"] = expectedBus
            }
            return .success(HonestContract.encodeStateA(extras: extras))
        }
        extras["safe_to_retry"] = false
        extras["requested_plugin_name"] = spec.canonicalName
        // One undo, and only when the chain differs from the pre-insert one in exactly the targeted
        // slot: any other difference is not shown to be this insert's. The chain read afterwards says
        // whether it worked, and `left_on_strip` what is there now.
        var undo = PluginInsertUndo.refused("chain_unchanged")
        switch outcome {
        case .wrongPluginAtTarget:
            let unchangedSinceRead = currentStrips()?.elementsEqual(strips, by: { CFEqual($0, $1) }) == true
                && readChain() == afterSnapshot && pluginOperationIsCurrent()
            undo = unchangedSinceRead ? await rollback(runtime) : .refused("chain_unreadable")
        case .unchanged, .mounted: break
        case .unexpectedChange: undo = .refused("unexpected_chain_change")
        case .unreadable: undo = .refused("chain_unreadable")
        }
        switch undo {
        case .refused(let reason):
            extras["rollback_attempted"] = false
            extras["rollback_not_attempted_reason"] = reason
            if outcome == .unexpectedChange || outcome == .unreadable { extras["chain_change_reason"] = reason }
        case .pressed:
            let deadline = Date().addingTimeInterval(Double(readbackTimeoutMs) / 1000.0)
            func restored() -> Bool { afterSnapshot.map { chainRestored(before: baseline, after: $0) } == true }
            repeat {
                afterSnapshot = readChain()
                if restored() { break }
                try? await Task.sleep(for: .milliseconds(100))
            } while Date() < deadline
            extras["rollback_attempted"] = true
            extras["rollback_verify_source"] = "ax_plugin_slot"
            extras["rollback_succeeded"] = restored()
        }
        extras["left_on_strip"] = afterSnapshot.map { $0.map { $0.name.map { $0 as Any } ?? NSNull() } } ?? NSNull()
        if observed == nil {
            return .success(HonestContract.encodeStateB(
                reason: .readbackUnavailable,
                extras: extras
            ))
        }
        return .success(HonestContract.encodeStateB(
            reason: .readbackMismatch,
            extras: extras
        ))
    }

    /// Evidence for crossing an insert-induced redraw. No AX action is authorized
    /// by the old strip after a pick. Compare the same visible Mixer in place,
    /// without changing its filters or selection to acquire a WholeMixer.
    struct PluginDrawing: @unchecked Sendable {
        struct Insert: Equatable {
            let name: String
            let bypassed: Bool?
        }
        let window: AXUIElement
        let mixer: AXUIElement
        let project: String
        let headers: [AXUIElement]
        let names: [String]
        let drawing: AuxBus.Drawing
        let chains: [[Int: Insert]]
        /// Strips outside the view with a slot that Logic has not filled: it does so when it first draws the strip, and
        /// empties it again when it draws the strips anew (LB-204). They count by their name and place only.
        let undrawn: Set<Int>

        static func read(_ mixer: AXUIElement, runtime: AXLogicProElements.Runtime,
                         onRefusal: ((String) -> Void)? = nil) -> Self? {
            func elements() -> [AXUIElement]? {
                AXLogicProElements.mixerChannelStripsIfCompletelyRead(in: mixer, runtime: runtime.ax)?.strips
            }
            func fail(_ why: String) -> Self? { onRefusal?(why); return nil }
            guard case .found(let window) = AXLogicProElements.arrangeWindowVerifiedRead(runtime: runtime)
            else { return fail("window_unreadable") }
            guard let project = AccessibilityChannel.document(of: window, runtime: runtime), !project.isEmpty
            else { return fail("project_unreadable") }
            guard case .read(let headers) = AXLogicProElements.allTrackHeadersVerifiedRead(in: window, runtime: runtime),
                  !headers.isEmpty else { return fail("headers_unreadable") }
            var names: [String] = []
            for (i, header) in headers.enumerated() {
                guard case .success(let name?) = AXValueExtractors.extractTrackNameResult(from: header, runtime: runtime.ax)
                else { return fail("names[\(i)]_unreadable") }
                names.append(name)
            }
            let view = AXLogicProElements.elementFrame(mixer, runtime: runtime.ax)
            func isUndrawn(_ strip: AXUIElement, _ route: AuxBus.Strip) -> Bool {
                if AuxPeers.placeholder(route) { return true }
                guard let view, let frame = AXLogicProElements.elementFrame(strip, runtime: runtime.ax),
                      frame.minX < view.minX || frame.maxX > view.maxX else { return false }
                if case .destination(let label) = route.output, isGenericOutputCaption(label) { return true }
                return route.input == .unreadable || route.output == .unreadable
            }
            guard let drawing = AccessibilityChannel.auxDrawing(runtime: runtime.ax, isUndrawn: isUndrawn,
                                                                onRefusal: onRefusal, strips: elements)
            else { return nil }
            var chains: [[Int: Insert]] = []
            let undrawn = Set(drawing.elements.indices.filter { isUndrawn(drawing.elements[$0], drawing.routes[$0]) })
            for (i, strip) in drawing.elements.enumerated() {
                if undrawn.contains(i) { chains.append([:]); continue }
                guard let slots = AccessibilityChannel.verifiedInsertSlots(in: strip, runtime: runtime.ax)
                else { return fail("chains[\(i)]_unreadable") }
                var chain: [Int: Insert] = [:]
                for slot in slots where !slot.isEmpty {
                    guard slot.readStatus == .occupiedReadable, let name = slot.name
                    else { return fail("chains[\(i)][\(slot.index)]_unreadable") }
                    chain[slot.index] = Insert(name: name, bypassed: slot.isBypassed)
                }
                chains.append(chain)
            }
            guard let live = elements(), live.elementsEqual(drawing.elements, by: { CFEqual($0, $1) })
            else { return fail("elements_changed_during_read") }
            guard let area = AXLogicProElements.mixerAreaLookup(in: window, runtime: runtime).mixer, CFEqual(area, mixer)
            else { return fail("window.mixer") }
            guard AccessibilityChannel.document(of: window, runtime: runtime) == project else { return fail("project") }
            return Self(window: window, mixer: mixer, project: project, headers: headers, names: names,
                        drawing: drawing, chains: chains, undrawn: undrawn)
        }

        /// The caller separately verifies the exact requested name or empty row.
        func after(position: Int, slot: Int, removing: Bool = false, runtime: AXLogicProElements.Runtime,
                   onRefusal: ((String) -> Void)? = nil) -> Self? {
            func fail(_ why: String) -> Self? { onRefusal?(why); return nil }
            guard chains.indices.contains(position), !undrawn.contains(position) else { return fail("position") }
            guard let next = Self.read(mixer, runtime: runtime, onRefusal: onRefusal) else { return nil }
            guard CFEqual(next.window, window) else { return fail("window") }
            guard project.utf8.elementsEqual(next.project.utf8) else { return fail("project") }
            guard next.headers.elementsEqual(headers, by: { CFEqual($0, $1) }) else { return fail("headers") }
            guard next.names.elementsEqual(names, by: { $0.utf8.elementsEqual($1.utf8) }) else { return fail("names") }
            guard next.drawing.routes.count == drawing.routes.count else { return fail("routes.count") }
            guard !next.undrawn.contains(position) else { return fail("routes[\(position)].undrawn") }
            let unknown = undrawn.union(next.undrawn)
            for (i, route) in drawing.routes.enumerated() {
                let after = next.drawing.routes[i]
                guard route.name?.utf8.elementsEqual((after.name ?? "").utf8) == true else { return fail("routes[\(i)].name") }
                if route != after, !unknown.contains(i) { return fail("routes[\(i)]." + (route.changes(to: after).first ?? "content")) }
            }
            guard next.drawing.follows(drawing) else { return fail("elements_moved") }
            var expected = chains
            if removing {
                guard expected[position].removeValue(forKey: slot) != nil else { return fail("chains[\(position)][\(slot)]") }
            } else {
                guard expected[position][slot] == nil, let mounted = next.chains[position][slot]
                else { return fail("chains[\(position)][\(slot)]") }
                expected[position][slot] = mounted
            }
            for i in expected.indices where !unknown.contains(i) && expected[i] != next.chains[i] { return fail("chains[\(i)]") }
            return next
        }
    }

    /// One insert row as read: its status and name.
    struct InsertSlotSnapshot: Equatable {
        let status: AXLogicProElements.SlotReadStatus
        let name: String?
        init(_ slot: AXLogicProElements.PluginInsertSlot) { status = slot.readStatus; name = slot.name }
        init(status: AXLogicProElements.SlotReadStatus, name: String?) { self.status = status; self.name = name }
        /// A row whose content was read, so equality of two reads is evidence about it.
        var proves: Bool { status == .empty || status == .occupiedReadable }
    }

    /// How the strip changed between the pre-insert census and the read after the press.
    enum InsertChainOutcome: Equatable {
        /// Exactly the requested slot changed, and it now holds the requested plug-in.
        case mounted
        /// Nothing changed.
        case unchanged
        /// Exactly the requested slot changed, to something other than the requested plug-in.
        case wrongPluginAtTarget
        /// Any other row changed (another slot, or more than one): an extra insert, a concurrent
        /// action or a mount elsewhere. Nothing here is this insert's to undo.
        case unexpectedChange
        /// A snapshot is missing or holds a row that did not read; equality proves nothing.
        case unreadable
    }

    /// Compares complete snapshots row by row. A row past either chain's end is an empty row.
    static func classifyInsertChain(
        before: [InsertSlotSnapshot], after: [InsertSlotSnapshot]?, slot: Int, spec: PluginInsertSpec
    ) -> InsertChainOutcome {
        guard let after, before.allSatisfy(\.proves), after.allSatisfy(\.proves) else { return .unreadable }
        let empty = InsertSlotSnapshot(status: .empty, name: nil)
        func row(_ chain: [InsertSlotSnapshot], _ index: Int) -> InsertSlotSnapshot {
            index < chain.count ? chain[index] : empty
        }
        let changed = (0..<max(before.count, after.count, slot + 1)).filter { row(before, $0) != row(after, $0) }
        if changed.isEmpty { return .unchanged }
        guard changed == [slot] else { return .unexpectedChange }
        let landed = row(after, slot)
        return landed.status == .occupiedReadable && landed.name.map(spec.matches) == true
            ? .mounted : .wrongPluginAtTarget
    }

    /// The chain is back as it was: every pre-insert row read again, equal, and provable; rows past
    /// the old chain empty.
    static func chainRestored(before: [InsertSlotSnapshot], after: [InsertSlotSnapshot]) -> Bool {
        for (index, row) in before.enumerated() {
            if index >= after.count || row != after[index] || !row.proves { return false }
        }
        return !after.dropFirst(before.count).contains { $0.status != .empty }
    }

    /// Every audio insert row on one strip with its read status; nil when the strip did not read or
    /// any row could not be classified.
    static func pluginSlotSnapshot(
        position: Int, runtime: AXLogicProElements.Runtime
    ) -> [InsertSlotSnapshot]? {
        guard let mixer = AXLogicProElements.getMixerArea(runtime: runtime),
              let strips = AXLogicProElements.mixerChannelStrips(in: mixer, runtime: runtime.ax),
              position < strips.count,
              let slots = verifiedInsertSlots(in: strips[position], runtime: runtime.ax),
              !slots.contains(where: { $0.readStatus == .unclassified })
        else { return nil }
        return slots.map(InsertSlotSnapshot.init)
    }

    /// Whether the whole Mixer strip list still reads as it did at the press, so that `position` is
    /// still the pressed strip. The AX element cannot say so: the first insert on a strip replaces it
    /// (measured, ko).
    static func stripStillTheTarget(
        position: Int, name: String?, names: [String?], runtime: AXLogicProElements.Runtime
    ) -> Bool {
        guard let name, position < names.count, names[position] == name,
              let mixer = AXLogicProElements.getMixerArea(runtime: runtime),
              let strips = AXLogicProElements.mixerChannelStrips(in: mixer, runtime: runtime.ax)
        else { return false }
        return strips.map { AXPluginInstanceIdentity.nameForComparison($0, runtime: runtime.ax) } == names
    }

    /// An append into the clipped row could replace an occupied insert. The original
    /// live measurement stays pinned even when the locale reference build advances.
    struct TrailingRowReceipt: Decodable {
        let version, build, measurement, measuredAt: String
        struct Slot: Decodable, Equatable {
            let name: String
            let x, y, width, height: Double
            let bypassValue: Bool
        }
        let before, after: [Slot]

        /// The rows as before with one more under them. A strip that grows by a row can move them all up together.
        private var appended: Bool {
            guard after.count == before.count + 1, let first = before.first, let moved = after.first else { return false }
            let shift = first.y - moved.y
            return zip(before, after).allSatisfy { old, new in
                (old.name, old.x, old.width, old.height, old.bypassValue) == (new.name, new.x, new.width, new.height, new.bypassValue)
                    && old.y - new.y == shift
            }
        }

        static var url: URL {
            FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Application Support/LogicProMCP/trailing-row.json")
        }

        func covers(version: String, build: String, now: Date = Date()) -> Bool {
            guard self.version == version, self.build == build, !build.isEmpty, build != "unknown",
                  measurement == "trailing-row-append", !before.isEmpty,
                  before.allSatisfy({ !$0.name.isEmpty && $0.name != "ChromaVerb" }),
                  appended, after.last?.name == "ChromaVerb",
                  zip(after, after.dropFirst()).allSatisfy({ $0.0.y < $0.1.y }),
                  let date = ISO8601DateFormatter().date(from: measuredAt) else { return false }
            return date <= now
        }
    }

    enum TrailingRowHost: Equatable { case measured, unmeasured(String), older }

    static func trailingRowHost(_ runtime: AXLogicProElements.Runtime) -> TrailingRowHost? {
        guard let pid = runtime.logicProPID(), let host = runtime.observeHost(pid),
              let version = host.logicVersion, LogicProSupport.major(version) != nil else { return nil }
        guard LogicProSupport.usesLogic13Behavior(version) else { return .older }
        let build = host.logicBuild ?? "unknown"
        if [("13.0", "7801"), ("13.0.1", "7801.111.1")].contains(where: { $0 == (version, build) }) { return .measured }
        if let data = try? Data(contentsOf: TrailingRowReceipt.url),
           let receipt = try? JSONDecoder().decode(TrailingRowReceipt.self, from: data),
           receipt.covers(version: version, build: build) { return .measured }
        return .unmeasured(build)
    }

    /// The configuration actually pressed, or "" when nothing was.
    static func menuLeafChosen(_ outcome: MenuSelectionOutcome) -> String {
        guard case .selected(let step) = outcome, case .pressed(let leaf) = step else { return "" }
        return leaf
    }

    /// A label a caller can branch on, as distinct from the prose hint.
    static func menuFailureLabel(_ outcome: MenuSelectionOutcome) -> String {
        switch outcome {
        case .selected: return "none"
        case .rootMenuNotFound: return "root_menu_not_found"
        case .noPathWalked(let attempts):
            // The most informative ending wins. A leaf that was REACHED and read says more than a
            // category name that did not match, because reaching it proves the category walked.
            if attempts.contains(where: { if case .leafMissing = $0 { return true } else { return false } }) {
                return "leaf_not_offered_by_this_strip"
            }
            if attempts.contains(where: { if case .pressRefused = $0 { return true } else { return false } }) {
                return "leaf_press_refused"
            }
            if attempts.contains(where: { if case .submenuNeverAppeared = $0 { return true } else { return false } }) {
                return "submenu_never_appeared"
            }
            return "no_path_segment_matched"
        }
    }

    /// What the leaf menu actually contained, when one was reached. Empty when none was.
    static func menuLeafOffered(_ outcome: MenuSelectionOutcome) -> [String] {
        guard case .noPathWalked(let attempts) = outcome else { return [] }
        for attempt in attempts {
            if case .leafMissing(_, let offered) = attempt, !offered.isEmpty { return offered }
        }
        return []
    }

    static func menuSelectionHint(_ outcome: MenuSelectionOutcome, spec: PluginInsertSpec) -> String {
        switch outcome {
        case .selected:
            return ""
        case .rootMenuNotFound:
            return "the plug-in menu never opened: the slot was pressed and no menu carrying the "
                + "audio plug-in library was found"
        case .noPathWalked(let attempts):
            let offered = menuLeafOffered(outcome)
            if !offered.isEmpty {
                return "\(spec.canonicalName) was found, but this strip offers "
                    + "\(offered.joined(separator: ", ")) for it — the last segment of a menu path is "
                    + "the CHANNEL CONFIGURATION, which belongs to the strip and not to the request. "
                    + "Name one with 'configuration' to choose; this operation will not pick a "
                    + "channel layout on your behalf"
            }
            if case .pressRefused = attempts.last {
                return "the insert target changed while its menu was open; nothing was pressed in the menu"
            }
            return "no configured menu path matched: none of "
                + spec.menuPaths.map { $0.joined(separator: " > ") }.joined(separator: " | ")
                + " walked this menu"
        }
    }

    /// #855 — what happened to the whole attempt, not just whether it worked.
    enum MenuSelectionOutcome {
        case selected(MenuPathOutcome)
        /// The slot was pressed and no menu matching the audio-plug-in root ever appeared.
        case rootMenuNotFound
        /// The root was found and every configured path was tried; here is how each ended.
        case noPathWalked([MenuPathOutcome])

        var succeeded: Bool {
            if case .selected = self { return true }
            return false
        }
    }

    private static func selectLivePluginFromOpenMenu(
        spec: PluginInsertSpec,
        app: AXUIElement,
        configuration: String?,
        runtime: AXHelpers.Runtime,
        acquired: (AXUIElement) -> Void,
        beforeSelection: () -> Bool
    ) async -> MenuSelectionOutcome {
        guard let rootMenu = await pollMenu({ findAudioPluginRootMenu(in: app, runtime: runtime) }) else {
            return .rootMenuNotFound
        }
        acquired(rootMenu)
        var attempts: [MenuPathOutcome] = []
        for path in spec.menuPaths {
            let outcome = await pressMenuPath(
                path, rootMenu: rootMenu, configuration: configuration, runtime: runtime, beforeSelection: beforeSelection
            )
            attempts.append(outcome)
            if case .pressed = outcome { return .selected(outcome) }
            // The target changed: another path would press into the same changed target.
            if case .pressRefused = outcome { break }
        }
        return .noPathWalked(attempts)
    }

    /// Why one path did not walk, in the words the failure needs.
    ///
    /// #855 — every one of these used to be the single sentence "plugin menu selection failed",
    /// which is why locating the real cause needed a replication of this algorithm against the live
    /// tree rather than a reading of a response. They are distinguished now because they call for
    /// different fixes: a missing SEGMENT is a wrong category name, a missing LEAF is a channel
    /// configuration this strip does not offer, and no root at all is the menu never having opened.
    enum MenuPathOutcome: Equatable {
        case pressed(leaf: String)
        case segmentMissing(String)
        case submenuNeverAppeared(String)
        /// The leaf menu was reached and read; `offered` is what it actually contained.
        case leafMissing(wanted: String, offered: [String])
        /// The target changed before the press; nothing was pressed.
        case pressRefused(leaf: String)
    }

    /// Reads until the menu is there; an opening menu takes a moment to reach the AX tree.
    static func pollMenu(_ read: () -> AXUIElement?) async -> AXUIElement? {
        let deadline = Date().addingTimeInterval(1.5)
        var menu = read()
        while menu == nil, Date() < deadline {
            try? await Task.sleep(for: .milliseconds(50))
            menu = read()
        }
        return menu
    }

    /// The item to press in a leaf menu, given what the caller preferred.
    ///
    /// #855 — the last segment of a configured path is the CHANNEL CONFIGURATION (`Stereo`,
    /// `Mono`, …), and that is a property of the STRIP, not of the request. Measured 2026-09-12: on
    /// a mono audio track the Compressor submenu offers exactly `["Mono"]`, so all four configured
    /// paths — each ending in `Stereo` or `스테레오` — missed, and the operation refused to insert a
    /// plug-in that was sitting right there. On a stereo strip the same paths walk end to end.
    ///
    /// So the preference is honoured when the strip offers it, and a menu with exactly ONE item is
    /// taken because there is no choice to make. Anything else refuses: picking the first of several
    /// unrequested configurations would be choosing a channel layout on the operator's behalf.
    static func leafChoice(preferred: String, offered: [String], requested: String? = nil) -> String? {
        // #871 — the CALLER's configuration outranks the spec's preference, and is honoured only
        // when the strip actually offers it. A requested value the strip does not have is refused
        // rather than falling back: the caller named a layout, and quietly giving them a different
        // one is the failure this whole path exists to avoid.
        if let requested, !requested.isEmpty {
            if offered.contains(requested) { return requested }
            // #1708 — the request names a configuration, not a label of one locale: `mono` on a
            // Korean strip is the item titled `모노`. A value that names one of the four format
            // LabelSets (its canonical, any case, or any localized label) is matched against
            // what that LabelSet says Logic shows in every locale.
            if let format = pluginFormat(named: requested) {
                return offered.first { format.matches($0) }
            }
            return nil
        }
        if offered.contains(preferred) { return preferred }
        return offered.count == 1 ? offered[0] : nil
    }

    /// The format LabelSet a requested configuration names, or nil when it names none.
    static func pluginFormat(named requested: String) -> AXLocalePolicy.LabelSet? {
        let key = requested.lowercased()
        return AXLocalePolicy.pluginFormatLeafPriority.first { format in
            format.canonical.lowercased() == key || format.labels.contains(requested)
        }
    }

    private static func pressMenuPath(
        _ path: [String],
        rootMenu: AXUIElement,
        configuration: String?,
        runtime: AXHelpers.Runtime,
        beforeSelection: () -> Bool
    ) async -> MenuPathOutcome {
        guard !path.isEmpty else { return .segmentMissing("") }
        var failure = MenuPathOutcome.segmentMissing(path[0])
        guard let menu = pluginFormatMenu(path.dropLast(), in: rootMenu, runtime: runtime, failure: &failure) else { return failure }
        let preferred = path[path.count - 1]
        let offered = AXHelpers.getChildren(menu, runtime: runtime)
            .filter { (AXHelpers.getRole($0, runtime: runtime) ?? "") == (kAXMenuItemRole as String) }
            .compactMap { AXHelpers.getTitle($0, runtime: runtime) }
        guard let wanted = leafChoice(preferred: preferred, offered: offered, requested: configuration),
              let leaf = menuItem(named: wanted, in: menu, runtime: runtime) else {
            return .leafMissing(wanted: preferred, offered: offered)
        }
        guard beforeSelection(), pluginOperationIsCurrent(), admitPluginInsertChoice() else {
            return .pressRefused(leaf: wanted)
        }
        // AX can answer an error to a press Logic carried out. The strip says what happened.
        _ = AXHelpers.performAction(leaf, kAXPressAction, runtime: runtime)
        return .pressed(leaf: wanted)
    }

    /// The menu at the end of `path`. The whole tree is in AX once the root is open, so a category is read and never pressed:
    /// an entry without a submenu is a plug-in, and pressing it would insert it.
    ///
    /// Measured on 13.0.1 (12-29): the root also lists the plug-ins used last under their own names, so after `Distortion` was
    /// inserted the first `Distortion` is that effect and the category follows; and `EQ` holds the three vintage equalizers
    /// inside `Vintage EQ Collection`. So every entry of a name is followed, and the last name is also looked for one menu deeper.
    static func pluginFormatMenu(
        _ path: ArraySlice<String>, in menu: AXUIElement, runtime: AXHelpers.Runtime, failure: inout MenuPathOutcome
    ) -> AXUIElement? {
        guard let segment = path.first else { return menu }
        func entries(_ menu: AXUIElement) -> [(title: String?, submenu: AXUIElement?)] {
            AXHelpers.getChildren(menu, runtime: runtime)
                .filter { (AXHelpers.getRole($0, runtime: runtime) ?? "") == (kAXMenuItemRole as String) }
                .map { item in
                    (AXHelpers.getTitle(item, runtime: runtime), AXHelpers.getChildren(item, runtime: runtime).first {
                        (AXHelpers.getRole($0, runtime: runtime) ?? "") == (kAXMenuRole as String)
                    })
                }
        }
        #if DEBUG
        LanguageTrace.compared("plug-in menu with a path of strings")
        #endif
        let here = entries(menu), named = here.filter { $0.title == segment }
        for submenu in named.compactMap(\.submenu) {
            if let found = pluginFormatMenu(path.dropFirst(), in: submenu, runtime: runtime, failure: &failure) { return found }
        }
        if named.isEmpty { failure = .segmentMissing(segment) } else if named.allSatisfy({ $0.submenu == nil }) {
            failure = .submenuNeverAppeared(segment)
        }
        guard path.count == 1, named.isEmpty else { return nil }
        let deeper = here.compactMap(\.submenu).flatMap(entries).filter { $0.title == segment }.compactMap(\.submenu)
        return deeper.count == 1 ? deeper[0] : nil
    }

    static func menuItem(
        named title: String,
        in menu: AXUIElement,
        runtime: AXHelpers.Runtime
    ) -> AXUIElement? {
        #if DEBUG
        LanguageTrace.compared("menu item with a string")
        #endif
        return AXHelpers.getChildren(menu, runtime: runtime).first {
            (AXHelpers.getRole($0, runtime: runtime) ?? "") == (kAXMenuItemRole as String)
                && AXHelpers.getTitle($0, runtime: runtime) == title
        }
    }

    /// Whether a menu's item titles are the plug-in menu an empty insert slot opens.
    ///
    /// `titles.contains("Audio Units")` plus a hand-written `|| "유틸리티"` recognised this menu in
    /// two languages. Both labels go through AXLocalePolicy now: Audio Units is derived from
    /// Apple's own data, Utility is measured because Apple ships no key for it. Recent plug-in
    /// names are history, not root-menu evidence. An independent built-in category comes from
    /// the existing supported insert paths, excluding the short Recent shortcut paths.
    ///
    /// #993 -- a zh_TW Logic has no Audio Units item: its menu ends in one `音訊單元：<maker>` item
    /// per manufacturer (see `pluginMenuAudioUnitsManufacturerItem`), so either form is accepted.
    static func isAudioPluginRootMenu(titles: [String]) -> Bool {
        let hasStockCategory = ["Compressor", "Channel EQ"].contains { name in
            pluginInsertSpec(named: name)?.menuPaths.contains { path in
                path.count > 2 && titles.contains(path[0])
            } ?? false
        }
        return titles.contains(where: {
            AXLocalePolicy.pluginMenuAudioUnits.matches($0)
                || AXLocalePolicy.pluginMenuAudioUnitsManufacturerItem.matches($0, mode: .prefix)
        })
            && titles.contains(where: { AXLocalePolicy.pluginMenuUtility.matches($0) })
            && hasStockCategory
    }

    static func findAudioPluginRootMenu(
        in element: AXUIElement,
        runtime: AXHelpers.Runtime,
        depth: Int = 0
    ) -> AXUIElement? {
        guard depth <= 8 else { return nil }
        if (AXHelpers.getRole(element, runtime: runtime) ?? "") == (kAXMenuRole as String) {
            let titles = AXHelpers.getChildren(element, runtime: runtime).compactMap {
                AXHelpers.getTitle($0, runtime: runtime)
            }
            if isAudioPluginRootMenu(titles: titles) {
                return element
            }
        }
        for child in AXHelpers.getChildren(element, runtime: runtime) {
            if let found = findAudioPluginRootMenu(in: child, runtime: runtime, depth: depth + 1) {
                return found
            }
        }
        return nil
    }

    /// What became of the one undo a wrong insert is allowed.
    enum PluginInsertUndo: Equatable, Sendable {
        /// The entry was pressed once. Only the insert chain read afterwards says whether it worked.
        case pressed
        /// Nothing was pressed, and why.
        case refused(String)

        var label: String { if case .refused(let reason) = self { reason } else { "pressed" } }
    }

    /// Presses Edit > Undo once, when the opened menu shows a plug-in insert on top of the undo
    /// stack. Anything else there is the user's. Read only while the menu is open: the title of a
    /// closed menu can name an older action (LB-79).
    static func undoPluginInsert(runtime: AXLogicProElements.Runtime) async -> PluginInsertUndo {
        let path = AXLocalePolicy.editUndoMenuPath, ax = runtime.ax
        guard let menuBar = AXLogicProElements.getMenuBar(runtime: runtime),
              let edit = AXLocalePolicy.findMenuBarItem(in: menuBar, matching: path.bar, runtime: ax) else {
            return .refused("edit_menu_unreadable")
        }
        func isOpen() -> Bool { AXHelpers.getAttribute(edit, kAXSelectedAttribute as String, runtime: ax) as Bool? == true }
        func insertEntry() -> AXUIElement? {
            guard isOpen(),
                  let item = AXLocalePolicy.findMenuItem(under: edit, matching: path.item, mode: path.itemMode, runtime: ax),
                  let title = AXHelpers.getTitle(item, runtime: ax),
                  AXLocalePolicy.undoPluginInsertMenuItem.containsAny(in: title),
                  AXHelpers.getAttribute(item, kAXEnabledAttribute, runtime: ax) as Bool? == true else { return nil }
            return item
        }
        if !isOpen() { _ = AXHelpers.performAction(edit, kAXPressAction, runtime: ax) }
        let deadline = Date().addingTimeInterval(1)
        var entry = insertEntry()
        while entry == nil, Date() < deadline {
            try? await Task.sleep(for: .milliseconds(50))
            entry = insertEntry()
        }
        guard let entry else {
            if isOpen(), await !closeMenu(of: edit, runtime: runtime) { return .refused("edit_menu_left_open") }
            return .refused("undo_entry_is_not_a_plugin_insert")
        }
        _ = AXHelpers.performAction(entry, kAXPressAction, runtime: ax)
        return .pressed
    }
}
