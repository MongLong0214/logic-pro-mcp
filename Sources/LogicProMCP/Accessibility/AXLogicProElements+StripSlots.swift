import ApplicationServices
import Foundation

extension AXLogicProElements {
    enum StripSlot: Equatable {
        case output, send, sendLevel, input, midiEffect, audioEffect, other

        static func fromHelp(_ text: String) -> Self {
            if AXLocalePolicy.outputSlotHelpKeyword.containsAny(in: text) { return .output }
            if AXLocalePolicy.inputSlotHelpKeyword.containsAny(in: text) { return .input }
            if AXLocalePolicy.sendSlotHelpKeyword.containsAny(in: text) { return .send }
            if AXLocalePolicy.sendLevelKnobHelpKeyword.containsAny(in: text) { return .sendLevel }
            if AXLocalePolicy.midiEffectSlotHelpKeyword.containsAny(in: text) { return .midiEffect }
            if AXLocalePolicy.audioPluginSlotLabel.containsAny(in: text) { return .audioEffect }
            return .other
        }
    }

    /// Only direct siblings have positional meaning. Keep the original checked Help
    /// walk for nested controls and for strips publishing even one Help string.
    struct StripSlots {
        // probe_slot_kinds.py resolves these same keys through ui-labels.json.
        enum Anchor {
            static let group = AXLocalePolicy.mixerGroupPopup
            static let send = AXLocalePolicy.mixerSendButton
            static let knob = AXLocalePolicy.mixerSendKnob
            static let audio = AXLocalePolicy.audioPluginSlotLabel
            static let midi = AXLocalePolicy.mixerMIDISlot
            static let bar = AXLocalePolicy.mixerInsertBar
            static let mode = AXLocalePolicy.mixerChannelModeControl
            static let eq = AXLocalePolicy.mixerEQButton
            static let mastering = AXLocalePolicy.mixerMasteringAssistant
            static let bounce = AXLocalePolicy.mixerBounceButton
            static let dim = AXLocalePolicy.masterStripDimButton
            static let assign = AXLocalePolicy.mixerAssignKnob
            // An empty instrument slot: Apple's word, or its short form (13.0.1: es `Inst`, de `Instrument`).
            // Not in `buttons`: a setting or output may carry this name.
            static let instrument = AXLocalePolicy.trackTypeInstrument
            static let instrumentShort = AXLocalePolicy.mixerTypeFilterInstrument
        }

        // A population may ask for specific slot evidence (including a Send knob)
        // without permission to probe arbitrary sliders for Quick Help.
        @TaskLocal static var readingScalarHelp = true

        enum HelpSample: Equatable {
            case notAsked
            case read(String?)
        }

        let externalMIDI: Bool
        let children: [AXUIElement]
        let helps: [HelpSample]
        let positions: [StripSlot]?

        init?(_ children: [AXUIElement], runtime: AXHelpers.Runtime, requireAllHelp: Bool = false) {
            self.children = children
            var texts: [HelpSample] = []
            for child in children {
                if !Self.readingScalarHelp {
                    // Only a slider's Help can move the focus, and no slot button is a slider.
                    // The buttons still have to answer: in a language without Help nothing else
                    // tells a Send from an output, and "no sends" would be a false report.
                    guard case .success(let role?) = slotDecidingString(child, kAXRoleAttribute, runtime: runtime)
                    else { return nil }
                    if role == kAXSliderRole as String {
                        texts.append(.notAsked)
                        continue
                    }
                }
                // A failed read must never authorize inference from missing Help.
                guard case .success(let text) = slotDecidingString(child, kAXHelpAttribute, runtime: runtime)
                else { return nil }
                texts.append(.read(text))
                // A single positive excludes positional inference. Leave later
                // reads to their callers (e.g. an unreadable successor slider
                // invalidates just its send, not every ordinal).
                if text != nil && !requireAllHelp { break }
            }
            helps = texts
            // `.notAsked` is only ever a slider here; every other control has said it has no Help.
            guard texts.count == children.count, texts.contains(.read(nil)),
                  texts.allSatisfy({ $0 == .read(nil) || $0 == .notAsked }) else {
                externalMIDI = false
                positions = nil
                return
            }
            var rows: [(role: String, label: String)] = []
            // LB-184: the Inspector moves Library indicators during rebuilds.
            // Keep the original offsets for group checks and the returned slot map.
            var offsets: [Int] = []
            for (offset, child) in children.enumerated() {
                guard case .success(let role) = slotDecidingString(child, kAXRoleAttribute, runtime: runtime),
                      case .success(let label) = slotDecidingString(child, kAXDescriptionAttribute, runtime: runtime)
                else { return nil }
                if role == kAXButtonRole as String, let label,
                   AXLocalePolicy.mixerLibraryIndicator.matches(String(label.prefix { $0 != "," })) { continue }
                offsets.append(offset)
                rows.append((role ?? "", label ?? ""))
            }
            // Controls outside a Mixer strip (including nested legacy layouts) have
            // no positional authority. Never promote an isolated description.
            guard rows.contains(where: { row in
                row.role == kAXPopUpButtonRole as String
                    || (row.role == kAXButtonRole as String && Self.buttons.contains { $0.matches(row.label) })
                    || (row.role == kAXSliderRole as String && Anchor.knob.matches(row.label))
            }) else {
                externalMIDI = false
                positions = nil
                return
            }
            guard let kinds = Self.byPosition(rows, sendGroup: {
                assignedSendGroupShape(children[offsets[$0]], runtime: runtime) == true
            }) else { return nil }
            externalMIDI = rows.last?.role == kAXSliderRole as String && Anchor.assign.matches(rows.last?.label)
            var mapped = Array(repeating: StripSlot.other, count: children.count)
            for (offset, kind) in zip(offsets, kinds) { mapped[offset] = kind }
            positions = mapped
        }

        func kind(_ element: AXUIElement, runtime: AXHelpers.Runtime) -> StripSlot? {
            if let index = children.firstIndex(where: { CFEqual($0, element) }), helps.indices.contains(index) {
                if let positions { return positions[index] }
                if case .read(let text) = helps[index] { return StripSlot.fromHelp(text ?? "") }
            }
            if positions != nil { return .other }
            guard case .success(let help) = slotDecidingString(element, kAXHelpAttribute, runtime: runtime)
            else { return nil }
            return StripSlot.fromHelp(help ?? "")
        }

        private static let buttons = [Anchor.send, Anchor.midi, Anchor.mode, Anchor.bar, Anchor.audio,
                                      Anchor.mastering, Anchor.eq, Anchor.assign, Anchor.bounce, Anchor.dim]

        // Logic 13.0 (7801), bottom to top. Consume the entire interval from
        // Group to EQ. Only the two routing endpoints have user-defined labels.
        private static func byPosition(_ rows: [(role: String, label: String)],
                                       sendGroup: (Int) -> Bool) -> [StripSlot]? {
            typealias P = AXLocalePolicy
            let button = kAXButtonRole as String, group = kAXGroupRole as String
            func isRow(_ i: Int, _ role: String, _ label: P.LabelSet? = nil) -> Bool {
                rows.indices.contains(i) && rows[i].role == role && (label?.matches(rows[i].label) ?? true)
            }
            let starts = rows.indices.filter { isRow($0, kAXPopUpButtonRole as String, Anchor.group) }
            guard starts.count == 1, let start = starts.first else { return nil }
            var result = Array(repeating: StripSlot.other, count: rows.count)
            var i = start + 1
            func hasAnchor(_ index: Int) -> Bool {
                isRow(index, button) && buttons.contains { $0.matches(rows[index].label) }
                    || isRow(index, kAXSliderRole as String, Anchor.knob)
                    || isRow(index, kAXSliderRole as String, Anchor.assign)
            }
            let bounce = rows.indices.filter { isRow($0, button, Anchor.bounce) }
            let dim = rows.indices.filter { isRow($0, button, Anchor.dim) }
            guard !(0..<start).contains(where: { hasAnchor($0) && !bounce.contains($0) && !dim.contains($0) })
            else { return nil }
            if i == rows.count {
                // A strip truncated at Group must not pass for the Master.
                guard rows.filter({ $0.role == kAXSliderRole as String }).count == 1,
                      dim.count == 1, bounce.isEmpty else { return nil }
                return result
            }
            guard dim.isEmpty else { return nil }
            // External MIDI has two Assign button/slider pairs and no routing interval.
            if isRow(i, button, Anchor.assign) {
                guard bounce.isEmpty, i + 4 == rows.count,
                      isRow(i + 1, kAXSliderRole as String, Anchor.assign),
                      isRow(i + 2, button, Anchor.assign),
                      isRow(i + 3, kAXSliderRole as String, Anchor.assign) else { return nil }
                return result
            }
            let eq = rows.indices.filter { isRow($0, button, Anchor.eq) }
            guard eq.count == 1, let end = eq.first, end > i,
                  !((end + 1)..<rows.count).contains(where: hasAnchor) else { return nil }
            // Beyond EQ only the optional meter and one user-named patch/setting
            // remain. An extra button here cannot pass for a moved indicator.
            let tail = end + 1 + (isRow(end + 1, button, P.mixerGainReductionMeterControl) ? 1 : 0)
            guard tail == rows.count || (tail + 1 == rows.count && isRow(tail, button)) else { return nil }
            let routed = !isRow(i, button, Anchor.audio)
            guard bounce.count == (routed ? 0 : 1), bounce.allSatisfy({ $0 < start }) else { return nil }
            func endpoint(_ index: Int) -> Bool {
                guard isRow(index, button), !rows[index].label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
                return !hasAnchor(index)
            }
            if routed {
                guard endpoint(i), isRow(i + 1, button, Anchor.send) else { return nil }
                result[i] = .output
                i += 1
                while isRow(i, button, Anchor.send) { result[i] = .send; i += 1 }
                let firstGroup = i
                while isRow(i, group) {
                    guard sendGroup(i) else { return nil }
                    i += 1
                }
                for _ in firstGroup..<i {
                    guard isRow(i, kAXSliderRole as String, Anchor.knob) else { return nil }
                    result[i] = .sendLevel
                    i += 1
                }
            }
            guard isRow(i, button, Anchor.audio) else { return nil }
            while isRow(i, button, Anchor.audio) { result[i] = .audioEffect; i += 1 }
            while isRow(i, button, Anchor.bar) {
                guard isRow(i + 1, group) else { return nil }
                i += 2
            }
            if isRow(i, button, Anchor.mode) {
                i += 1
                if routed {
                    guard endpoint(i) else { return nil }
                    result[i] = .input
                } else if !isRow(i, button, Anchor.mastering) { return nil }
                i += 1
            } else {
                // #2048: a software instrument's strip (13.0.1, probe_2048_strips.py). Its instrument slot is
                // a group without a bar; empty, a button known by its name only, because an input slot whose
                // channel mode is missing looks the same. The insert below an empty slot has no bar.
                guard routed else { return nil }
                func emptyInstrument(_ index: Int) -> Bool {
                    isRow(index, button, Anchor.instrument) || isRow(index, button, Anchor.instrumentShort)
                }
                if isRow(i, group), emptyInstrument(i + 1) { i += 1 }
                let drawn = isRow(i, group) || emptyInstrument(i)
                if drawn { i += 1 }
                if isRow(i, button, Anchor.midi) {
                    result[i] = .midiEffect
                    i += 1
                } else if !drawn {
                    // Neither row: as well an audio or Aux strip whose input is hidden, and "no input"
                    // would be a false report.
                    return nil
                }
            }
            return i == end ? result : nil
        }
    }
}
