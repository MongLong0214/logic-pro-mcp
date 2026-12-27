@preconcurrency import ApplicationServices
import Foundation

/// Logic applies a control to its view's selection only when the target belongs to it.
/// A rename undo can restore Mixer membership without moving a single track header.
enum ControlSelection {
    enum Field: Sendable {
        case aux, volume, master, stripName, pan, mute, solo, arm, monitoring, automation, input, output
        case sends, sendLevel, sendBypass, sendMode, inserts, insertState, sideChain

        var toggle: Bool { self == .mute || self == .solo || self == .arm }
        var headerControl: Bool {
            toggle || self == .monitoring || ((self == .volume || self == .pan) && AXMixerStripBinding.current == nil)
        }
    }

    static let fields: [String: Field] = [
        "mixer.rename_exact": .stripName, "mixer.set_volume": .volume, "mixer.set_master_volume": .master, "mixer.set_pan": .pan,
        "track.set_mute": .mute, "track.set_solo": .solo, "track.set_arm": .arm,
        "track.set_input_monitoring": .monitoring, "track.set_automation": .automation,
        "mixer.ensure_aux_bus_verified": .aux, "mixer.remove_aux_bus_verified": .aux,
        "mixer.set_output_verified": .output, "mixer.set_input_bus_verified": .input,
        "mixer.set_send_output_verified": .sends, "mixer.set_send_level_verified": .sendLevel,
        "mixer.set_send_mode_verified": .sendMode, "mixer.set_send_bypass_verified": .sendBypass,
        "plugin.insert": .inserts, "plugin.remove": .insertState,
        "plugin.insert_verified": .inserts, "plugin.set_bypass_verified": .insertState,
        "mixer.set_side_chain_verified": .sideChain
    ]

    /// Only the arm_only dispatcher owns a sweep. Ordinary arm writes retain isolation.
    @TaskLocal static var armSweep: ArmSweep?

    /// Shared selections belong to the whole sweep. A temporary singleton is
    /// valid only on the retained document, rail, Mixer and ordered rows.
    final class ArmSweep: @unchecked Sendable {
        private let lock = NSLock()
        private var original: Snapshot?
        private var temporary: Int?
        let regions = RegionLoan()

        private func stillOwned(_ start: Snapshot) -> Bool {
            guard let temporary, let now = start.live() else { return false }
            return now.rail == [temporary] && now.mixer == [temporary]
        }

        var selectionLost: Bool {
            lock.withLock { original.map { !stillOwned($0) } ?? false }
        }

        func refusal(index: Int) -> ChannelResult {
            return .error(HonestContract.encodeStateC(error: .trackSelectionFailed,
                hint: "The arm sweep could not prove its next selection.",
                extras: ["track": index, "selection_error": "arm_sweep_selection_lost",
                         "write_attempted": false, "fallback_unsafe": true]))
        }

        func prepare(_ step: Snapshot) -> Bool {
            lock.withLock {
                if let original {
                    guard stillOwned(original), let temporary,
                          step.tracks == [temporary], step.mixer?.selected == [temporary] else { return false }
                    if step.index == temporary { return true }
                } else {
                    guard step.tracks.count > 1, step.tracks == step.mixer?.selected else { return true }
                    original = step
                }
                guard step.isolate(regions: regions) else { return false }
                temporary = step.index
                return true
            }
        }

        var ownsSelection: Bool { lock.withLock { original != nil } }

        func finish() -> Bool? {
            lock.withLock {
                guard let original else { return nil }
                guard let now = original.live() else { return false }
                if now.rail == original.tracks && now.mixer == original.tracks { return true }
                guard let temporary, now.rail == [temporary], now.mixer == [temporary],
                      original.runtime.modifiersDown().isEmpty,
                      AccessibilityChannel.textEditorFocusedRefusal(runtime: original.runtime) == nil,
                      !AXHelpers.controlLookupStopped else { return false }
                return original.set(original.tracks)
            }
        }
    }

    // Only AX selection can open this loan. The enclosing command owns its
    // inverse, including when identity or permission is lost before the action.
    actor SelectionLoan {
        private var close: (@Sendable () async -> Bool)?
        func retain(_ inverse: @escaping @Sendable () async -> Bool) { close = inverse }
        @discardableResult func finish() async -> Bool {
            guard let close else { return true }
            self.close = nil
            let restored = await close()
            if !restored { Log.info("Could not hide the borrowed track Mixer", subsystem: "ax") }
            return restored
        }
    }
    @TaskLocal static var selectionLoan: SelectionLoan?

    static func withSelectionLoan<T: Sendable>(enabled: Bool = true, onFailure: ((T) -> T)? = nil, isolation: isolated (any Actor)? = #isolation,
                                     _ body: () async -> T) async -> T {
        if !enabled || selectionLoan != nil { return await body() }
        let loan = SelectionLoan()
        let result = await $selectionLoan.withValue(loan, operation: body)
        guard await loan.finish() else { return onFailure?(result) ?? result }
        return result
    }

    @TaskLocal static var headerOnly = false
    @TaskLocal static var selectRuntime: AXLogicProElements.Runtime?
    @TaskLocal static var pressedTrack: Int?
    @TaskLocal static var toggleRouter: ChannelRouter?
    @TaskLocal static var directedToggle = false
    @TaskLocal static var covered: Field?
    @TaskLocal static var checkedSlider: (binding: AXMixerStripBinding.Binding, index: Int)?
    @TaskLocal static var probe: Probe?

    // The first rail read is the keyboard ladder's original selection. Taking
    // another snapshot would silently adopt a user change before the write guard.
    static var toggleOrigin: Snapshot? {
        guard !directedToggle, pressedTrack == nil, let source = probe?.source,
              source.field.toggle else { return nil }
        return source
    }

    // The channel's final receipt can lose a probe when another channel answers.
    final class Probe: @unchecked Sendable {
        private let lock = NSLock()
        private var sent = false
        fileprivate let source: Snapshot
        init(_ source: Snapshot) { self.source = source }
        func mark() {
            ControlSelection.regions?.capture(source.runtime)
            lock.withLock { sent = true }
        }
        var attempted: Bool { lock.withLock { sent } }
        func landed(_ target: Int) -> Bool {
            guard source.index == target else { return false }
            guard let rail = Snapshot.Rail(runtime: source.runtime), let original = source.rail,
                  CFEqual(rail.rail, original.rail), rail.headers.elementsEqual(original.headers, by: { CFEqual($0, $1) })
            else { return false }
            return rail.selected == rail.headers.indices.map { $0 == target }
        }
    }

    // LB-181: Undo can focus the target without selecting its header. Only
    // an unchanged, fully observed rail permits a single trip away and back.
    // A singleton already on the target is a successful Select (LB-179).
    static func focusDetour(original: [Int], target: Int) -> Int? {
        original.first { $0 != target }
    }

    static func keyTargets(_ index: Int, runtime: AXLogicProElements.Runtime) -> Bool {
        !headerOnly && AccessibilityChannel.selectionIsExclusive(index: index, runtime: runtime)
    }

    static func mixerTargets(_ index: Int, runtime: AXLogicProElements.Runtime, beforeKey: Bool = false, allowAbsent: Bool = false) -> Bool {
        guard case .found(let window) = AXLogicProElements.arrangeWindowRead(runtime: runtime) else { return false }
        let lookup = AXMixerStripBinding.currentMixerLookup(in: window, runtime: runtime)
        if case .notFound = lookup {
            // Never downgrade an existing Mixer loan or a lost linked selection.
            guard allowAbsent, !beforeKey, selectionLoan == nil, probe?.source.mixer == nil,
                  let rail = Snapshot.Rail(runtime: runtime), rail.headers.indices.contains(index),
                  !AXHelpers.controlLookupStopped else { return false }
            return rail.selected == rail.headers.indices.map { $0 == index }
        }
        guard case .found(let owner) = lookup, let mixer = Mixer.read(runtime, window: window, owner: owner) else {
            if beforeKey { Log.info("Toggle key refused: no readable Mixer selection", subsystem: "ax") }
            return false
        }
        if AXLogicProElements.filteredMixerTargets(index, mixer: mixer, runtime: runtime) { return true }
        guard mixer.selected == [index] else {
            if beforeKey { Log.info("Toggle key refused: Mixer selected \(mixer.selected), expected [\(index)]", subsystem: "ax") }
            return false
        }
        let mapped = AXLogicProElements.mixerTrackLayoutRefusal(mixer: mixer.owner, census: mixer.strips,
            runtime: runtime, requireUniqueMapping: true, allowAll: true) == nil ||
            AXLogicProElements.mixerTrackLayoutRefusal(mixer: mixer.owner, census: mixer.strips, runtime: runtime) == nil
        if beforeKey && !mapped { Log.info("Toggle key refused: Mixer layout", subsystem: "ax") }
        return mapped
    }

    static func backgroundTrackWrite(_ runtime: AXLogicProElements.Runtime) -> Bool {
        guard let pid = runtime.logicProPID(), let front = runtime.focusedApplicationPID(), front != pid else { return false }
        return LogicProSupport.usesLogic13Behavior(runtime.observeHost(pid)?.logicVersion)
    }

    // A key cannot address a track outside the selection. Use its own native button
    // when the Mixer proves the complete mapping. The header still supplies readback.
    static func directedButton(_ index: Int, name: String, runtime: AXLogicProElements.Runtime) -> AXUIElement? {
        let background = backgroundTrackWrite(runtime)
        guard background || directedToggle || (probe?.source.mixer?.selected.count ?? 0) > 1,
              !headerOnly, let mixer = Mixer.read(runtime), mixer.strips.indices.contains(index),
              !mixer.selected.contains(index) || (background && mixer.selected == [index]),
              AXLogicProElements.mixerTrackLayoutRefusal(mixer: mixer.owner, census: mixer.strips,
                  runtime: runtime, requireUniqueMapping: true, allowAll: true) == nil,
              case .success(let controls) = AXHelpers.childrenResult(mixer.strips[index], runtime: runtime.ax),
              let label = [UIFlow.mute, UIFlow.solo,
                           AXLocalePolicy.trackRecordButton].first(where: { $0.canonical == name }) else { return nil }
        let matches = controls.filter {
            AXHelpers.getRole($0, runtime: runtime.ax) == kAXButtonRole as String &&
            label.containsNormalized(AXHelpers.getDescription($0, runtime: runtime.ax))
        }
        return matches.count == 1 ? matches[0] : nil
    }

    struct Mixer {
        let window: AXUIElement
        let document: String?
        let owner: AXUIElement
        let strips: [AXUIElement]
        let selected: [Int]

        static func read(_ runtime: AXLogicProElements.Runtime) -> Mixer? {
            guard case .found(let window) = AXLogicProElements.arrangeWindowRead(runtime: runtime),
                  case .found(let owner) = AXMixerStripBinding.currentMixerLookup(in: window, runtime: runtime) else { return nil }
            return read(runtime, window: window, owner: owner)
        }

        static func read(_ runtime: AXLogicProElements.Runtime, window: AXUIElement, owner: AXUIElement) -> Mixer? {
            guard let strips = AXLogicProElements.mixerChannelStripsIfCompletelyRead(in: owner, runtime: runtime.ax)?.strips,
                  case .success(.elements(let children)) = AXHelpers.getAXUIElementArrayRead(
                    owner, kAXSelectedChildrenAttribute as String, runtime: runtime.ax) else { return nil }
            let selected = strips.indices.filter { i in children.contains { CFEqual($0, strips[i]) } }
            guard selected.count == children.count else { return nil }
            let document = try? AXLogicProElements.projectPickerDocumentRead(window, runtime: runtime).get()
            return Mixer(window: window, document: document, owner: owner, strips: strips, selected: selected)
        }
    }

    struct Snapshot {
        typealias Rail = AccessibilityChannel.ToggleSelection
        let runtime: AXLogicProElements.Runtime
        let rail: Rail?
        let mixer: Mixer?
        let index: Int
        let field: Field

        var tracks: [Int] { rail.map { r in r.selected.indices.filter { r.selected[$0] } } ?? [] }
        var members: [Int] { field.headerControl ? tracks : mixer?.selected ?? [] }

        // A toggle can start on a header and finish on the selection through a key.
        var atRisk: [Int] {
            let views = field.toggle ? [tracks, mixer?.selected ?? []] : [members]
            return Set(views.filter { $0.count > 1 && $0.contains(index) }.flatMap { $0 })
                .subtracting([index]).sorted()
        }

        func name(_ i: Int) -> String {
            if field.headerControl, let rail, rail.headers.indices.contains(i),
               let field = AXLogicProElements.trackNameField(in: rail.headers[i], runtime: runtime),
               let name = AXHelpers.getDescription(field, runtime: runtime.ax) { return name }
            if let mixer, mixer.strips.indices.contains(i),
               case .success(.some(let name)) = AXPluginInstanceIdentity.stripNameResult(mixer.strips[i], runtime: runtime.ax) {
                return name
            }
            return "row \(i)"
        }

        func refusal(_ why: String) -> ChannelResult {
            var facts: [String: Any] = ["track": index, "write_attempted": false, "also_selected": atRisk,
                                        "at_risk_tracks": atRisk.map(name), "terminal": true]
            if mixer == nil && !field.headerControl {
                facts["mixer_selection_unreadable"] = true
                facts["selected_track_names"] = tracks.compactMap { i -> String? in
                    guard let rail else { return nil }
                    return try? AXValueExtractors.extractTrackNameResult(from: rail.headers[i], runtime: runtime.ax).get()
                }
            }
            if let end = live() {
                facts["rail_selected_after"] = end.rail
                facts["mixer_selected_after"] = end.mixer
                facts["selection_restored"] = end.rail == tracks && end.mixer == mixer?.selected
            }
            return .error(HonestContract.encodeStateC(error: .selectionNotExclusive, hint: why, extras: facts))
        }

        /// Neither an ordinal nor a successful setter is evidence of membership.
        func live() -> (rail: [Int], mixer: [Int])? {
            guard let rail, let mixer, let r = Rail(runtime: runtime), let m = Mixer.read(runtime),
                  let document = mixer.document, m.document == document, CFEqual(mixer.window, m.window),
                  CFEqual(rail.rail, r.rail), CFEqual(mixer.owner, m.owner),
                  rail.headers.elementsEqual(r.headers, by: { CFEqual($0, $1) }),
                  mixer.strips.elementsEqual(m.strips, by: { CFEqual($0, $1) }) else { return nil }
            return (r.selected.indices.filter { r.selected[$0] }, m.selected)
        }

        func sameRows(checkSelection: Bool) -> Bool {
            if field.headerControl {
                guard let rail, let current = Rail(runtime: runtime), CFEqual(rail.rail, current.rail),
                      rail.headers.elementsEqual(current.headers, by: { CFEqual($0, $1) }),
                      !checkSelection || current.selected == rail.selected else { return false }
                if !field.toggle || mixer == nil { return true }
            }
            guard let mixer else { return false }
            guard let current = Mixer.read(runtime) else { return false }
            return CFEqual(mixer.window, current.window) && mixer.document == current.document &&
                CFEqual(mixer.owner, current.owner) && mixer.strips.elementsEqual(current.strips, by: { CFEqual($0, $1) }) &&
                (!checkSelection || current.selected == mixer.selected)
        }

        // Any control write can rebuild the whole strip population. Capture
        // names before the write, while the old handles can still answer.
        struct RowNames: Equatable {
            let headers: [Data]
            let strips: [Data]

            init?(_ source: Snapshot) {
                guard let mixer = source.mixer, let rail = source.rail else { return nil }
                let ax = source.runtime.ax
                let tracks = rail.headers.compactMap { try? AXValueExtractors.extractTrackNameResult(from: $0, runtime: ax).get() }
                // A master identified by its Dim control may have no Name
                // field. Keep its position distinct from every user name.
                let names = mixer.strips.compactMap { strip -> String? in
                    if let name = AXPluginInstanceIdentity.stripName(strip, runtime: ax) { return name }
                    return AXLogicProElements.isMasterStrip(strip, runtime: ax) ? "" : nil
                }
                guard tracks.count == rail.headers.count, names.count == mixer.strips.count,
                      Set(tracks).count == tracks.count, Set(names).count == names.count,
                      !tracks.contains(""), names.indices.contains(source.index), !names[source.index].isEmpty else { return nil }
                headers = tracks.map { Data($0.utf8) }
                strips = names.map { Data($0.utf8) }
            }
        }

        func afterWrite(_ before: RowNames?, newName: String?) -> Snapshot? {
            // A hidden Mixer selected through MCU has only the retained rail.
            if mixer == nil { return sameRows(checkSelection: false) ? self : nil }
            guard let mixer, let document = mixer.document, !document.isEmpty, let fresh = Mixer.read(runtime),
                  CFEqual(mixer.window, fresh.window), fresh.document?.utf8.elementsEqual(document.utf8) == true else { return nil }
            let current = Snapshot(runtime: runtime, rail: Rail(runtime: runtime), mixer: fresh, index: index, field: field)
            if CFEqual(mixer.owner, fresh.owner), mixer.strips.elementsEqual(fresh.strips, by: { CFEqual($0, $1) }),
               let rail, let now = current.rail, CFEqual(rail.rail, now.rail),
               rail.headers.elementsEqual(now.headers, by: { CFEqual($0, $1) }) { return current }
            // Full order includes both neighbours, even for a rebuilt Mixer.
            guard let before, let after = RowNames(current), current.live() != nil else { return nil }
            if before != after {
                guard field == .stripName, let newName else { return nil }
                var expected = before.strips
                expected[index] = Data(newName.utf8)
                guard after.strips == expected, after.headers == before.headers else { return nil }
            }
            return current
        }

        func set(_ rows: [Int], expectingRail: [Int]? = nil) -> Bool {
            guard let mixer, !rows.isEmpty, rows.allSatisfy(mixer.strips.indices.contains) else { return false }
            _ = AXHelpers.setAttribute(mixer.owner, kAXSelectedChildrenAttribute,
                                       rows.map { mixer.strips[$0] } as CFArray, runtime: runtime.ax)
            return ReadbackPoll.until(bound: 600_000, step: 10_000, confirm: false) {
                guard let now = live() else { return false }
                return now.rail == (expectingRail ?? rows) && now.mixer == rows
            }
        }

        func isolate(association: AXPluginTrackBinding.Binding? = nil, regions: RegionLoan? = ControlSelection.regions) -> Bool {
            guard field != .master, let mixer, let rail, mixer.strips.indices.contains(index) else { return false }
            let track = association?.trackIndex ?? index
            guard rail.headers.indices.contains(track) else { return false }
            if let association {
                // All view can put an Aux before the track. Use the proved
                // header and strip, never the strip ordinal as a rail index.
                guard CFEqual(association.window, mixer.window), CFEqual(association.mixer, mixer.owner),
                      CFEqual(association.header, rail.headers[track]), CFEqual(association.strip, mixer.strips[index])
                else { return false }
            } else if AXLogicProElements.mixerTrackLayoutRefusal(mixer: mixer.owner, census: mixer.strips,
                runtime: runtime, requireUniqueMapping: true, allowAll: true) != nil {
                guard tracks == mixer.selected, AXLogicProElements.mixerTrackLayoutRefusal(
                    mixer: mixer.owner, census: mixer.strips, runtime: runtime) == nil else { return false }
            }
            let alreadyAlone = tracks == [track] && mixer.selected == [index]
            if !alreadyAlone {
                guard AXHelpers.isAttributeSettable(mixer.owner, kAXSelectedChildrenAttribute, runtime: runtime.ax) == true else { return false }
                regions?.capture(runtime)
            }
            guard let before = live(), before.rail == tracks, before.mixer == mixer.selected,
                  !AXHelpers.controlLookupStopped else { return false }
            if alreadyAlone { return true }
            return set([index], expectingRail: [track])
        }

        func restore(probed: Bool, original: Snapshot? = nil) -> Bool {
            let tracks = (original ?? self).tracks
            guard let mixer = (original ?? self).mixer, let now = live() else { return false }
            if now.rail == tracks && now.mixer == mixer.selected { return true }
            // MCU may already have put just the original rail row back. Only repair a
            // known probe state, never an unrelated selection made during the operation.
            let atTarget = now.rail == [index] && now.mixer == [index]
            let partial = probed && now.rail == tracks && now.mixer == tracks && tracks.count == 1
            guard atTarget || partial, !mixer.selected.isEmpty,
                  mixer.selected.count > 1 || mixer.selected == tracks else { return false }
            if set(mixer.selected, expectingRail: tracks) { return true }
            if let after = live(), after.rail != [index] || after.mixer != [index] { _ = set([index]) }
            return false
        }

        // Compare only the observed facts. Display formatting, editor handles
        // and the provenance of a menu read are not properties of a slot.
        private static func encoded<T: Encodable>(_ facts: T) -> String? {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            guard let data = try? encoder.encode(facts) else { return nil }
            return String(decoding: data, as: UTF8.self)
        }

        struct SendFact: Encodable, Equatable {
            let index: Int
            let destination: String?
            let mode: String?
            let independentPan: Bool?
            let bypass: Bool?
            let level: Double?

            init(_ slot: SendSlotObservation) {
                index = slot.ordinal
                destination = slot.checkedDestination ?? slot.destinationDisplay
                mode = slot.mode
                independentPan = slot.independentPan
                bypass = slot.bypassed
                level = slot.levelRaw
            }
        }

        private struct InsertFact: Encodable {
            let index: Int
            let name: String
            let bypass: Bool?
        }

        /// Both views already showed the target alone before the write. This passive second look opens no menu and
        /// no plug-in window, so a send mode is compared by its other facts and a side chain not at all.
        func audit(_ checks: [Int], reading: (@Sendable (Int) -> String?)?) -> [String?] {
            checks.map(reading ?? value)
        }

        // For a cluster Logic exposes ordered knobs, not a knob-to-slot pairing.
        private struct SendFacts: Encodable {
            let slots: [SendFact]
            let groups: [[Int]]
            let levels: [[Double?]]
        }

        static func sendFacts(_ sample: AccessibilityChannel.SendEvidence) -> String? {
            let evidence = AuxBus.Strip.occupiedEvidence(sample.slots, knobs: sample.clusters)
            return encoded(SendFacts(slots: evidence.slots.map(SendFact.init), groups: evidence.clusters.map(\.ordinals),
                              levels: evidence.clusters.map(\.knobLevels)))
        }

        func value(_ i: Int) -> String? {
            let ax = runtime.ax
            func scalar(_ element: AXUIElement?) -> String? {
                guard let element, let value = AXHelpers.getValue(element, runtime: ax) else { return nil }
                if let number = value as? NSNumber, number.doubleValue.isFinite {
                    return String(number.doubleValue)
                }
                return value as? String
            }
            let source = field.headerControl ? rail?.headers : mixer?.strips
            guard let source, source.indices.contains(i) else { return nil }
            let row = source[i]
            switch field {
            case .stripName:
                return AXPluginInstanceIdentity.stripName(row, runtime: ax)
            case .volume, .master:
                return scalar(AXLogicProElements.findVolumeFader(in: row, runtime: ax, requireUnique: !field.headerControl))
            case .pan:
                return scalar(field.headerControl ? AXLogicProElements.findPanControlInHeader(row, runtime: ax)
                    : AXLogicProElements.findPanControl(in: row, runtime: ax, requireUnique: true))
            case .mute: return scalar(AXLogicProElements.findTrackMuteButton(trackIndex: i, runtime: runtime))
            case .solo: return scalar(AXLogicProElements.findTrackSoloButton(trackIndex: i, runtime: runtime))
            case .arm: return scalar(AXLogicProElements.trackArmControl(in: row, ax: ax))
            case .monitoring:
                guard case .found(let box) = AXLogicProElements.inputMonitoringControl(in: row, ax: ax) else { return nil }
                return scalar(box)
            case .automation:
                let modes = AXHelpers.getChildren(row, runtime: ax).compactMap { child -> String? in
                    guard AXHelpers.getRole(child, runtime: ax) == kAXGroupRole as String else { return nil }
                    return AccessibilityChannel.automationMode(named: AXHelpers.getDescription(child, runtime: ax))?.rawValue
                }
                return modes.count == 1 ? modes[0] : nil
            case .output:
                switch AXLogicProElements.outputSlotReading(in: row, runtime: ax) {
                case .unreadable: return nil
                case .noSlot: return "empty"
                case .destination(let label): return "destination:" + label
                }
            case .input:
                switch AXLogicProElements.inputSlotReading(in: row, runtime: ax) {
                case .unreadable: return nil
                case .noSlot: return "empty"
                case .source(let label): return "source:" + label
                }
            case .sends, .sendLevel, .sendBypass, .sendMode:
                guard let evidence = AccessibilityChannel.sendEvidence(of: row, runtime: ax),
                      evidence.isComplete else { return nil }
                return Self.sendFacts(evidence)
            case .aux, .inserts, .insertState:
                var complete = false
                guard let slots = AXLogicProElements.pluginSlots(in: row, runtime: ax, observingSlots: { rows in
                    complete = rows.allSatisfy { $0.readStatus == .empty || ($0.readStatus == .occupiedReadable &&
                        $0.name != nil && (field != .insertState || $0.isBypassed != nil)) }
                }), complete else { return nil }
                // The insert contract compares occupied slots by position and
                // name. Removal and bypass retain the full state comparison.
                return Self.encoded(slots.map {
                    InsertFact(index: $0.index, name: $0.name, bypass: field == .insertState ? $0.isBypassed : nil)
                })
            case .sideChain: return "not compared"
            }
        }
    }

    // An incomplete rail cannot authorize a key. A directed header press is safe
    // if the target is outside the selection or every other row is unselected.
    static func headerWriteAllowed(_ index: Int, runtime: AXLogicProElements.Runtime) -> Bool {
        guard let rail = TrackRailSession.fresh({ AXLogicProElements.getTrackHeaders(runtime: runtime) }),
              case .success(let rows) = AXHelpers.childrenResult(rail, runtime: runtime.ax),
              rows.indices.contains(index),
              rows.allSatisfy({ AXHelpers.getRole($0, runtime: runtime.ax) == kAXLayoutItemRole as String })
        else { return false }
        return AXValueExtractors.extractSelectedState(rows[index], runtime: runtime.ax) == false ||
            rows.indices.allSatisfy { $0 == index || AXValueExtractors.extractSelectedState(rows[$0], runtime: runtime.ax) == false }
    }

    static func withRegions(
        _ field: Field?, operation: String?, runtime: AXLogicProElements.Runtime,
        isolation: isolated (any Actor)? = #isolation, _ body: () async -> ChannelResult
    ) async -> ChannelResult {
        guard regions == nil else { return await body() }
        let sweep = field == .arm ? armSweep : nil
        let loan = sweep?.regions ?? RegionLoan()
        let watches = operation.map(AccessibilityChannel.ObservedRegions.watches) == true
        let initial = watches ? loan.observe(runtime) : nil
        // A requested Select or a topology change owns its new selection. Only
        // compensate an excursion that came back to the same retained headers.
        let conditional = operation == "track.select" || operation == "track.stack" || operation == "track.rename"
        let origin = conditional && AccessibilityChannel.textEditorFocusedRefusal(runtime: runtime) == nil
            ? Snapshot.Rail(runtime: runtime) : nil
        let result = await $selectRuntime.withValue(runtime) {
            await $regions.withValue(loan, operation: body)
        }
        guard sweep == nil else { return result }
        if loan.borrowed, !conditional || origin.map({ $0.current(runtime: runtime) == $0.selected }) == true {
            let extras = loan.finish()
            return extras.isEmpty ? result : AccessibilityChannel.mergingInventoryExtras(extras, into: result)
        }
        // An explicit Select that moved keeps its existing passive change report.
        guard operation != "track.select" || loan.borrowed,
              let initial, result.isSuccess, AccessibilityChannel.textEditorFocusedRefusal(runtime: runtime) == nil,
              let after = AccessibilityChannel.ObservedRegions(runtime: runtime) else { return result }
        return result.with(message: initial.reportingChange(to: after, in: result.message))
    }

    static func protect(
        _ field: Field, params: [String: String], runtime: AXLogicProElements.Runtime,
        binding: AXMixerStripBinding.Binding? = nil, reading: (@Sendable (Int) -> String?)? = nil, surface: Bool = false,
        operation: String? = nil,
        isolation: isolated (any Actor)? = #isolation, write: () async -> ChannelResult
    ) async -> ChannelResult {
        await withRegions(field, operation: operation, runtime: runtime, isolation: isolation) {
            await withSelectionLoan(enabled: surface && field.toggle && toggleRouter != nil, isolation: isolation) {
                await protectedWrite(field, params: params, runtime: runtime, binding: binding, reading: reading,
                                     surface: surface, operation: operation, isolation: isolation, write: write)
            }
        }
    }

    private static func protectedWrite(
        _ field: Field, params: [String: String], runtime: AXLogicProElements.Runtime,
        binding: AXMixerStripBinding.Binding?, reading: (@Sendable (Int) -> String?)?, surface: Bool,
        operation: String?, isolation: isolated (any Actor)?, write: () async -> ChannelResult
    ) async -> ChannelResult {
        let held = binding ?? AXMixerStripBinding.current
        let ordinal = (params["track"] ?? params["track_index"] ?? params["index"]).flatMap(Int.init)
        guard !AXHelpers.controlLookupStopped else { return AccessibilityChannel.trackLookupInterrupted(operation ?? "control") }
        if field.toggle, let ordinal, ordinal >= 0 {
            // Reading a header can commit a pending edit. Preserve the toggle's focus gate.
            if let refusal = AccessibilityChannel.toggleFocusRefusal(runtime: runtime) {
                return .error(HonestContract.encodeStateC(error: refusal.error, hint: refusal.hint, extras: refusal.extras))
            }
            let (button, label): (AXUIElement?, String) = switch field {
            case .mute: (AXLogicProElements.findTrackMuteButton(trackIndex: ordinal, runtime: runtime),
                         UIFlow.mute.canonical)
            case .solo: (AXLogicProElements.findTrackSoloButton(trackIndex: ordinal, runtime: runtime),
                         UIFlow.solo.canonical)
            default: (AXLogicProElements.findTrackArmButton(trackIndex: ordinal, runtime: runtime),
                      AXLocalePolicy.trackRecordButton.canonical)
            }
            let desired = (params["enabled"] ?? "true") == "true"
            if let button, AXValueExtractors.extractButtonState(button, runtime: runtime.ax) == desired {
                return .success(HonestContract.encodeStateA(extras: [
                    "track": ordinal, "button": label, "requested": desired, "observed": desired, "action": "no-op",
                    "verification_source": "ax_value", "write_attempted": false
                ]))
            }
        }
        // A person may be typing. Give the key a moment to come up; press nothing under it.
        if !runtime.modifiersDown().isEmpty, !ReadbackPoll.until(bound: 1_000_000, step: 20_000, confirm: false, check: { runtime.modifiersDown().isEmpty }) {
            return .error(HonestContract.encodeStateC(error: .unsupportedState,
                hint: "Shift, Control, Option or Command is held down, and Logic would apply the change to other tracks as well. "
                    + "Release the key and try again. If no key is held, press and release each of them once. Nothing was changed.",
                extras: ["operation": operation ?? "control", "write_attempted": false, "modifier_key_held": true, "safe_to_retry": true]))
        }
        // Move the slider writer's existing liveIndex read here. A detached Mixer
        // can retain a singleton while hidden, so prove the owner before using it.
        if !surface, !field.headerControl, let held {
            func outsideGroup() -> Bool {
                guard case .success(.elements(let children)) = AXHelpers.getAXUIElementArrayRead(
                    held.mixer, kAXSelectedChildrenAttribute as String, runtime: runtime.ax) else { return false }
                return children.count <= 1 || !children.contains { CFEqual($0, held.strip) }
            }
            if field == .volume || field == .pan {
                let live = runtime.stopping(when: { AXHelpers.walkStopped })
                if let index = AXHelpers.deadlineSearch({ held.currentIndex(runtime: live) }), outsideGroup() {
                    return await $checkedSlider.withValue((held, index)) { await write() }
                }
            } else if case .found(let owner) = AXMixerStripBinding.currentMixerLookup(in: held.window, runtime: runtime),
                      CFEqual(held.mixer, owner), outsideGroup() {
                return await write()
            }
        }
        let initial = field.headerControl ? Snapshot.Rail(runtime: runtime) : nil
        let needsIsolation = initial.map { rail in
            guard let ordinal, rail.selected.indices.contains(ordinal) else { return false }
            return rail.selected[ordinal] && rail.selected.filter { $0 }.count > 1
        } ?? false
        let needsMixer = !field.headerControl || field.toggle || needsIsolation
        let visible = needsMixer ? Mixer.read(runtime) : nil
        if field == .arm, let sweep = armSweep, sweep.ownsSelection, visible == nil || initial == nil {
            return sweep.refusal(index: ordinal ?? -1)
        }
        if field.toggle, visible == nil, let initial, !needsIsolation,
           let ordinal, initial.headers.indices.contains(ordinal) {
            // A hidden Mixer does not block the normal MCU / header / key chain.
            // Select collapses both views. With a visible but unreadable Mixer
            // the AX fallback can still use the directed header.
            if case .found(let window) = AXLogicProElements.arrangeWindowRead(runtime: runtime),
               case .found = AXMixerStripBinding.currentMixerLookup(in: window, runtime: runtime) {
                return await $headerOnly.withValue(true) {
                    await checked(field, params: params, ordinal: ordinal, runtime: runtime, held: held, reading: reading, surface: surface,
                                  rail: initial, mixer: nil, isolation: isolation, write: write)
                }
            }
            let source = Snapshot(runtime: runtime, rail: initial, mixer: nil, index: ordinal, field: field)
            return await $probe.withValue(Probe(source)) {
                await $covered.withValue(field) { await write() }
            }
        }
        if field.headerControl, initial == nil {
            // Let the native writer diagnose bad parameters and missing controls.
            // The final header gate still has to prove safety before any actuation.
            return await $headerOnly.withValue(true) {
                await $covered.withValue(field) {
                    await write()
                }
            }
        }
        if field.toggle, needsIsolation, visible == nil, toggleRouter != nil {
            // A hidden group can be collapsed through Select. Without a visible
            // Mixer we cannot prove that the two original groups were shared.
            return await checked(field, params: params, ordinal: ordinal, runtime: runtime, held: held, reading: reading, surface: surface,
                                 rail: initial, mixer: nil, isolation: isolation, write: write)
        }
        if !surface, !field.headerControl, visible == nil {
            // Without a project window there is no strip to protect; the command names what is missing itself.
            guard case .found = AXLogicProElements.arrangeWindowRead(runtime: runtime) else { return await write() }
        }
        if needsMixer, visible == nil,
           case .found(let window) = AXLogicProElements.arrangeWindowRead(runtime: runtime),
           case .notFound = AXMixerStripBinding.currentMixerLookup(in: window, runtime: runtime),
           !AXLogicProElements.dialogPresent(runtime: runtime) {
            if let refusal = AccessibilityChannel.textEditorFocusedRefusal(runtime: runtime) {
                return .error(HonestContract.encodeStateC(error: refusal.error, hint: refusal.hint, extras: refusal.extras))
            }
            guard await OperationTraceWriteBoundaryArm.commitIfArmed() else {
                return .error(HonestContract.encodeStateC(error: .cancelled, extras: ["write_attempted": false]))
            }
            return await AccessibilityChannel.trackMixerWrite(operation: operation ?? "control",
                runtime: runtime, controlLoan: true, isolation: isolation, unavailable: {
                    Snapshot(runtime: runtime, rail: initial ?? Snapshot.Rail(runtime: runtime), mixer: nil,
                             index: ordinal ?? -1, field: field).refusal("The Mixer could not be shown with readable strips.")
                }) {
                await checked(field, params: params, ordinal: ordinal, runtime: runtime, held: held, reading: reading, surface: surface,
                              rail: initial, mixer: Mixer.read(runtime), isolation: isolation, write: write)
            }
        }
        return await checked(field, params: params, ordinal: ordinal, runtime: runtime, held: held, reading: reading, surface: surface,
                             rail: initial, mixer: visible, isolation: isolation, write: write)
    }

    private static func checked(
        _ field: Field, params: [String: String], ordinal: Int?, runtime: AXLogicProElements.Runtime, held: AXMixerStripBinding.Binding?,
        reading: (@Sendable (Int) -> String?)?, surface: Bool, rail: Snapshot.Rail?, mixer: Mixer?,
        isolation: isolated (any Actor)?, write: () async -> ChannelResult
    ) async -> ChannelResult {
        let target: Int?
        if field == .master, let mixer {
            let matches = mixer.strips.indices.filter { AXLogicProElements.isMasterStrip(mixer.strips[$0], runtime: runtime.ax) }
            target = matches.count == 1 ? matches.first : nil
        } else if let held {
            target = held.currentIndex(runtime: runtime)
        } else if let mixer, let ordinal, [.output, .inserts, .insertState, .sideChain].contains(field) {
            // The plug-in and routing writers bind a track by name. All view can put
            // non-track strips between two tracks, so their ordinals can differ.
            target = AXPluginTrackBinding.requestedStrip(track: ordinal, mixer: mixer.owner, runtime: runtime)?.index
        } else { target = ordinal }
        guard let index = target, index >= 0 else {
            return .error(HonestContract.encodeStateC(error: .staleTargetReference,
                hint: "The target row could not be bound.", extras: ["write_attempted": false]))
        }
        // Only a group containing this strip can spread a write. In particular
        // do not read the rail, the peer controls or the names on ordinary calls.
        if !field.headerControl, let mixer, mixer.strips.indices.contains(index),
           mixer.selected.count <= 1 || !mixer.selected.contains(index) {
            if surface { return await $covered.withValue(field) { await write() } }
            return await write()
        }
        let rail = rail ?? Snapshot.Rail(runtime: runtime)
        let source = Snapshot(runtime: runtime, rail: rail, mixer: mixer, index: index, field: field)
        let population = field.headerControl ? rail?.headers : mixer?.strips
        let selectGroup = field.toggle && mixer == nil && !source.atRisk.isEmpty ? toggleRouter : nil
        guard !surface || headerOnly || selectGroup != nil || (rail != nil && mixer != nil),
              let population, population.indices.contains(index),
              held.map({ CFEqual($0.strip, population[index]) }) ?? true else {
            return source.refusal("The control's selection or target was unreadable. Nothing was changed.")
        }
        if field == .arm, let sweep = armSweep, mixer != nil, rail != nil {
            if sweep.ownsSelection || (source.tracks.count > 1 && source.tracks == mixer?.selected) {
                guard await OperationTraceWriteBoundaryArm.commitIfArmed(), sweep.prepare(source) else {
                    return sweep.refusal(index: index)
                }
            }
            // Do not let the keyboard rung try to restore the original group
            // through the inert rail setters between a disarm and the target arm.
            // Select still has to tell the sweep's region loan that it borrows the selection.
            return await $probe.withValue(sweep.ownsSelection || headerOnly ? nil : Probe(source)) {
                await $covered.withValue(.arm) {
                    await $directedToggle.withValue(sweep.ownsSelection) { await write() }
                }
            }
        }
        let checks = source.atRisk
        if checks.isEmpty {
            // The normal ladder owns its selection. Keep its original rail
            // for the keyboard guard and the MCU Select readback.
            let witness = (surface || field.toggle) && !headerOnly ? Probe(source) : nil
            return await $probe.withValue(witness) {
                await $covered.withValue(surface ? field : nil) {
                    await $directedToggle.withValue(field.toggle && headerOnly) { await write() }
                }
            }
        }
        guard AccessibilityChannel.textEditorFocusedRefusal(runtime: runtime) == nil,
              await OperationTraceWriteBoundaryArm.commitIfArmed() else {
            return source.refusal("The target could not be isolated. The control was not written.")
        }
        let rows = Snapshot.RowNames(source)
        let names = checks.map(source.name)
        let before = source.audit(checks, reading: reading)
        // A menu read may have changed focus or the live selection.
        guard !AXHelpers.controlLookupStopped, runtime.modifiersDown().isEmpty,
              AccessibilityChannel.textEditorFocusedRefusal(runtime: runtime) == nil else {
            return source.refusal("Focus or modifiers changed during the peer check. Nothing was written.")
        }
        if let selectGroup {
            regions?.capture(runtime)
            guard source.sameRows(checkSelection: true),
                  channelResultIsVerified(await selectGroup.route(operation: "track.select", params: ["index": String(index)])),
                  let rail, rail.current(runtime: runtime) == rail.headers.indices.map({ $0 == index }) else {
                return source.refusal("Select did not isolate the target. The control was not written.")
            }
        } else if !source.isolate() {
            return source.refusal("The target could not be isolated in both views. The control was not written.")
        }
        let witness = (surface || field.toggle) && !headerOnly ? Probe(source) : nil
        let result = await $probe.withValue(witness) {
            await $covered.withValue(surface ? field : nil) {
                await $pressedTrack.withValue(selectGroup == nil ? nil : index) {
                    await $directedToggle.withValue(field.toggle) { await write() }
                }
            }
        }
        let renewed = source.afterWrite(rows, newName: params["name"])
        let after = renewed?.audit(checks, reading: reading)
        var facts = decodedJSONObject(result.message) ?? [:]
        var moved: [String] = [], unread: [String] = []
        for i in checks.indices {
            guard let old = before[i], let new = after?[i],
                  field == .stripName || renewed?.name(checks[i]).utf8.elementsEqual(names[i].utf8) == true else {
                unread.append(names[i])
                continue
            }
            if !old.utf8.elementsEqual(new.utf8) { moved.append(names[i]) }
        }
        let probed = witness?.attempted == true
        if facts.isEmpty { facts["control_result"] = result.message }
        facts["selection_restored"] = renewed?.restore(probed: probed, original: source) ?? false
        if let end = renewed?.live() {
            facts["target_left_selected"] = end.rail == [index] && end.mixer == [index]
            facts["rail_selected_after"] = end.rail
            facts["mixer_selected_after"] = end.mixer
        }
        if renewed == nil { facts[field == .inserts ? "insert_rows_unproved" : "control_rows_unproved"] = true }
        if !moved.isEmpty || ((renewed == nil || !unread.isEmpty) && result.isSuccess && facts["write_attempted"] as? Bool != false) {
            facts["changed_peers"] = moved
            facts["unreadable_peers"] = unread
            facts["safe_to_retry"] = false
            for key in ["success", "verified", "state", "reason"] { facts.removeValue(forKey: key) }
            return .success(HonestContract.encodeStateB(
                reason: moved.isEmpty ? .readbackUnavailable : .readbackMismatch, extras: facts))
        }
        return result.with(message: HonestContract.jsonString(facts))
    }

    /// Aux operations acquire their source only inside WholeMixer's All view.
    /// Its loan owns restoration, including the return to the original filters.
    /// Reuse the native selection write and passive slot reader here. A fixed
    /// row census cannot span the insertion or deletion of a return strip.
    static func protectAux(
        in whole: AccessibilityChannel.WholeMixer, drawing: AuxBus.Drawing, source: Int,
        deleting: Int? = nil, runtime: AXLogicProElements.Runtime,
        write: (_ alone: (AXUIElement, AXUIElement) -> Bool) async -> ChannelResult
    ) async -> ChannelResult {
        guard AuxBus.execution?.claim != nil else { return await write { _, _ in true } }
        let rail = Snapshot.Rail(runtime: runtime)
        let mixer = Mixer.read(runtime)
        let start = Snapshot(runtime: runtime, rail: rail, mixer: mixer, index: source, field: .aux)
        func refuse() -> ChannelResult {
            AccessibilityChannel.mergingInventoryExtras(["aux_selection_refused": true],
                into: start.refusal("The Aux source could not be verified alone in the track list and Mixer. No routing menu was opened."))
        }
        guard whole.canRestoreSelection, let rail, let mixer, CFEqual(mixer.owner, whole.mixer),
              CFEqual(mixer.window, whole.window), drawing.elements.elementsEqual(mixer.strips, by: { CFEqual($0, $1) }),
              let name = drawing.routes[source].name,
              let track = rail.headers.firstIndex(where: {
                  (try? AXValueExtractors.extractTrackNameResult(from: $0, runtime: runtime.ax).get())?.utf8.elementsEqual(name.utf8) == true
              }), let binding = AXPluginTrackBinding.resolve(track: track, mixer: mixer.owner, runtime: runtime)
        else { return refuse() }
        let peers = mixer.selected.filter { $0 != source && $0 != deleting }
        let inserts = start.audit(peers, reading: nil)
        let expected = rail.headers.indices.map { $0 == track }
        func alone(_ strip: AXUIElement, _ owner: AXUIElement) -> Bool {
            runtime.modifiersDown().isEmpty && !AXHelpers.controlLookupStopped &&
                rail.current(on: rail.rail, runtime: runtime) == expected &&
                AccessibilityChannel.isSelectedOnly(strip, in: owner, runtime: runtime.ax)
        }
        guard runtime.modifiersDown().isEmpty, !AXHelpers.controlLookupStopped,
              AccessibilityChannel.textEditorFocusedRefusal(runtime: runtime) == nil,
              await OperationTraceWriteBoundaryArm.commitIfArmed(),
              start.isolate(association: binding, regions: whole.regions), alone(binding.strip, mixer.owner),
              drawing.held(in: whole, runtime: runtime.ax) else { return refuse() }
        let result = await write(alone)
        guard !peers.isEmpty, var facts = decodedJSONObject(result.message), facts["write_attempted"] as? Bool == true else {
            return result
        }

        // Drawing equality includes name, input, output, occupied sends and
        // level clusters, ignoring only Logic's newly padded empty send rows.
        let names = peers.map { drawing.routes[$0].name ?? "row \($0)" }
        var moved: [String] = [], unread = names
        if let end = Mixer.read(runtime), CFEqual(mixer.window, end.window), end.document == mixer.document,
           let next = AccessibilityChannel.auxDrawing(whole, runtime: runtime.ax),
           next.elements.elementsEqual(end.strips, by: { CFEqual($0, $1) }) {
            let delta = next.elements.count - drawing.elements.count
            let removed = delta == -1 ? deleting : nil
            let receivers = (facts["bus"] as? Int).map { AuxBus.receivers(of: $0, in: next.routes) } ?? []
            let added = delta == 1 && receivers.count == 1 ? receivers.first : nil
            if next.follows(drawing, inserted: added, deleted: removed) {
                let current = Snapshot(runtime: runtime, rail: rail, mixer: end, index: source, field: .aux)
                let prior = drawing.elements.indices.filter { $0 != removed }
                let now = next.elements.indices.filter { $0 != added }
                let mapped = Dictionary(uniqueKeysWithValues: zip(prior, now))
                unread = []
                for (offset, i) in peers.enumerated() {
                    guard let j = mapped[i] else { unread.append(names[offset]); continue }
                    if drawing.routes[i] != next.routes[j] { moved.append(names[offset]); continue }
                    guard let old = inserts[offset], let new = current.value(j) else { unread.append(names[offset]); continue }
                    if !old.utf8.elementsEqual(new.utf8) { moved.append(names[offset]) }
                }
            }
        }
        guard !moved.isEmpty || !unread.isEmpty else { return result }
        facts["changed_peers"] = moved
        facts["unreadable_peers"] = unread
        facts["safe_to_retry"] = false
        for key in ["success", "verified", "state", "reason"] { facts.removeValue(forKey: key) }
        return .success(HonestContract.encodeStateB(
            reason: moved.isEmpty ? .readbackUnavailable : .readbackMismatch, extras: facts))
    }
}
