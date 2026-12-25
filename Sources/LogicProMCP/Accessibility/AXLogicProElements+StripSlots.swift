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
        }

        let externalMIDI: Bool
        let children: [AXUIElement]
        let helps: [String?]
        let positions: [StripSlot]?

        init?(_ children: [AXUIElement], runtime: AXHelpers.Runtime, requireAllHelp: Bool = false) {
            self.children = children
            var texts: [String?] = []
            for child in children {
                // A failed read must never authorize inference from missing Help.
                guard case .success(let text) = slotDecidingString(child, kAXHelpAttribute, runtime: runtime)
                else { return nil }
                texts.append(text)
                // A single positive excludes positional inference. Leave later
                // reads to their callers (e.g. an unreadable successor slider
                // invalidates just its send, not every ordinal).
                if text != nil && !requireAllHelp { break }
            }
            helps = texts
            guard !children.isEmpty, texts.allSatisfy({ $0 == nil }) else {
                externalMIDI = false
                positions = nil
                return
            }
            var rows: [(role: String, label: String)] = []
            for child in children {
                guard case .success(let role) = slotDecidingString(child, kAXRoleAttribute, runtime: runtime),
                      case .success(let label) = slotDecidingString(child, kAXDescriptionAttribute, runtime: runtime)
                else { return nil }
                rows.append((role ?? "", label ?? ""))
            }
            // Controls outside a Mixer strip (including nested legacy layouts) have
            // no positional authority. Never promote an isolated description.
            guard rows.contains(where: { row in
                row.role == kAXPopUpButtonRole as String || Self.buttons.contains { $0.matches(row.label) }
                    || Anchor.knob.matches(row.label)
            }) else {
                externalMIDI = false
                positions = nil
                return
            }
            guard let kinds = Self.byPosition(rows, sendGroup: {
                assignedSendGroupShape(children[$0], runtime: runtime) == true
            }) else { return nil }
            externalMIDI = rows.last?.role == kAXSliderRole as String && Anchor.assign.matches(rows.last?.label)
            positions = kinds
        }

        func kind(_ element: AXUIElement, runtime: AXHelpers.Runtime) -> StripSlot? {
            if let index = children.firstIndex(where: { CFEqual($0, element) }), helps.indices.contains(index) {
                return positions?[index] ?? StripSlot.fromHelp(helps[index] ?? "")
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
            if routed, isRow(i, group) {
                i += 1
                guard isRow(i, button, Anchor.midi) else { return nil }
                result[i] = .midiEffect
                i += 1
            } else {
                guard isRow(i, button, Anchor.mode) else { return nil }
                i += 1
                if routed {
                    guard endpoint(i) else { return nil }
                    result[i] = .input
                } else if !isRow(i, button, Anchor.mastering) { return nil }
                i += 1
            }
            return i == end ? result : nil
        }
    }
}
