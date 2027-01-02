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
    @TaskLocal static var pending: Pairing?
    @TaskLocal static var armTargets: [Int]?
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
    @TaskLocal static var selectingForRename = false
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
        if let pair = TrackRailSession.selection?.pairing { return pair.owns(index) }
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
        let linked = AXLogicProElements.exclusivelySelectedRow(runtime: runtime)?.index == index
        let mapped = AXLogicProElements.mixerTrackLayoutRefusal(mixer: mixer.owner, census: mixer.strips,
            runtime: runtime, requireUniqueMapping: true, allowAll: true, provenBySelection: linked) == nil ||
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
            guard atTarget || partial, !mixer.selected.isEmpty else { return false }
            // Keep the aligned fast path. An offset singleton must be
            // the original shared strip before it may be written back.
            func sharedInverse() -> Pairing? {
                guard tracks.count == 1, let row = tracks.first, mixer.selected.count == 1,
                      let pair = Pairing(runtime, row), pair.sharedPeers(row) != nil,
                      pair.labels.indices.filter({ pair.labels[$0] == pair.names[row] }) == mixer.selected,
                      pair.safe() != nil, let current = live(),
                      pair.start.rows == current.rail, pair.start.strips == current.mixer else { return nil }
                return pair
            }
            let offset = mixer.selected.count == 1 && mixer.selected != tracks
            if offset {
                guard let pair = sharedInverse(), pair.start.rows == now.rail, pair.start.strips == now.mixer else { return false }
            }
            if set(mixer.selected, expectingRail: tracks) { return true }
            if let inverse = sharedInverse(), inverse.start.strips == mixer.selected {
                return inverse.restoreSharedHeader(inverse.index)
            }
            if offset { return false }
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
                    // Out of view the group keeps an old text (#2076).
                    guard AXHelpers.getRole(child, runtime: ax) == kAXGroupRole as String,
                          let owner = mixer?.owner, AccessibilityChannel.isDrawn(child, in: owner, runtime: ax) else { return nil }
                    guard let mode = AccessibilityChannel.automationMode(named: AXHelpers.getDescription(child, runtime: ax)),
                          let on = AccessibilityChannel.isAutomationOn(child, runtime: ax) else { return nil }
                    return mode.rawValue + (on ? "" : ", off")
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
            let answer = extras.isEmpty ? result : AccessibilityChannel.mergingInventoryExtras(extras, into: result)
            if field?.toggle == true, decodedJSONObject(result.message)?["reason"] as? String != "selection_changed",
               let pair = TrackRailSession.selection?.pairing,
               extras["selection_restored"] == false || !pair.atHome {
                return AccessibilityChannel.mergingInventoryExtras(honestContractExtras(from: answer.message).merging(
                    ["edit_response": answer.message, "selection_restored": false]) { _, new in new }, into: pair.changed(true, restoring: true))
            }
            return answer
        }
        // An explicit Select that moved keeps its existing passive change report.
        guard operation != "track.select" || loan.borrowed,
              let initial, result.isSuccess, AccessibilityChannel.textEditorFocusedRefusal(runtime: runtime) == nil,
              let after = AccessibilityChannel.ObservedRegions(runtime: runtime) else { return result }
        return result.with(message: initial.reportingChange(to: after, in: result.message))
    }

    static func mixerReturnFailed(_ result: ChannelResult) -> ChannelResult {
        var facts: [String: Any] = ["mixer_restoration": "not_restored", "safe_to_retry": false]
        if let prior = decodedJSONObject(result.message) {
            if prior["state"] as? String == "C" {
                return result.with(message: HonestContract.jsonString(prior.merging(facts) { _, new in new }))
            }
            facts["operation_result"] = prior
            facts["write_attempted"] = prior["write_attempted"]
            facts["inverse"] = prior["inverse"]
        }
        facts["success"] = false
        return .success(HonestContract.encodeStateB(reason: .readbackUnavailable, extras: facts))
    }

    static func protect(
        _ field: Field, params: [String: String], runtime: AXLogicProElements.Runtime,
        binding: AXMixerStripBinding.Binding? = nil, reading: (@Sendable (Int) -> String?)? = nil, surface: Bool = false,
        operation: String? = nil,
        isolation: isolated (any Actor)? = #isolation, write: () async -> ChannelResult
    ) async -> ChannelResult {
        // Before the version, the regions or a header is read: a lookup ends an open name field.
        if field.toggle, !AXHelpers.controlLookupStopped,
           let index = (params["track"] ?? params["track_index"] ?? params["index"]).flatMap(Int.init), index >= 0,
           let refusal = AccessibilityChannel.toggleFocusRefusal(runtime: runtime) {
            return .error(HonestContract.encodeStateC(error: refusal.error, hint: refusal.hint, extras: refusal.extras))
        }
        let modern = field.toggle && runtime.usesMixerSelection
        if modern, TrackRailSession.selection == nil {
            return await TrackRailSession.$selection.withValue(TrackRailSession()) {
                await protect(field, params: params, runtime: runtime, binding: binding, reading: reading,
                              surface: surface, operation: operation, isolation: isolation, write: write)
            }
        }
        return await withSelectionLoan(enabled: modern, onFailure: mixerReturnFailed, isolation: isolation) {
            await withRegions(field, operation: operation, runtime: runtime, isolation: isolation) {
                await withSelectionLoan(enabled: surface && field.toggle && toggleRouter != nil, onFailure: mixerReturnFailed, isolation: isolation) {
                    await protectedWrite(field, params: params, runtime: runtime, binding: binding, reading: reading,
                                         surface: surface, operation: operation, isolation: isolation, write: write)
                }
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
            if button == nil, label == AXLocalePolicy.trackRecordButton.canonical,
               AXLogicProElements.findTrackMuteButton(trackIndex: ordinal, runtime: runtime) != nil {
                return AccessibilityChannel.noRecordButtonRefusal(index: ordinal)
            }
        }
        if field.toggle, runtime.usesMixerSelection { return await write() }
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

extension AXLogicProElements.Runtime {
    /// A process that does not read is not an older Logic: it takes the way that refuses what it cannot read.
    var usesMixerSelection: Bool {
        guard let pid = logicProPID() else { return true }
        return (observeHost(pid)?.logicMajor ?? 0) >= 13
    }
}

extension ControlSelection {
    /// `layout` is what the Mixer shows that keeps its strips from being matched to the tracks.
    static func unreadable(_ index: Int, layout: String? = nil) -> ChannelResult {
        var extras: [String: Any] = ["requested": index, "write_attempted": false]
        extras["mixer_refusal"] = layout
        let hint = layout == "mixer_type_filter_off"
            ? "A strip type is switched off in the Mixer, so its strips cannot be matched to the tracks. Switch every type on, then try again."
            : "Could not verify the complete track and Mixer selections."
        return .error(HonestContract.encodeStateC(error: .selectionNotExclusive, hint: hint, extras: extras))
    }

    // LB-172/194. Retain the headers, but identify a redrawn strip by position in
    // the same ordered census. A label nominates candidates, never an edit target.
    struct Pairing: @unchecked Sendable {
        let runtime: AXLogicProElements.Runtime
        let index: Int
        let rail: Snapshot.Rail
        let mixer: Mixer
        let names, labels: [String]
        struct State: Equatable { let rows, strips: [Int] }
        let start: State
        var expected: State
        // What is selected again afterwards. LB-200: after an Undo a track can be
        // selected while the Mixer shows none. Its strip is then found by its name;
        // nil when there was no selection, or when two strips carry the name.
        private let initialHome: State?
        var home: State? {
            // Undo may leave a stale Mixer group behind a sole Arrange selection.
            // Reapplying it would extend the selection to unrelated headers.
            if start.rows == [index], start.strips.count > 1, expected.rows == [index],
               expected.strips.count == 1 { return expected }
            return initialHome
        }

        static func labels(_ mixer: Mixer, _ runtime: AXLogicProElements.Runtime) -> [String] {
            AXMixerStripBinding.stripLabels(mixer.strips, runtime: runtime.ax)
        }

        // Retry absence only. A readable disagreement ends the read immediately.
        static func read<T>(within bound: UInt32 = 400_000, _ body: () -> T?) -> T? {
            var value: T?
            _ = ReadbackPoll.until(bound: bound, step: 10_000, confirm: false) {
                if AXHelpers.controlLookupStopped { return true }
                value = body()
                return value != nil
            }
            return value
        }

        // Keep the row even if its text field is temporarily absent. Retry only
        // missing fields, sharing one time budget across the entire rail.
        static func headerNames(_ rail: Snapshot.Rail, runtime: AXLogicProElements.Runtime,
                                within bound: UInt32, required: [String]? = nil) -> [String] {
            var values = Array(repeating: "", count: rail.headers.count)
            var missing = Array(rail.headers.indices)
            let _: Bool? = read(within: bound) {
                missing = missing.filter { i in
                    guard !AXHelpers.controlLookupStopped else { return true }
                    values[i] = AccessibilityChannel.nameBeforeRename(rail.headers[i], runtime: runtime) ?? ""
                    return values[i].isEmpty && required?[i] != ""
                }
                return missing.isEmpty ? true : nil
            }
            return values
        }

        private static func unread(_ what: String) {
            Log.info("track pairing: \(what)", subsystem: "ax")
        }

        init?(_ runtime: AXLogicProElements.Runtime, _ index: Int) {
            guard let rail = Self.read({ () -> Snapshot.Rail? in
                guard let rail = Snapshot.Rail(runtime: runtime), rail.headers.indices.contains(index) else { return nil }
                return rail
            }) else {
                let rail = Snapshot.Rail(runtime: runtime)
                Self.unread("track \(index): headers \(rail?.headers.count ?? -1), selected \(rail?.selected.filter { $0 }.count ?? -1)")
                return nil
            }
            guard let (mixer, labels) = Self.read({ () -> (Mixer, [String])? in
                guard let mixer = Mixer.read(runtime), mixer.document?.isEmpty == false else { return nil }
                let labels = Self.labels(mixer, runtime)
                return labels.count == mixer.strips.count ? (mixer, labels) : nil
            }) else {
                let mixer = Mixer.read(runtime)
                Self.unread("track \(index): strips \(mixer?.strips.count ?? -1), named \(mixer.map { Self.labels($0, runtime).count } ?? -1), " +
                    "selected \(mixer?.selected.count ?? -1), document \(mixer?.document?.isEmpty == false)")
                return nil
            }
            let names = Self.headerNames(rail, runtime: runtime, within: 400_000)
            guard !names[index].isEmpty else {
                Self.unread("track \(index): no readable name")
                return nil
            }
            self.runtime = runtime
            self.index = index
            self.rail = rail
            self.mixer = mixer
            self.names = names
            self.labels = labels
            start = State(rows: rail.selected.indices.filter { rail.selected[$0] }, strips: mixer.selected)
            expected = start
            let named = start.rows.compactMap { row -> Int? in
                let strips = labels.indices.filter { labels[$0] == names[row] }
                return strips.count == 1 && names.filter { $0 == names[row] }.count == 1 ? strips[0] : nil
            }
            initialHome = start.rows.isEmpty ? nil : !start.strips.isEmpty ? start
                : named.count == start.rows.count ? State(rows: start.rows, strips: named.sorted()) : nil
        }

        func sample(renamed: Bool = false) -> (State, Mixer)? {
            if let reading = Self.read({ sampleOnce(renamed: renamed) }) { return reading }
            let live = Mixer.read(runtime)
            Self.unread("track \(index), later: strips \(live?.strips.count ?? -1) of \(labels.count), " +
                "same Mixer \(live.map { CFEqual($0.owner, mixer.owner) && $0.document == mixer.document } ?? false), " +
                "selected \(live?.selected ?? []) and \(rail.current(runtime: runtime)?.filter { $0 }.count ?? -1) headers")
            return nil
        }

        private func sampleOnce(renamed: Bool, polling: Bool = false) -> (State, Mixer)? {
            guard let live = Mixer.read(runtime), CFEqual(live.window, mixer.window), live.document == mixer.document,
                  CFEqual(live.owner, mixer.owner), live.strips.count == labels.count,
                  let states = rail.current(on: polling ? AXLogicProElements.getTrackHeaders(runtime: runtime) : nil, runtime: runtime) else { return nil }
            if !live.strips.elementsEqual(mixer.strips, by: { CFEqual($0, $1) }) {
                guard AXMixerStripBinding.isRedraw(live.strips, of: mixer.strips, labels: labels,
                    renamed: renamed && expected.strips.count == 1 ? expected.strips[0] : nil,
                    runtime: runtime.ax) else { return nil }
            }
            return (State(rows: states.indices.filter { states[$0] }, strips: live.selected), live)
        }

        // A redraw, or the flags of our own last key, pass within moments. A
        // selection that a person made stays, so it still ends in a refusal.
        private func held(renamed: Bool = false) -> Mixer? {
            var found: Mixer?
            _ = ReadbackPoll.until(bound: 400_000, step: 10_000, confirm: false) {
                if AXHelpers.controlLookupStopped { return true }
                if let (state, live) = sampleOnce(renamed: renamed), state == expected, runtime.modifiersDown().isEmpty { found = live }
                return found != nil
            }
            if found == nil {
                Self.unread("track \(index): \(sampleOnce(renamed: renamed)?.0 as Any) in place of \(expected), " +
                    "modifiers \(runtime.modifiersDown().rawValue)")
            }
            return found
        }

        func owns(_ i: Int) -> Bool {
            index == i && expected.rows == [i] && expected.strips.count == 1 && held() != nil
        }

        func changed(_ attempted: Bool, restoring: Bool = false) -> ChannelResult {
            let live = AXHelpers.controlLookupStopped ? nil : sampleOnce(renamed: true)?.0
            let different = live.map { $0 != (restoring ? home ?? start : expected) } ?? false
            let reason: HonestContract.UncertainReason = different ? .selectionChanged : .readbackUnavailable
            let sole = live?.rows.count == 1 ? live?.rows.first : nil
            return .success(HonestContract.encodeStateB(reason: reason, extras: [
                "success": false, "requested": index, "selected": sole as Any? ?? NSNull(), "observed": sole as Any? ?? NSNull(),
                "selected_tracks": live?.rows as Any? ?? NSNull(), "selected_strips": live?.strips as Any? ?? NSNull(),
                "write_attempted": attempted, "selection_restored": false, "selection_error": reason.rawValue]))
        }

        func safe(_ renamed: Bool = false, entering: Bool = false) -> Mixer? {
            guard !AXHelpers.controlLookupStopped,
                  AccessibilityChannel.readLogicKeyboardFocus(runtime: runtime, allowEmptyProjectFocus: entering && runtime.usesMixerSelection).readsAsNoEditor,
                  let live = held(renamed: renamed) else { return nil }
            return live
        }

        // The selection that was there before the command, or as near as Logic can show it.
        var atHome: Bool {
            guard let home, let now = sample()?.0 else { return home == nil }
            // An empty Mixer may remain empty. A stale group must not come back.
            return now == home || (start.strips.isEmpty && now == start)
        }

        // The caller has checked safe() on the sole candidate strip. A
        // different strip or a third header ends custody immediately.
        private func directHeader(_ row: Int, renamed: Bool = false) -> State? {
            let header = rail.headers[row]
            if !AXHelpers.performAction(header, kAXPressAction, runtime: runtime.ax),
               sample(renamed: renamed)?.0 == expected {
                guard safe(renamed) != nil else { return nil }
                _ = AXHelpers.setAttribute(rail.rail, kAXSelectedChildrenAttribute, [header] as CFArray, runtime: runtime.ax)
            }
            var reading: State?
            let confirmed = ReadbackPoll.until(bound: 400_000, step: 10_000, confirm: false) {
                let previous = reading
                if AXHelpers.controlLookupStopped { reading = nil; return true }
                reading = sampleOnce(renamed: renamed, polling: true)?.0
                guard let state = reading else { return false }
                if state.strips != expected.strips || (state.rows != [row] && state.rows != expected.rows) { return true }
                return state.rows == [row] && previous == state
            }
            if reading == expected { return expected }
            guard confirmed, reading == State(rows: [row], strips: expected.strips) else { return nil }
            return reading
        }

        func restoreSharedHeader(_ row: Int, renamed: Bool = false) -> Bool {
            guard expected.rows.count == 1, let peer = expected.rows.first,
                  sharedPeers(row)?.contains(peer) == true,
                  expected.strips.count == 1, labels.indices.filter({ labels[$0] == names[row] }) == expected.strips,
                  safe(renamed) != nil, let end = directHeader(row, renamed: renamed),
                  end.rows == [row] else { return false }
            return sample(renamed: renamed)?.0 == end
        }

        func restore(renamed: Bool = false) -> Bool {
            if expected == start { return sample(renamed: renamed)?.0 == start }
            guard let home else { return true }
            if home != initialHome { return sample(renamed: renamed)?.0 == home }
            guard let live = safe(renamed) else { return false }
            let accepted = AXHelpers.setAttribute(live.owner, kAXSelectedChildrenAttribute,
                home.strips.map { live.strips[$0] } as CFArray, runtime: runtime.ax)
            var landed: State?
            _ = ReadbackPoll.until(bound: 600_000, step: 10_000, confirm: false) {
                if AXHelpers.controlLookupStopped { return true }
                landed = sampleOnce(renamed: renamed)?.0
                return landed == home
            }
            if landed == home { return true }
            guard accepted, let landed, landed.strips == home.strips, home.rows.count == 1,
                  let row = home.rows.first else { return false }
            var inverse = self
            inverse.expected = landed
            return inverse.restoreSharedHeader(row, renamed: renamed)
        }

        func select() -> ChannelResult {
            var pair = self
            var probes: [[String: Int]] = []
            var attempted = false
            func success() -> ChannelResult {
                guard pair.owns(index) else { return pair.changed(attempted) }
                TrackRailSession.selection?.pairing = pair
                return .success(HonestContract.encodeStateA(extras: ["requested": index, "selected": index,
                    "observed": index, "write_attempted": attempted, "strip_probes": probes]))
            }
            let candidates = labels.indices.filter { labels[$0] == names[index] }
            if let layout = AXLogicProElements.mixerTrackLayoutRefusal(mixer: mixer.owner, census: mixer.strips, runtime: runtime,
                    requireUniqueMapping: true, allowAll: true, selectionOnly: true) {
                return ControlSelection.unreadable(index, layout: layout)
            }
            if start.rows == [index], candidates.count == 1, start.strips == candidates { return success() }
            guard AXHelpers.isAttributeSettable(mixer.owner, kAXSelectedChildrenAttribute, runtime: runtime.ax) == true
            else { return ControlSelection.unreadable(index) }
            func move(_ i: Int) -> Bool {
                ControlSelection.regions?.capture(runtime)
                guard let live = pair.safe(entering: !attempted) else { return false }
                attempted = true
                _ = AXHelpers.setAttribute(live.owner, kAXSelectedChildrenAttribute, [live.strips[i]] as CFArray, runtime: runtime.ax)
                let old = pair.expected
                var reading: State?, foreign: State?, matched = false
                let began = ContinuousClock.now
                var foreignSince = began
                // A Mixer that has just opened can stay unreadable for longer than Logic
                // needs to answer a write. Only the absence of a reading is waited out.
                // On another Mac nothing had moved after 0.8 s, and moments later the track was selected (#1967, macOS 27.3.1).
                // A strip that was selected already owes no change, so there the short wait stays.
                _ = ReadbackPoll.until(bound: 2_400_000, step: 10_000, confirm: false) {
                    let prior = reading
                    if AXHelpers.controlLookupStopped { reading = nil; return true }
                    reading = sampleOnce(renamed: false, polling: true)?.0
                    guard let state = reading else { return false }
                    let newRow = state.rows.count == 1 && (names[state.rows[0]] == labels[i] ||
                        (candidates == [i] && !labels.contains(names[state.rows[0]]) && names.count > labels.count))
                    if (state.rows != old.rows && !newRow) || (state.strips != old.strips && state.strips != [i]) {
                        // Between two selections Logic can show neither. One that stays is a person's.
                        if foreign != state { (foreign, foreignSince) = (state, .now) }
                        return ContinuousClock.now - foreignSince >= .milliseconds(150)
                    }
                    foreign = nil
                    matched = newRow && state.strips == [i] && prior == state
                    let wait: Duration = old.strips == [i] ? .milliseconds(400) : state.strips == [i] ? .seconds(1) : .seconds(2)
                    return matched || ContinuousClock.now - began >= wait
                }
                guard foreign == nil, let state = reading, matched || (state.rows == old.rows &&
                    (state.strips == [i] || state.strips == old.strips)) else {
                    // On timeout compare the receipt with the requested pair, not
                    // the selection we deliberately left before the write.
                    if candidates.contains(i) { pair.expected = State(rows: [index], strips: [i]) }
                    return false
                }
                var probe = ["strip": i]
                if state.rows.count == 1 { probe["selected"] = state.rows[0] }
                probes.append(probe)
                pair.expected = state
                return true
            }
            var detoured = false
            func detour() -> Bool {
                guard !detoured, let other = labels.indices.first(where: {
                    !labels[$0].isEmpty && !candidates.contains($0) && names.contains(labels[$0])
                }) else { return true }
                detoured = true
                return move(other)
            }
            // LB-173/180. Undo can leave only the Mixer behind. A unique pair needs no detour.
            let direct = start.rows == [index] && candidates.count == 1 && names.filter { $0 == names[index] }.count == 1
            if start.rows == [index], !direct, !detour() { return changed(attempted) }
            for i in candidates {
                var previous = pair.expected.rows
                guard move(i) else { return pair.changed(attempted, restoring: pair.expected.rows != [index]) }
                if direct, pair.expected.rows == [index], pair.expected.strips == [i] { return success() }
                // LB-181. Undo can leave focus on an unselected target.
                if !detoured, previous == start.rows, pair.expected.rows == previous, pair.expected.strips == [i] {
                    guard detour() else { return changed(true) }
                    if detoured {
                        previous = pair.expected.rows
                        guard move(i) else { return pair.changed(attempted, restoring: pair.expected.rows != [index]) }
                    }
                }
                if previous != [index], pair.expected.rows == [index], pair.expected.strips == [i] { return success() }
            }
            let shared = sharedPeers(index) != nil || (pair.expected.rows.count == 1 &&
                !labels.contains(names[pair.expected.rows[0]]) && names[pair.expected.rows[0]] != names[index])
            if shared, pair.expected.rows != [index], pair.expected.strips.count == 1,
               candidates.contains(pair.expected.strips[0]) {
                ControlSelection.regions?.capture(runtime)
                guard pair.safe(entering: !attempted) != nil else { return changed(attempted) }
                attempted = true
                guard let state = pair.directHeader(index) else { return pair.changed(true) }
                if state.rows == [index] {
                    pair.expected = state
                    return success()
                }
            }
            guard pair.restore() else { return changed(true) }
            if candidates.count == 1, pair.expected == start, !shared {
                let selected: Any = start.rows.count == 1 ? start.rows[0] as Any : NSNull()
                return .success(HonestContract.encodeStateB(reason: .readbackMismatch, extras: [
                    "success": false, "requested": index, "selected": selected, "observed": selected,
                    "write_attempted": true, "strip_probes": probes, "selection_restored": true]))
            }
            return .error(HonestContract.encodeStateC(error: .selectionNotExclusive,
                hint: "No strip confirmed the requested header.", extras: ["requested": index, "strip_probes": probes,
                "selection_restored": true, "write_attempted": true,
                "mixer_refusal": shared ? "shared_channel_header_ignored" : "no_strip_selected_target"]))
        }
    }
}

extension ControlSelection.Pairing {
    struct Row: Equatable { let name: String; let flags: [Bool?] }

    // Missing controls are valid on folders. A control seen before the write
    // must still be readable afterwards, even if its row is being redrawn.
    func inventory(before: [Row]? = nil, initial: Bool = false, requiring slot: Int? = nil) -> [Row]? {
        let values = initial ? names : Self.headerNames(rail, runtime: runtime,
            within: before == nil ? 400_000 : 2_000_000, required: names)
        guard !values[index].isEmpty else { return nil }
        let rows: [Row]? = Self.read {
            var rows: [Row] = []
            for (i, header) in rail.headers.enumerated() {
                guard !AXHelpers.controlLookupStopped,
                      let flags = Self.flags(header, ax: runtime.ax),
                      !flags.indices.contains(where: { before?[i].flags[$0] != nil && flags[$0] == nil })
                else { return nil }
                if let slot, i == index, flags[slot] == nil { return nil }
                rows.append(Row(name: values[i], flags: flags))
            }
            return rows
        }
        guard let rows else {
            Self.unread("track \(index): the switches of a header")
            return nil
        }
        return held() == nil ? nil : rows
    }

    func reportUnreadNames(_ unread: [Int], result: ChannelResult) -> ChannelResult {
        guard !unread.isEmpty else { return result }
        let missing = unread.filter { !names[$0].isEmpty }
        if !missing.isEmpty, channelResultIsVerified(result) {
            return .success(HonestContract.encodeStateB(reason: .peersNotRead, extras: [
                "success": false, "write_attempted": true, "safe_to_retry": false,
                "unreadable_peers": missing, "name_not_read": unread, "edit_response": result.message]))
        }
        return AccessibilityChannel.mergingInventoryExtras(["name_not_read": unread], into: result)
    }

    static func flags(_ header: AXUIElement, ax: AXHelpers.Runtime) -> [Bool?]? {
        let controls = [AXLocalePolicy.trackMuteButton, AXLocalePolicy.trackSoloButton, AXLocalePolicy.trackRecordEnableCheckbox]
        var buttons: [AXUIElement] = []
        guard case .success(let boxes) = AXHelpers.censusDescendantResult(of: header, role: kAXCheckBoxRole,
                maxDepth: 4, runtime: ax, requiresCompleteTraversal: true, batchingRoleAndChildren: true,
                observingRole: { if $1 == kAXButtonRole as String { buttons.append($0) } }) else { return nil }
        var flags = [Bool?](repeating: nil, count: 3)
        for box in boxes.matches + buttons {
            let values = AXHelpers.getNonHelpAttributes(box, [kAXDescriptionAttribute as String, kAXValueAttribute as String], runtime: ax)
            if case .failure(let error) = values[0], error.isDefinitiveAbsence { continue }
            guard case .success(let raw) = values[0] else { return nil }
            let label = raw as? String
            guard let i = controls.firstIndex(where: { $0.matches(label, mode: .prefix) }) ??
                (AXLocalePolicy.trackRecordEnableRecording.matches(label, mode: .prefix) ? 2 : nil) else { continue }
            guard case .success(let value) = values[1] else { return nil }
            // LB-199. A mute from another track's solo or from a muted stack blinks
            // between -1 and 0. It is not the track's own mute, which stands at 1.
            let state: Bool
            if i < 2, (value as? NSNumber)?.doubleValue == -1 {
                state = false
            } else {
                guard let read = AXValueExtractors.buttonState(from: value) else { return nil }
                state = read
            }
            // LB-198. While Logic draws a row again it can list its controls several times.
            guard flags[i] == nil || flags[i] == state else { return nil }
            flags[i] = state
        }
        return flags
    }

    func sharedPeers(_ target: Int) -> [Int]? {
        guard !names[target].isEmpty else { return nil }
        let group = names.indices.filter { names[$0] == names[target] }
        return group.count > labels.filter({ $0 == names[target] }).count ? group.filter { $0 != target } : nil
    }

    func shared(_ peers: [Int], restored: Bool? = nil, target: Int? = nil) -> ChannelResult {
        if let target {
            return .error(HonestContract.encodeStateC(error: .selectionNotExclusive, hint: "The channel cannot be edited independently.",
                extras: ["track": target, "reason": "shared_channel", "peers": peers, "peer_names": peers.map { names[$0] }, "write_attempted": false]))
        }
        return .success(HonestContract.encodeStateB(reason: .sharedChannel, extras: [
            "success": false, "track": index, "changed_peers": peers, "peer_names": peers.map { names[$0] },
            "write_attempted": true, "state_restored": restored as Any? ?? NSNull(), "fallback_unsafe": true]))
    }

    // LB-197. Strip order is independent of header order. An ambiguous binding
    // or unreadable input leaves the decision to the post-write inventory.
    private func armedOnSameInput(_ rows: [Row]) -> [Int] {
        let armed = rows.indices.filter { $0 != index && rows[$0].flags[2] == true }
        func input(_ row: Int) -> String? {
            guard !names[row].isEmpty else { return nil }
            let matches = labels.indices.filter { labels[$0] == names[row] }
            guard matches.count == 1, names.filter({ $0 == names[row] }).count == 1,
                  case .source(let label) = AXLogicProElements.inputSlotReading(in: mixer.strips[matches[0]], runtime: runtime.ax),
                  !AXLocalePolicy.unassignedInputSlotLabel.matches(label, mode: .exact),
                  !AXLocalePolicy.InputMenu.isNoInput(label)
            else { return nil }
            return label
        }
        guard !armed.isEmpty, let source = input(index) else { return [] }
        return armed.filter { input($0) == source }
    }

    private func rearm(_ peers: [Int], channel: AccessibilityChannel.Runtime) -> ChannelResult? {
        defer { TrackRailSession.selection?.pairing = self }
        for peer in peers {
            guard owns(index), let candidate = Self(runtime, peer), candidate.start == expected,
                  candidate.names == names, candidate.labels == labels, candidate.sharedPeers(peer) == nil,
                  candidate.rail.headers.elementsEqual(rail.headers, by: { CFEqual($0, $1) }),
                  channelResultIsVerified(candidate.select()), let bound = TrackRailSession.selection?.pairing,
                  bound.owns(peer) else { break }
            let result = ControlSelection.$pressedTrack.withValue(peer) {
                channel.setTrackToggle(["index": String(peer), "enabled": "true"], AXLocalePolicy.trackRecordButton.canonical)
            }
            let armed = bound.inventory()?[peer].flags[2]
            let restored = bound.restore()
            if decodedJSONObject(result.message)?["recording_started"] as? Bool == true { return result }
            guard restored, armed != nil else { break }
        }
        return nil
    }

    func toggle(_ field: ControlSelection.Field, _ params: [String: String], _ channel: AccessibilityChannel.Runtime) async -> ChannelResult {
        for target in ControlSelection.armTargets ?? [index] {
            guard names.indices.contains(target) else { return ControlSelection.unreadable(target) }
            if let peers = sharedPeers(target) { return shared(peers, target: target) }
        }
        let slot = field == .mute ? 0 : field == .solo ? 1 : 2
        guard let initial = inventory(initial: true, requiring: slot), let original = initial[index].flags[slot],
              ControlSelection.armTargets?.allSatisfy({ initial[$0].flags[2] != nil }) != false
        else { return ControlSelection.unreadable(index) }
        let arming = field == .arm && ControlSelection.armTargets == nil && !original && (params["enabled"] ?? "true") == "true"
        if arming {
            let peers = armedOnSameInput(initial)
            if !peers.isEmpty {
                return .error(HonestContract.encodeStateC(error: .unsupportedState,
                    hint: "Logic records one track per input. Use arm_only, or turn the other one off first.",
                    extras: ["track": index, "reason": "input_already_armed", "peers": peers,
                             "peer_names": peers.map { names[$0] }, "write_attempted": false]))
            }
        }
        let selection = await ControlSelection.$pending.withValue(self) { await channel.selectTrack(["index": String(index)]) }
        guard channelResultIsVerified(selection) else { return selection }
        guard let pair = TrackRailSession.selection?.pairing else { return changed(true) }
        let label = [AXLocalePolicy.trackMuteButton, AXLocalePolicy.trackSoloButton, AXLocalePolicy.trackRecordButton][slot]
        func write(_ values: [String: String]) -> ChannelResult {
            ControlSelection.$pressedTrack.withValue(index) { channel.setTrackToggle(values, label.canonical) }
        }
        func edit() -> ChannelResult {
            guard pair.start == start, pair.owns(index) else { return pair.changed(false) }
            let result = write(params)
            let audit = pair.inventory(before: initial)
            if decodedJSONObject(result.message)?["recording_started"] as? Bool == true { return result }
            guard let after = audit else {
                if !channelResultIsVerified(result) { return result }
                guard pair.owns(index) else { return pair.changed(true) }
                return .success(HonestContract.encodeStateB(reason: .readbackUnavailable, extras: ["success": false, "write_attempted": true]))
            }
            let unread = initial.indices.filter { $0 != index && (names[$0].isEmpty || after[$0].name.isEmpty) }
            let peers = initial.indices.filter { i in
                i != index && (initial[i].flags != after[i].flags || (!unread.contains(i) && names[i] != after[i].name))
            }
            if !peers.isEmpty {
                if after[index].flags[slot] != initial[index].flags[slot], pair.owns(index) {
                    let undo = write(["index": String(index), "enabled": String(original)])
                    if arming, decodedJSONObject(undo.message)?["recording_started"] as? Bool == true { return undo }
                }
                if arming, peers.allSatisfy({ i in
                    (unread.contains(i) || initial[i].name == after[i].name) && initial[i].flags.prefix(2) == after[i].flags.prefix(2) &&
                        initial[i].flags[2] == true && after[i].flags[2] == false
                }) {
                    if pair.inventory()?[index] == initial[index],
                       let warning = pair.rearm(peers, channel: channel) { return warning }
                    let restored = pair.inventory() == initial
                    return .success(HonestContract.encodeStateB(reason: .inputAlreadyArmed, extras: [
                        "success": false, "track": index, "changed_peers": peers, "peer_names": peers.map { names[$0] },
                        "write_attempted": true, "state_restored": restored, "fallback_unsafe": true, "edit_response": result.message]))
                }
                return AccessibilityChannel.mergingInventoryExtras(["edit_response": result.message],
                    into: shared(peers, restored: pair.inventory() == initial))
            }
            guard after[index].flags[slot] == ((params["enabled"] ?? "true") == "true") || !channelResultIsVerified(result)
            else { return .success(HonestContract.encodeStateB(reason: .readbackMismatch, extras: ["success": false])) }
            return pair.reportUnreadNames(unread, result: result)
        }
        var result = edit()
        if decodedJSONObject(selection.message)?["frontmost_changed"] as? Bool == true {
            if channelResultIsVerified(result) {
                var facts = honestContractExtras(from: result.message)
                facts["frontmost_changed"] = true
                result = .success(HonestContract.encodeStateB(reason: .frontmostChanged, extras: facts))
            } else { result = AccessibilityChannel.mergingInventoryExtras(["frontmost_changed": true], into: result) }
        }
        if decodedJSONObject(result.message)?["reason"] as? String == "selection_changed" { return result }
        guard pair.restore() else {
            var evidence: [String: Any] = ["edit_response": result.message]
            if let failure = decodedJSONObject(result.message), failure["recording_started"] as? Bool == true {
                evidence["recording_started"] = true
                evidence["hint"] = failure["hint"]
            }
            return AccessibilityChannel.mergingInventoryExtras(evidence, into: pair.changed(true, restoring: true))
        }
        return AccessibilityChannel.mergingInventoryExtras(["selection_restored": pair.home != nil || pair.expected == pair.start], into: result)
    }
}
