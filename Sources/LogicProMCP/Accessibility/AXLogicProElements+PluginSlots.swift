import ApplicationServices
import Foundation


extension AXLogicProElements {
    /// The occupied inserts of `strip`, or nil when the strip's children did not read (#982) or
    /// its insert slots could not be classified. An empty list is a strip whose chain was read and
    /// holds nothing.
    ///
    /// The list comes from `audioPluginInsertSlots`, so `logic://mixer` and `get_inventory` number
    /// the same inserts the same way. It used to walk the children in AX order on its own, and so
    /// listed a software instrument's instrument slot as an insert.
    static func pluginSlots(
        in strip: AXUIElement,
        runtime: AXHelpers.Runtime = .production,
        observingSlots: ([PluginInsertSlot]) -> Void = { _ in }
    ) -> [PluginSlotState]? {
        guard let children = childrenIfRead(strip, runtime: runtime) else { return nil }
        let slots = audioPluginInsertSlots(children: children, runtime: runtime)
        observingSlots(slots)
        guard !slots.contains(where: { $0.readStatus == .unclassified }) else { return nil }
        return slots.compactMap { slot in
            guard slot.readStatus == .occupiedReadable, let name = slot.name else { return nil }
            return PluginSlotState(index: slot.index, name: name, isBypassed: slot.isBypassed ?? false)
        }
    }

    /// Read state of an insert slot, kept SEPARATE from `name` so an occupied
    /// slot whose name could not be read is never mistaken for an empty one
    /// (rev-4 D4). Raw values double as the public `get_inventory.read_status`
    /// strings ("empty"/"ok"/"unreadable"/"unclassified") per requirements R3.
    ///
    /// `unclassified` marks every slot of a strip whose inserts could not be told apart from its
    /// instrument slot or put in screen order. Such a slot is neither empty nor a write target, and
    /// it makes the inventory incomplete.
    enum SlotReadStatus: String, Sendable, Equatable {
        case empty
        case occupiedReadable = "ok"
        case occupiedUnreadable = "unreadable"
        case unclassified
    }

    struct PluginInsertSlot {
        /// PHYSICAL slot position. Preserved across unreadable occupied slots
        /// so an explicit `insert: N` always addresses the same physical slot
        /// (rev-4 D1 — drift fix).
        let index: Int
        let element: AXUIElement
        let name: String?
        let isBypassed: Bool?
        let readStatus: SlotReadStatus

        var occupied: Bool { readStatus != .empty }

        /// "Safe to write into" — true ONLY for a verified-empty slot. An
        /// occupied slot whose name is unreadable returns false so the legacy
        /// `insert_plugin` occupied-slot guard cannot silently overwrite it
        /// (rev-4 D4 / AC21). Do NOT reduce this back to `name == nil`.
        var isEmpty: Bool { readStatus == .empty }

        func numbered(_ index: Int, as status: SlotReadStatus? = nil) -> PluginInsertSlot {
            PluginInsertSlot(
                index: index, element: element, name: name, isBypassed: isBypassed,
                readStatus: status ?? readStatus
            )
        }
    }

    /// Enumerate a strip's audio-plugin insert slots WITHOUT dropping any slot.
    ///
    /// rev-4 D1: the previous implementation `continue`d past an occupied slot
    /// whose name was unreadable and renumbered with `slots.count`, so a
    /// physical insert 3 could be reported as insert 2. Now every recognised
    /// slot — empty, occupied-readable, occupied-unreadable — keeps its
    /// physical position; only non-slot children (fader / pan / sends / I/O)
    /// are skipped, which never shifts a slot index relative to other slots.
    ///
    /// Nil when the strip's children did not read (#982). That is not a strip with no inserts.
    static func audioPluginInsertSlots(
        in strip: AXUIElement,
        runtime: AXHelpers.Runtime = .production
    ) -> [PluginInsertSlot]? {
        childrenIfRead(strip, runtime: runtime).map { audioPluginInsertSlots(children: $0, runtime: runtime) }
    }

    /// The same enumeration over a strip's children the caller already read, so a caller that reads
    /// them with `childrenResult` can tell a failed read from a strip with no inserts (#972).
    static func audioPluginInsertSlots(
        children: [AXUIElement],
        runtime: AXHelpers.Runtime = .production
    ) -> [PluginInsertSlot] {
        var slots: [PluginInsertSlot] = []
        for (offset, child) in children.enumerated() {
            if isEmptyAudioPluginSlot(child, siblings: children, offset: offset, runtime: runtime) {
                slots.append(PluginInsertSlot(
                    index: slots.count,
                    element: child,
                    name: nil,
                    isBypassed: nil,
                    readStatus: .empty
                ))
            } else if isOccupiedPluginSlotElement(child, runtime: runtime) {
                // Slot position is confirmed by structure (bypass + open/menu
                // children); the name may still be unreadable.
                let name = pluginSlotDisplayName(child, runtime: runtime)
                slots.append(PluginInsertSlot(
                    index: slots.count,
                    element: child,
                    name: name,
                    isBypassed: pluginSlotBypassState(child, runtime: runtime),
                    readStatus: name == nil ? .occupiedUnreadable : .occupiedReadable
                ))
            }
            // else: not an insert slot — skip without consuming an index.
        }
        return screenOrderedInsertSlots(slots, children: children, runtime: runtime)
    }

    /// Logic Pro 13.0 (measured, ko): when every full-size Audio FX row is occupied, the strip keeps
    /// ONE further "Audio Plug-in" row clipped to 11 px directly below the last insert, and pressing
    /// it puts the plug-in into the next slot (read back at index `ordered.count`). `insert_plugin`
    /// uses it as that next slot; the inventory does not list it, because on Logic 12.x the same
    /// short button was measured to mount elsewhere. Only when no full-size empty row exists, it is
    /// the only short stub, and it lies below every recognised slot.
    static func trailingAppendStub(
        after ordered: [PluginInsertSlot],
        children: [AXUIElement],
        runtime: AXHelpers.Runtime
    ) -> PluginInsertSlot? {
        guard !ordered.isEmpty,
              !ordered.contains(where: { $0.readStatus == .unclassified || $0.isEmpty }) else { return nil }
        guard let classification = StripSlots(children, runtime: runtime) else { return nil }
        let stubs = children.enumerated().filter { offset, child in
            if let kinds = classification.positions, kinds[offset] != .audioEffect { return false }
            return isEmptyAudioPluginSlot(child, siblings: children, offset: offset, runtime: runtime, allowShortStub: true)
                && (AXHelpers.getSize(child, runtime: runtime).map { $0.height > 0 && $0.height < 12 } ?? false)
        }
        // The measured shape (Logic 13.0, build 7801): 11 px high, directly below the last row
        // (gap within 1 px), and the same left edge and width as that row.
        guard stubs.count == 1, let stub = stubs.first?.element,
              let stubFrame = elementFrame(stub, runtime: runtime),
              let lowest = ordered.compactMap({ elementFrame($0.element, runtime: runtime) }).max(by: { $0.minY < $1.minY }),
              abs(stubFrame.height - 11) <= 1,
              abs(stubFrame.minY - lowest.maxY) <= 1,
              abs(stubFrame.minX - lowest.minX) <= 2,
              abs(stubFrame.width - lowest.width) <= 2 else { return nil }
        return PluginInsertSlot(index: ordered.count, element: stub, name: nil, isBypassed: nil, readStatus: .empty)
    }

    /// Number the recognised slots from the top of the strip down, and take a software
    /// instrument's instrument slot out of them.
    ///
    /// Measured on Logic 12.3.1 (German) at a software-instrument strip holding Channel EQ,
    /// Compressor and ChromaVerb from the top: the strip lists its children bottom-up, ChromaVerb
    /// first, and the instrument slot after the inserts. Its instrument slot is an AXGroup with the
    /// same bypass/open/list children as an insert, so the enumeration above counts it as one. What
    /// tells them apart is where they sit: every insert has a 1 px button directly above it, the
    /// instrument slot has none, and it sits below the strip's MIDI effect slot and above every
    /// insert.
    ///
    /// #2048 (Logic 13.0.1, en and fr, measured by Scripts/livekit/probe_2048_strips.py): the Mixer's MIDI
    /// Effects row can be hidden, and the instrument slot can be empty. The instrument slot keeps its row
    /// either way: directly below the MIDI effect slot, or directly below the EQ display while that row is
    /// hidden, on a strip that shows neither an input slot nor a channel mode (an audio or Aux strip's row
    /// there). Loaded, it is a group without an insert bar; empty, a childless button (`Instrument`, Help
    /// "Instrument slot."), and then the top insert below it comes without an insert bar. The empty
    /// button publishes its own Help, so it is never taken for an empty insert either
    /// (`languageNeutralEmptySlotCandidate`). With the Input / Instrument row hidden the top audio row sits
    /// right below the MIDI effect slot; a plug-in there has its bar only if the hidden instrument slot is
    /// loaded. With the EQ row hidden too the topmost slot is looked at. What tells a plug-in without a bar
    /// from the instrument in all of these is the gap below it (`standsApart`).
    ///
    /// Anything that rule cannot account for makes every slot `unclassified`: a slot without a
    /// readable frame, two slots at the same height, two elements in the instrument row, a slot above
    /// the instrument slot, or, below a MIDI effect slot with nothing of an instrument slot under it, a
    /// plug-in without its insert bar. Screen order is not guessed from AX order, and an instrument slot
    /// is never offered as an insert.
    static func screenOrderedInsertSlots(
        _ found: [PluginInsertSlot],
        children: [AXUIElement],
        runtime: AXHelpers.Runtime
    ) -> [PluginInsertSlot] {
        guard !found.isEmpty else { return [] }
        let unclassified = found.enumerated().map { $0.element.numbered($0.offset, as: .unclassified) }
        guard let classification = StripSlots(children, runtime: runtime, requireAllHelp: true) else { return unclassified }
        // The legacy adjacency heuristic can admit an I/O, send or MIDI button.
        // Keep occupied groups for the existing instrument/separator frame proof.
        let found = found.filter { slot in
            guard slot.isEmpty, let kinds = classification.positions else { return true }
            return children.indices.contains { kinds[$0] == .audioEffect && CFEqual(children[$0], slot.element) }
        }
        let midiEffectSlot = midiEffectSlotFrame(classification, runtime: runtime)
        // One empty slot on a strip with no MIDI effect slot has one order; nothing needs a frame.
        // A lone plug-in may be the instrument, which its frame tells.
        if found.count == 1, case .absent = midiEffectSlot,
           found[0].isEmpty || elementFrame(found[0].element, runtime: runtime) == nil {
            return [found[0].numbered(0)]
        }

        var framed: [(slot: PluginInsertSlot, frame: CGRect)] = []
        for slot in found {
            guard let frame = elementFrame(slot.element, runtime: runtime) else { return unclassified }
            framed.append((slot, frame))
        }
        framed.sort { $0.frame.minY < $1.frame.minY }
        for (upper, lower) in zip(framed, framed.dropFirst()) where lower.frame.minY - upper.frame.minY < 1 {
            return unclassified
        }

        guard let column = framed.first?.frame else {
            if case .absent = midiEffectSlot { return [] }
            return unclassified
        }
        let separators = children.compactMap { insertSeparatorFrame($0, runtime: runtime) }
        func hasBar(_ frame: CGRect) -> Bool {
            separators.contains { separator in
                abs(separator.minX - frame.minX) <= 3 && abs(separator.width - frame.width) <= 3
                    && abs(separator.maxY - frame.minY) <= 1
            }
        }
        // The instrument row: directly below the MIDI effect slot, or below the EQ display while the
        // MIDI Effects row is hidden.
        let anchor: CGRect?
        switch midiEffectSlot {
        case .unreadable: return unclassified
        case .frame(let midiSlot): anchor = midiSlot
        case .absent: anchor = eqDisplayFrame(children, runtime: runtime)
        }
        var row: [(element: AXUIElement, frame: CGRect)] = []
        if let anchor {
            for child in children {
                guard let frame = elementFrame(child, runtime: runtime),
                      abs(frame.minX - column.minX) <= 3, abs(frame.width - column.width) <= 3,
                      frame.height >= 12, frame.height <= 24,
                      frame.minY >= anchor.maxY - 1, frame.minY - anchor.maxY <= 12 else { continue }
                row.append((child, frame))
            }
        }
        // The EQ row hidden too: only the topmost slot can be the instrument slot, and every insert below
        // a loaded one has its bar.
        if anchor == nil, let top = framed.first,
           framed.dropFirst().allSatisfy({ !$0.slot.occupied || hasBar($0.frame) }) {
            row = [(top.slot.element, top.frame)]
        }
        guard row.count <= 1 else { return unclassified }
        let index = row.first.flatMap { entry in framed.firstIndex { CFEqual($0.slot.element, entry.element) } }
        // Loaded, the instrument slot is a group without an insert bar; empty, a childless button that is no
        // insert (Logic 13.0.1 en: `Instrument`, Help "Instrument slot."). The top insert has no bar either
        // while the instrument slot is empty, drawn or hidden; there the gap below tells them apart.
        let bare = index.map { framed[$0].slot.occupied && !hasBar(framed[$0].frame) } ?? false
        var loaded = false
        if bare, let entry = row.first {
            guard let input = showsInputRow(classification, runtime: runtime) else { return unclassified }
            if !input {
                if let apart = standsApart(entry.frame, in: children, runtime: runtime) {
                    loaded = apart
                } else if anchor != nil || showsRouting(classification, runtime: runtime) {
                    return unclassified
                }
            }
        }
        let empty = row.first.map { entry in
            index == nil && (AXHelpers.getRole(entry.element, runtime: runtime) ?? "") == (kAXButtonRole as String)
                && AXHelpers.getChildren(entry.element, runtime: runtime).isEmpty
        } ?? false
        switch midiEffectSlot {
        case .unreadable:
            return unclassified
        case .absent:
            // Without the MIDI Effects row only a strip with neither an input slot nor a channel mode
            // has an instrument slot there; any other strip keeps every slot it has.
            guard let entry = row.first, loaded || empty else { break }
            guard let input = showsInputRow(classification, runtime: runtime) else { return unclassified }
            guard !input else { break }
            if loaded, let index { framed.remove(at: index) }
            guard framed.allSatisfy({ $0.frame.minY > entry.frame.minY }) else { return unclassified }
        case .frame:
            if loaded, let index {
                framed.remove(at: index)
            } else if !empty {
                // Nothing of an instrument slot right below the MIDI effect slot: the strip hides its
                // instrument row (measured 13.0.1 en: the top insert then sits there, with its bar if the
                // hidden slot is loaded), and any other plug-in is an insert only with its bar.
                guard framed.indices.allSatisfy({
                    !framed[$0].slot.occupied || hasBar(framed[$0].frame) || (bare && $0 == index)
                }) else { return unclassified }
            }
            if let entry = row.first {
                guard framed.allSatisfy({ $0.frame.minY >= entry.frame.minY }) else { return unclassified }
            }
        }
        return framed.enumerated().map { $0.element.slot.numbered($0.offset) }
    }

    /// Whether a plug-in group without an insert bar stands apart from the audio rows, as the instrument slot
    /// does: 6 pt above the next row or its bar, where an insert meets it (-1 pt; Logic 13.0.1 en, every row
    /// combination of probe_2048_strips.py). Nil when nothing is drawn below it or the gap is neither.
    private static func standsApart(_ frame: CGRect, in children: [AXUIElement], runtime: AXHelpers.Runtime) -> Bool? {
        let below = children.compactMap { elementFrame($0, runtime: runtime) }.filter {
            abs($0.minX - frame.minX) <= 3 && abs($0.width - frame.width) <= 3 && $0.minY > frame.midY
        }.map(\.minY).min()
        guard let gap = below.map({ $0 - frame.maxY }) else { return nil }
        if abs(gap) <= 2 { return false }
        return gap >= 5 && gap <= 12 ? true : nil
    }

    /// Whether the strip publishes an output or a send slot, so its rows are a channel strip's.
    private static func showsRouting(_ classification: StripSlots, runtime: AXHelpers.Runtime) -> Bool {
        classification.children.contains {
            let kind = classification.kind($0, runtime: runtime)
            return kind == .output || kind == .send
        }
    }

    /// Whether the strip shows an input slot or a channel mode, which an audio or Aux strip draws in
    /// the row where a software instrument's strip draws its instrument slot. Nil when a child did not read.
    private static func showsInputRow(_ classification: StripSlots, runtime: AXHelpers.Runtime) -> Bool? {
        for (index, child) in classification.children.enumerated() {
            if let positions = classification.positions {
                if positions[index] == .input { return true }
            } else if case .read(let help) = classification.helps[index], StripSlot.fromHelp(help ?? "") == .input {
                return true
            }
            guard case .success(let role) = slotDecidingString(child, kAXRoleAttribute, runtime: runtime) else { return nil }
            guard role == kAXButtonRole as String else { continue }
            guard case .success(let label) = slotDecidingString(child, kAXDescriptionAttribute, runtime: runtime)
            else { return nil }
            if let label, AXLocalePolicy.mixerChannelModeControl.matches(label, mode: .exactStrict) { return true }
        }
        return false
    }

    /// The frame of the strip's one EQ display button, or nil.
    private static func eqDisplayFrame(_ children: [AXUIElement], runtime: AXHelpers.Runtime) -> CGRect? {
        let frames = children.compactMap { child -> CGRect? in
            guard (AXHelpers.getRole(child, runtime: runtime) ?? "") == (kAXButtonRole as String),
                  AXLocalePolicy.mixerEQButton.matches(AXHelpers.getDescription(child, runtime: runtime) ?? "",
                                                       mode: .exactStrict) else { return nil }
            return elementFrame(child, runtime: runtime)
        }
        return frames.count == 1 ? frames[0] : nil
    }

    private enum MIDIEffectSlotReading {
        case absent
        case frame(CGRect)
        case unreadable
    }

    private static func midiEffectSlotFrame(
        _ classification: StripSlots,
        runtime: AXHelpers.Runtime
    ) -> MIDIEffectSlotReading {
        let slots = classification.children.indices.compactMap { index -> AXUIElement? in
            guard case .read = classification.helps[index] else { return nil }
            let child = classification.children[index]
            return classification.kind(child, runtime: runtime) == .midiEffect ? child : nil
        }
        guard !slots.isEmpty else { return .absent }
        guard slots.count == 1, let frame = elementFrame(slots[0], runtime: runtime) else { return .unreadable }
        return .frame(frame)
    }

    /// The frame of a 1 px button of the kind Logic draws directly above each insert, or nil.
    private static func insertSeparatorFrame(
        _ element: AXUIElement,
        runtime: AXHelpers.Runtime
    ) -> CGRect? {
        guard (AXHelpers.getRole(element, runtime: runtime) ?? "") == (kAXButtonRole as String),
              let frame = elementFrame(element, runtime: runtime),
              frame.height > 0, frame.height <= 2 else {
            return nil
        }
        return frame
    }

    static func elementFrame(_ element: AXUIElement, runtime: AXHelpers.Runtime) -> CGRect? {
        guard let position = AXHelpers.getPosition(element, runtime: runtime),
              let size = AXHelpers.getSize(element, runtime: runtime),
              position.x.isFinite, position.y.isFinite,
              size.width.isFinite, size.height.isFinite,
              size.width > 0, size.height > 0 else {
            return nil
        }
        let frame = CGRect(origin: position, size: size)
        guard frame.maxX.isFinite, frame.maxY.isFinite else { return nil }
        return frame
    }

    // internal (not private): called cross-file from the +Mixer extension (WS3 AC1 split).
    static func sliderText(
        _ slider: AXUIElement,
        runtime: AXHelpers.Runtime
    ) -> (text: String, isVolumeFader: Bool, isPanControl: Bool) {
        let text = elementSearchText(slider, runtime: runtime)
        let isSend = AXLocalePolicy.sliderSendHint.containsAny(in: text)
        let isZoom = AXLocalePolicy.sliderZoomHint.containsAny(in: text)
        let isVolume = !isSend && !isZoom && AXLocalePolicy.sliderVolumeHint.containsAny(in: text)
        let isPan = !isSend && !isZoom && AXLocalePolicy.sliderPanHint.containsAny(in: text)
        return (text, isVolume, isPan)
    }

    /// Structural predicate: is this element an OCCUPIED audio-plugin insert
    /// slot, regardless of whether its name can be read? An occupied slot is an
    /// AXGroup carrying both a bypass control and an editor-opening control. A
    /// bypass plus a list control alone also describes an assigned send (#291),
    /// so it cannot establish an insert. Split
    /// out of `occupiedPluginSlotName` (rev-4 D4) so the enumerator can mark a
    /// slot occupied-but-unreadable instead of dropping it.
    static func isOccupiedPluginSlotElement(
        _ element: AXUIElement,
        runtime: AXHelpers.Runtime
    ) -> Bool {
        guard (AXHelpers.getRole(element, runtime: runtime) ?? "") == (kAXGroupRole as String) else {
            return false
        }
        let children = AXHelpers.getChildren(element, runtime: runtime)
        let hasBypass = pluginChildrenContainControl(children, labels: AXLocalePolicy.pluginBypassControl, runtime: runtime)
        let hasOpen = pluginChildrenContainControl(children, labels: AXLocalePolicy.pluginSlotOpenControl, runtime: runtime)
        if hasBypass && hasOpen {
            return true
        }
        // Locale-neutral fallback: Logic's occupied insert row is a short group
        // containing one bypass checkbox plus two action buttons (open + list).
        // This avoids depending on localized child descriptions such as
        // "바이패스"/"열기"/"목록"; the automation row has only one button and
        // is therefore not promoted.
        return isLanguageNeutralOccupiedPluginSlotElement(element, runtime: runtime)
    }

    /// Extract a usable plugin display name from an occupied slot group, or nil
    /// if the description is missing or is an automation-mode label (not a
    /// plugin name). Returning nil means "occupied but unreadable".
    static func pluginSlotDisplayName(
        _ element: AXUIElement,
        runtime: AXHelpers.Runtime
    ) -> String? {
        guard let description = AXHelpers.getDescription(element, runtime: runtime)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
              !description.isEmpty else {
            return nil
        }
        let lower = description.lowercased()
        guard !isPluginSlotPlaceholderName(description),
              !AXLocalePolicy.pluginAutomationLabelExact.matches(lower, mode: .exactStrict),
              !AXLocalePolicy.pluginAutomationLabelSubstring.containsAny(in: lower) else {
            return nil
        }
        return description
    }

    /// Offscreen occupied rows can expose the slot control label, not a plugin
    /// name. Match the whole label only; a real plugin may contain these words.
    static func isPluginSlotPlaceholderName(_ name: String) -> Bool {
        AXLocalePolicy.audioPluginSlotLabel.matches(
            name.trimmingCharacters(in: .whitespacesAndNewlines), mode: .exactStrict
        )
    }

    /// Name of an occupied plugin slot, or nil if the element is not an
    /// occupied slot or its name is unreadable. Preserved as the composition of
    /// the structural predicate + name extractor so the wire-path `pluginSlots`
    /// enumerator keeps its exact prior behaviour (occupied-readable only).
    private static func occupiedPluginSlotName(
        _ element: AXUIElement,
        runtime: AXHelpers.Runtime
    ) -> String? {
        guard isOccupiedPluginSlotElement(element, runtime: runtime) else {
            return nil
        }
        return pluginSlotDisplayName(element, runtime: runtime)
    }

    private static func isEmptyAudioPluginSlot(
        _ element: AXUIElement,
        siblings: [AXUIElement],
        offset: Int,
        runtime: AXHelpers.Runtime,
        allowShortStub: Bool = false
    ) -> Bool {
        guard (AXHelpers.getRole(element, runtime: runtime) ?? "") == (kAXButtonRole as String) else {
            return false
        }
        // Logic Pro 12.2 exposes a short (~9 px) "Audio Plug-in" button at the
        // bottom of some strips. Live E2E showed that it is an add/append affordance
        // rather than an addressable insert row: clicking it mounts into a different
        // real slot. When AXSize is available, exclude these short stubs so
        // `insert:N` only names rows that can actually be targeted.
        if !allowShortStub, let size = AXHelpers.getSize(element, runtime: runtime),
           size.height > 0, size.height < 12 {
            return false
        }
        let metadata = elementSearchMetadata(element, runtime: runtime)
        let nonHelp = metadata.compactMap { $0 }.joined(separator: " ").lowercased()
        // Both existing exclusion paths are already decided by fresh metadata.
        // Adding Help cannot undo either positive containment observation.
        // Occupied groups are still classified separately by their structure.
        if AXLocalePolicy.sendOrIOControlLabel.containsAny(in: nonHelp),
           isKnownNonInsertButtonText(nonHelp) { return false }
        let text = (metadata + [AXHelpers.getHelp(element, runtime: runtime)])
            .compactMap { $0 }.joined(separator: " ").lowercased()
        let isAudioSlot = AXLocalePolicy.audioPluginSlotLabel.containsAny(in: text)
        let isSendOrIO = AXLocalePolicy.sendOrIOControlLabel.containsAny(in: text)
        if isAudioSlot && !isSendOrIO {
            return true
        }
        return isLanguageNeutralEmptyAudioPluginSlot(
            element, siblings: siblings, offset: offset, runtime: runtime
        )
    }

    private static func pluginSlotBypassState(
        _ element: AXUIElement,
        runtime: AXHelpers.Runtime
    ) -> Bool? {
        pluginSlotBypassControl(element, runtime: runtime)
            .flatMap { AXValueExtractors.extractButtonState($0, runtime: runtime) }
    }

    /// An occupied insert slot's own bypass toggle: the child labelled `pluginBypassControl`, or
    /// else the slot's child `AXCheckBox` (the language-neutral shape). `plugins.set_bypass_verified`
    /// presses this same element, so the read and the write locate one control the same way.
    static func pluginSlotBypassControl(
        _ element: AXUIElement,
        runtime: AXHelpers.Runtime
    ) -> AXUIElement? {
        let children = AXHelpers.getChildren(element, runtime: runtime)
        return children.first(where: { child in
            elementMatchesPluginControl(child, labels: AXLocalePolicy.pluginBypassControl, runtime: runtime)
        }) ?? children.first(where: { child in
            (AXHelpers.getRole(child, runtime: runtime) ?? "") == (kAXCheckBoxRole as String)
        })
    }

    private static func isLanguageNeutralOccupiedPluginSlotElement(
        _ element: AXUIElement,
        runtime: AXHelpers.Runtime
    ) -> Bool {
        guard pluginSlotFrame(element, runtime: runtime) != nil else { return false }
        let children = AXHelpers.getChildren(element, runtime: runtime)
        let hasCheckbox = children.contains {
            (AXHelpers.getRole($0, runtime: runtime) ?? "") == (kAXCheckBoxRole as String)
        }
        let buttonCount = children.filter {
            (AXHelpers.getRole($0, runtime: runtime) ?? "") == (kAXButtonRole as String)
        }.count
        return hasCheckbox && buttonCount >= 2
    }

    private static func isLanguageNeutralEmptyAudioPluginSlot(
        _ element: AXUIElement,
        siblings: [AXUIElement],
        offset: Int,
        runtime: AXHelpers.Runtime
    ) -> Bool {
        guard languageNeutralEmptySlotCandidate(element, runtime: runtime),
              let frame = pluginSlotFrame(element, runtime: runtime) else {
            return false
        }

        var clusterCount = 1
        var cursor = offset - 1
        var lastFrame = frame
        while cursor >= 0,
              let other = pluginSlotFrame(siblings[cursor], runtime: runtime),
              languageNeutralEmptySlotCandidate(siblings[cursor], runtime: runtime),
              pluginSlotFramesAlign(frame, other),
              pluginSlotFramesAreAdjacent(lastFrame, other) {
            clusterCount += 1
            lastFrame = other
            cursor -= 1
        }
        cursor = offset + 1
        lastFrame = frame
        while cursor < siblings.count,
              let other = pluginSlotFrame(siblings[cursor], runtime: runtime),
              languageNeutralEmptySlotCandidate(siblings[cursor], runtime: runtime),
              pluginSlotFramesAlign(frame, other),
              pluginSlotFramesAreAdjacent(lastFrame, other) {
            clusterCount += 1
            lastFrame = other
            cursor += 1
        }
        if clusterCount >= 3 {
            return true
        }

        for neighborOffset in [offset - 1, offset + 1] where siblings.indices.contains(neighborOffset) {
            let neighbor = siblings[neighborOffset]
            guard isLanguageNeutralOccupiedPluginSlotElement(neighbor, runtime: runtime),
                  let neighborFrame = pluginSlotFrame(neighbor, runtime: runtime),
                  pluginSlotFramesAlign(frame, neighborFrame),
                  pluginSlotFramesAreAdjacent(frame, neighborFrame) else {
                continue
            }
            return true
        }
        return false
    }

    private static func languageNeutralEmptySlotCandidate(
        _ element: AXUIElement,
        runtime: AXHelpers.Runtime
    ) -> Bool {
        guard (AXHelpers.getRole(element, runtime: runtime) ?? "") == (kAXButtonRole as String),
              pluginSlotFrame(element, runtime: runtime) != nil else {
            return false
        }
        let subrole: String? = AXHelpers.getAttribute(
            element, kAXSubroleAttribute as String, runtime: runtime
        )
        guard subrole != (kAXSwitchSubrole as String) else { return false }
        guard AXHelpers.getChildren(element, runtime: runtime).isEmpty else { return false }
        // #2048: a button that publishes its own Help is what that Help says. An empty insert's Help names
        // it an Audio Effect slot, which `isEmptyAudioPluginSlot` accepts before this fallback; any other
        // Help (French "Slot d’instrument", an empty instrument slot beside the inserts) is no insert.
        let help = AXHelpers.getHelp(element, runtime: runtime)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard help.isEmpty else { return false }
        return !isKnownNonInsertButtonText(elementSearchText(element, runtime: runtime))
    }

    private static func pluginSlotFrame(
        _ element: AXUIElement,
        runtime: AXHelpers.Runtime
    ) -> CGRect? {
        guard let position = AXHelpers.getPosition(element, runtime: runtime),
              let size = AXHelpers.getSize(element, runtime: runtime),
              size.width >= 44,
              size.height >= 12,
              size.height <= 24 else {
            return nil
        }
        return CGRect(origin: position, size: size)
    }

    private static func pluginSlotFramesAlign(_ lhs: CGRect, _ rhs: CGRect) -> Bool {
        abs(lhs.minX - rhs.minX) <= 3
            && abs(lhs.width - rhs.width) <= 3
            && abs(lhs.height - rhs.height) <= 6
    }

    private static func pluginSlotFramesAreAdjacent(_ lhs: CGRect, _ rhs: CGRect) -> Bool {
        abs(lhs.minY - rhs.minY) <= max(lhs.height, rhs.height) + 6
    }

    private static func isKnownNonInsertButtonText(_ text: String) -> Bool {
        AXLocalePolicy.nonInsertButtonText.containsAny(in: text)
            || AXLocalePolicy.trackMuteButton.containsAny(in: text)
            || AXLocalePolicy.trackSoloButton.containsAny(in: text)
            || [.input, .output, .send, .midiEffect].contains(StripSlot.fromHelp(text))
    }

    // internal (not private): called cross-file from the core AXLogicProElements
    // window classifiers and the +Mixer extension (WS3 AC1 split).
    static func elementSearchText(
        _ element: AXUIElement,
        runtime: AXHelpers.Runtime
    ) -> String {
        (elementSearchMetadata(element, runtime: runtime) + [AXHelpers.getHelp(element, runtime: runtime)])
            .compactMap { $0 }.joined(separator: " ").lowercased()
    }

    private static func pluginChildrenContainControl(
        _ children: [AXUIElement], labels: AXLocalePolicy.LabelSet, runtime: AXHelpers.Runtime
    ) -> Bool {
        // A positive sibling sample settles this existential predicate without
        // focus-moving Help on an earlier unrelated control. These samples are
        // fresh for this predicate only; unresolved cases keep the original
        // separately guarded per-control fallback, including its failure seam.
        if children.contains(where: { child in
            labels.containsAny(in: elementSearchMetadata(child, runtime: runtime)
                .compactMap { $0 }.joined(separator: " ").lowercased())
        }) { return true }
        return children.contains { elementMatchesPluginControl($0, labels: labels, runtime: runtime) }
    }

    private static func elementMatchesPluginControl(
        _ element: AXUIElement, labels: AXLocalePolicy.LabelSet, runtime: AXHelpers.Runtime
    ) -> Bool {
        let metadata = elementSearchMetadata(element, runtime: runtime)
        let nonHelp = metadata.compactMap { $0 }.joined(separator: " ").lowercased()
        // These existing predicates only ask for positive containment. Appending
        // Help cannot undo a label already present in this fresh sample. Absence
        // still requires the original separately guarded Help read; do not use
        // this shortcut for exclusion predicates or MIDI/instrument absence.
        if labels.containsAny(in: nonHelp) { return true }
        let text = (metadata + [AXHelpers.getHelp(element, runtime: runtime)])
            .compactMap { $0 }.joined(separator: " ").lowercased()
        return labels.containsAny(in: text)
    }

    private static func elementSearchMetadata(
        _ element: AXUIElement,
        runtime: AXHelpers.Runtime
    ) -> [String?] {
        if runtime.attributeValuesResult != nil {
            // One fresh semantic sample, not another classifier's metadata.
            // Help remains separate and last, under its original full guardian.
            let attributes = [kAXIdentifierAttribute, kAXDescriptionAttribute, kAXTitleAttribute] as [String]
            return AXHelpers.getNonHelpAttributes(element, attributes, runtime: runtime).map { reading -> String? in
                guard case .success(.some(let value)) = reading else { return nil }
                return value as? String
            }
        }
        // Existing runtimes (including failure-noting wrappers) retain their
        // original individual-read seams and ordering.
        return [
            AXHelpers.getIdentifier(element, runtime: runtime),
            AXHelpers.getDescription(element, runtime: runtime),
            AXHelpers.getTitle(element, runtime: runtime)
        ]
    }

    // MARK: - Plugin Windows (verified parameter write — T5)

    enum PluginWindowMatch {
        case none
        case unique(AXUIElement)
        case ambiguous
        /// A required candidate-window observation failed. This is not an
        /// empty census: another editor may exist behind the unreadable AX
        /// boundary, so choosing a visible candidate would be unsound.
        case unreadable(AXHelpers.AXStatusError)
        /// A candidate has the requested track and parameter control, but its
        /// direct static-text header does not prove the requested plug-in.
        /// `observedNames` is empty when those children exposed no readable
        /// values, which is deliberately not accepted as identity evidence.
        case pluginIdentityMismatch(observedNames: [String])
    }

    /// Resolve the display name of the track header at `index` (0-based), or nil
    /// when the header is absent / unnamed. The verified parameter write matches
    /// the open plugin window by this name (T0 evidence: a stock-effect plugin
    /// window's AX title is the TRACK name, not the plugin name).
    static func trackName(at index: Int, runtime: Runtime = .production) -> String? {
        guard let header = findTrackHeader(at: index, runtime: runtime) else { return nil }
        let track = AXValueExtractors.extractTrackState(from: header, index: index, runtime: runtime.ax)
        guard !AXHelpers.walkStopped, track.liveIdentityBacked else { return nil }
        guard !track.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return track.name
    }

    static func trackNames(runtime: Runtime = .production) -> [Int: String]? {
        let headers = allTrackHeaders(runtime: runtime)
        guard !headers.isEmpty else { return nil }
        var names: [Int: String] = [:]
        for (index, header) in headers.enumerated() {
            guard !AXHelpers.walkStopped else { return nil }
            guard case .success(.some(let name)) = AXValueExtractors.extractTrackNameResult(
                from: header, runtime: runtime.ax
            ) else { return nil }
            names[index] = name
        }
        return AXHelpers.walkStopped ? nil : names
    }

    /// Indices of the Arrange track headers Logic marks selected (AX read, no focus or click).
    /// nil when any header's selection cannot be read.
    static func selectedTrackIndices(runtime: Runtime = .production) -> [Int]? {
        let headers = allTrackHeaders(runtime: runtime)
        guard !headers.isEmpty else { return nil }
        var selected: [Int] = []
        for (index, header) in headers.enumerated() {
            guard case .success(.some(let isSelected)) = AXHelpers.getAttributeResult(header,
                    kAXSelectedAttribute as String, runtime: runtime.ax) as Result<Bool?, AXHelpers.AXStatusError>
            else { return nil }
            if isSelected { selected.append(index) }
        }
        return selected
    }

    /// A host-normalized title cannot authorize an editor. It can still
    /// conceal a competing instance, even when a sibling has the exact title.
    private static func hasEditorTitleAlias(
        _ candidates: [PluginEditorWindowCandidate], trackName: String
    ) -> Bool {
        let trimmed = trackName.trimmingCharacters(in: .whitespacesAndNewlines)
        return candidates.contains {
            !$0.title.utf8.elementsEqual(trackName.utf8)
                && $0.title.trimmingCharacters(in: .whitespacesAndNewlines) == trimmed
        }
    }

    /// Find an OPEN plug-in editor whose title equals `trackName` and whose
    /// direct `AXStaticText` children contain a plug-in name for `pluginID`
    /// through the verified catalog's observed-name aliases. A slider
    /// description can corroborate that binding or, when explicitly required,
    /// additionally constrain it.
    ///
    /// Measured stock identities resolve through `VerifiedPluginCatalog`.
    /// `matchingObservedPluginName` is narrower: a caller that already owns an
    /// occupied target reference may require the exact display identity stored
    /// in that reference. It does not add the name to the verified catalog or
    /// grant any write capability.
    static func pluginWindowMatch(
        forTrackName trackName: String,
        matchingPluginID pluginID: String,
        matchingObservedPluginName: String? = nil,
        matchingSliderDescription axDescription: String?,
        requiringMatchingSlider: Bool = true,
        observingWindows: (([AXUIElement]) -> Void)? = nil,
        runtime: Runtime = .production
    ) -> PluginWindowMatch {
        var match: AXUIElement?
        var mismatchedObservedNames: [String] = []
        var foundMismatchedCandidate = false
        let candidates: [PluginEditorWindowCandidate]
        switch pluginEditorWindowCandidates(runtime: runtime, observingWindows: observingWindows) {
        case let .success(observed):
            candidates = observed
        case let .failure(error):
            return .unreadable(error)
        }
        for candidate in candidates {
            guard candidate.title.utf8.elementsEqual(trackName.utf8) else { continue }
            let headerEvidence: PluginWindowHeaderStaticTextEvidence
            switch pluginWindowHeaderStaticTextValues(in: candidate, runtime: runtime.ax) {
            case let .success(observed):
                headerEvidence = observed
            case let .failure(error):
                return .unreadable(error)
            }
            let observedNames = headerEvidence.values
            let headerMatchesPlugin = pluginWindowHeaderNames(
                observedNames,
                containPluginID: pluginID,
                matchingObservedPluginName: matchingObservedPluginName,
                excludingTrackName: candidate.title,
                callerTrackName: trackName
            )
            if !headerMatchesPlugin, let error = headerEvidence.firstReadFailure {
                return .unreadable(error)
            }
            let sliderWitness: Result<PluginSliderMatch, AXHelpers.AXStatusError>? = axDescription.map {
                pluginWindowSliderMatchResult(
                    in: candidate.element,
                    axDescription: $0,
                    runtime: runtime.ax
                )
            }
            guard headerMatchesPlugin else {
                // A header-only binding has no parameter precondition: the
                // requested track title plus catalog-resolved header identity
                // are sufficient to refuse a same-track wrong editor. For the
                // legacy slider path, retain the narrower diagnostic rule.
                if !requiringMatchingSlider {
                    foundMismatchedCandidate = true
                    mismatchedObservedNames.append(contentsOf: observedNames)
                    continue
                }
                switch sliderWitness {
                case .some(.success(.ambiguous)):
                    return .ambiguous
                case .some(.success(.unique)):
                    foundMismatchedCandidate = true
                    mismatchedObservedNames.append(contentsOf: observedNames)
                    continue
                case .some(.success(.none)), nil:
                    continue
                case let .some(.failure(error)):
                    return .unreadable(error)
                }
            }
            // Header identity always selects the candidate. A slider witness
            // is mandatory only for the native-editor parameter path; Controls
            // view deliberately removes descriptions from its sliders.
            if requiringMatchingSlider {
                switch sliderWitness {
                case .some(.success(.none)), nil:
                    continue
                case .some(.success(.ambiguous)):
                    return .ambiguous
                case .some(.success(.unique)):
                    break
                case let .some(.failure(error)):
                    return .unreadable(error)
                }
            }
            guard match == nil else { return .ambiguous }
            match = candidate.element
        }
        // Absence can authorize a slot toggle. An alias on its own must
        // therefore refuse acquisition just like an alias beside a match.
        guard !hasEditorTitleAlias(candidates, trackName: trackName) else { return .ambiguous }
        if let match { return .unique(match) }
        if foundMismatchedCandidate {
            return .pluginIdentityMismatch(observedNames: Array(Set(mismatchedObservedNames)).sorted())
        }
        return .none
    }

    /// Return every OPEN plug-in editor whose title identifies `trackName` and
    /// whose direct static-text header maps to `pluginID`. This deliberately
    /// does not require a parameter control: duplicate-insert acquisition uses
    /// it to prove which editor the slot's open control created *before* the
    /// parameter-specific slider match runs.
    ///
    /// The same direct-header rule as `pluginWindowMatch` is retained here; a
    /// window title, descendant text, or geometry is not evidence of plug-in
    /// identity. The direct static-text value equal to the window title is the
    /// track name and is explicitly not a plug-in-name candidate.
    static func matchingPluginEditorWindows(
        forTrackName trackName: String,
        matchingPluginID pluginID: String,
        matchingObservedPluginName: String? = nil,
        requireUnambiguousCensus: Bool = false,
        observingWindows: (([AXUIElement]) -> Void)? = nil,
        runtime: Runtime = .production
    ) -> Result<[AXUIElement], AXHelpers.AXStatusError> {
        let candidates: [PluginEditorWindowCandidate]
        switch pluginEditorWindowCandidates(runtime: runtime, observingWindows: observingWindows) {
        case let .success(observed):
            candidates = observed
        case let .failure(error):
            return .failure(error)
        }
        var matches: [AXUIElement] = []
        for candidate in candidates where candidate.title.utf8.elementsEqual(trackName.utf8) {
            let headerEvidence: PluginWindowHeaderStaticTextEvidence
            switch pluginWindowHeaderStaticTextValues(in: candidate, runtime: runtime.ax) {
            case let .success(observed):
                headerEvidence = observed
            case let .failure(error):
                return .failure(error)
            }
            let observedNames = headerEvidence.values
            if pluginWindowHeaderNames(
                observedNames,
                containPluginID: pluginID,
                matchingObservedPluginName: matchingObservedPluginName,
                excludingTrackName: candidate.title,
                callerTrackName: trackName
            ) {
                matches.append(candidate.element)
            } else if let error = headerEvidence.firstReadFailure {
                return .failure(error)
            }
        }
        // A pre-press census must also refuse an alias on its own. An
        // empty exact-match list does not prove that no sibling is open.
        if (requireUnambiguousCensus || !matches.isEmpty),
           hasEditorTitleAlias(candidates, trackName: trackName) {
            return .failure(.malformedAttribute)
        }
        return .success(matches)
    }

    /// Currently recognized plug-in editors. This filtered list cannot prove
    /// a handle was absent before an action.
    static func pluginEditorWindows(
        runtime: Runtime = .production
    ) -> Result<[AXUIElement], AXHelpers.AXStatusError> {
        pluginEditorWindowCandidates(runtime: runtime).map { $0.map(\.element) }
    }

    /// Whether the exact AX window element remains in the application's
    /// observed window list. `nil` means the list itself could not be read, so
    /// a caller must not claim that a close was observed.
    static func pluginEditorWindowIsOpen(
        _ window: AXUIElement,
        runtime: Runtime = .production
    ) -> Bool? {
        guard let app = appRoot(runtime: runtime),
              let windows: [AXUIElement] = AXHelpers.getAttribute(
                  app, kAXWindowsAttribute, runtime: runtime.ax
              ) else {
            return nil
        }
        return windows.contains { CFEqual($0, window) }
    }

    private static func pluginWindowHeaderNames(
        _ observedNames: [String],
        containPluginID pluginID: String,
        matchingObservedPluginName: String?,
        excludingTrackName title: String,
        callerTrackName target: String
    ) -> Bool {
        let expectedObservedName = matchingObservedPluginName?.trimmingCharacters(
            in: .whitespacesAndNewlines
        )
        return observedNames.contains { observedName in
            // Logic exposes the track name in both AXTitle and a direct static
            // text child. A track called "Compressor" must not authenticate a
            // Noise Gate window as Compressor merely because both have a
            // Threshold slider. Keep both values here: the caller-resolved
            // track name is a second defense if Logic normalizes AXTitle.
            // Header text is trimmed by its reader. Exclude even a normalized
            // spelling of the track here. Only raw titles can authorize reuse.
            guard observedName != title.trimmingCharacters(in: .whitespacesAndNewlines),
                  observedName != target.trimmingCharacters(in: .whitespacesAndNewlines) else { return false }
            if let expectedObservedName {
                return observedName.utf8.elementsEqual(expectedObservedName.utf8)
            }
            return VerifiedPluginCatalog.pluginID(forObservedName: observedName) == pluginID
        }
    }

    private struct PluginEditorWindowCandidate {
        let element: AXUIElement
        let title: String
        let directChildren: [(element: AXUIElement, role: String?)]
    }

    /// Enumerate only windows whose plugin-editor classification was fully
    /// observed. `noValue` and `attributeUnsupported` are observations that an
    /// optional AX field is absent, so they classify as no windows / no
    /// children / no matching field. Any other failed status is returned to
    /// the caller: a choice cannot safely discard an editor whose
    /// classification could not be completed.
    private static func pluginEditorWindowCandidates(
        runtime: Runtime, observingWindows: (([AXUIElement]) -> Void)? = nil
    ) -> Result<[PluginEditorWindowCandidate], AXHelpers.AXStatusError> {
        guard let app = appRoot(runtime: runtime) else { return .success([]) }
        let windows: [AXUIElement]
        switch AXHelpers.getAXUIElementArrayRead(
            app,
            kAXWindowsAttribute as String,
            runtime: runtime.ax
        ) {
        case let .success(.elements(observed)):
            windows = observed
        case .success(.absent):
            // The AX attribute answered absent, which is an observed empty
            // census rather than a failed enumeration.
            windows = []
        case .success(.malformed):
            return .failure(.malformedAttribute)
        case let .failure(error) where error.isDefinitiveAbsence:
            // `AXWindows` is absent when there are no windows to enumerate;
            // that is an observed empty census, not an unreadable one.
            windows = []
        case let .failure(error):
            return .failure(error)
        }

        // A previously visible handle never becomes new just because its
        // close button, bypass or title becomes readable for the first time.
        observingWindows?(windows)
        var candidates: [PluginEditorWindowCandidate] = []
        for window in windows {
            let subrole: String?
            switch AXHelpers.getAttributeResult(
                window,
                kAXSubroleAttribute as String,
                runtime: runtime.ax
            ) as Result<String?, AXHelpers.AXStatusError> {
            case let .success(observed):
                subrole = observed
            case let .failure(error) where error.isDefinitiveAbsence:
                subrole = nil
            case let .failure(error):
                return .failure(error)
            }
            guard subrole == (kAXDialogSubrole as String) else { continue }

            let closeButton: AXUIElement?
            switch AXHelpers.getAttributeResult(
                window,
                kAXCloseButtonAttribute as String,
                runtime: runtime.ax
            ) as Result<AXUIElement?, AXHelpers.AXStatusError> {
            case let .success(observed):
                closeButton = observed
            case let .failure(error) where error.isDefinitiveAbsence:
                closeButton = nil
            case let .failure(error):
                return .failure(error)
            }
            guard closeButton != nil else { continue }

            let children: [AXUIElement]
            switch AXHelpers.childrenResult(window, runtime: runtime.ax) {
            case let .success(observed):
                children = observed
            case let .failure(error) where error.isDefinitiveAbsence:
                children = []
            case let .failure(error):
                return .failure(error)
            }
            var directChildren: [(element: AXUIElement, role: String?)] = []
            for child in children {
                let role: String?
                switch AXHelpers.getAttributeResult(
                    child,
                    kAXRoleAttribute as String,
                    runtime: runtime.ax
                ) as Result<String?, AXHelpers.AXStatusError> {
                case let .success(observed):
                    role = observed
                case let .failure(error) where error.isDefinitiveAbsence:
                    role = nil
                case let .failure(error):
                    return .failure(error)
                }
                directChildren.append((child, role))
            }
            var hasBypass = false
            var firstBypassLabelReadFailure: AXHelpers.AXStatusError?
            for child in directChildren where child.role == (kAXCheckBoxRole as String)
                || child.role == (kAXButtonRole as String) {
                switch hasExactLabelResult(
                    child.element,
                    matching: AXLocalePolicy.pluginEditorBypassControl,
                    runtime: runtime.ax
                ) {
                case let .success(matches):
                    hasBypass = hasBypass || matches
                case let .failure(error):
                    firstBypassLabelReadFailure = firstBypassLabelReadFailure ?? error
                }
            }
            if !hasBypass, let firstBypassLabelReadFailure {
                return .failure(firstBypassLabelReadFailure)
            }
            guard hasBypass else { continue }

            let role: String?
            switch AXHelpers.getAttributeResult(
                window,
                kAXRoleAttribute as String,
                runtime: runtime.ax
            ) as Result<String?, AXHelpers.AXStatusError> {
            case let .success(observed):
                role = observed
            case let .failure(error) where error.isDefinitiveAbsence:
                role = nil
            case let .failure(error):
                return .failure(error)
            }
            guard role == (kAXWindowRole as String) else { continue }

            let title: String?
            switch AXHelpers.getAttributeResult(
                window,
                kAXTitleAttribute as String,
                runtime: runtime.ax
            ) as Result<String?, AXHelpers.AXStatusError> {
            case let .success(observed):
                title = observed
            case let .failure(error) where error.isDefinitiveAbsence:
                title = nil
            case let .failure(error):
                return .failure(error)
            }
            candidates.append(PluginEditorWindowCandidate(
                element: window,
                title: title ?? "",
                directChildren: directChildren
            ))
        }
        return .success(candidates)
    }

    /// Status-preserving exact-label matcher used only while a window is being
    /// classified for an imminent selection. An absent label field is a normal
    /// non-match; a failed read is never silently converted to one.
    private static func hasExactLabelResult(
        _ element: AXUIElement,
        matching labelSet: AXLocalePolicy.LabelSet,
        runtime: AXHelpers.Runtime
    ) -> Result<Bool, AXHelpers.AXStatusError> {
        var firstReadFailure: AXHelpers.AXStatusError?
        for attribute in [
            kAXIdentifierAttribute as String,
            kAXDescriptionAttribute as String,
            kAXTitleAttribute as String,
            kAXHelpAttribute as String,
        ] {
            let value: String?
            switch AXHelpers.getAttributeResult(
                element,
                attribute,
                runtime: runtime
            ) as Result<String?, AXHelpers.AXStatusError> {
            case let .success(observed):
                value = observed
            case let .failure(error) where error.isDefinitiveAbsence:
                value = nil
            case let .failure(error):
                firstReadFailure = firstReadFailure ?? error
                continue
            }
            if labelSet.matches(value, mode: .exactStrict) {
                return .success(true)
            }
        }
        if let firstReadFailure {
            return .failure(firstReadFailure)
        }
        return .success(false)
    }

    private struct PluginWindowHeaderStaticTextEvidence {
        let values: [String]
        let firstReadFailure: AXHelpers.AXStatusError?
    }

    /// Return direct static-text values without falling back to a title,
    /// descendant, or fixed child index. An absent AXValue is no header name.
    /// A readable matching name is positive evidence even when another direct
    /// static text cannot be read; without a matching name, that failure leaves
    /// the header identity unknown.
    private static func pluginWindowHeaderStaticTextValues(
        in candidate: PluginEditorWindowCandidate,
        runtime: AXHelpers.Runtime
    ) -> Result<PluginWindowHeaderStaticTextEvidence, AXHelpers.AXStatusError> {
        var values: [String] = []
        var firstReadFailure: AXHelpers.AXStatusError?
        for child in candidate.directChildren where child.role == (kAXStaticTextRole as String) {
            let value: String?
            switch AXHelpers.getAttributeResult(
                child.element,
                kAXValueAttribute as String,
                runtime: runtime
            ) as Result<String?, AXHelpers.AXStatusError> {
            case let .success(observed):
                value = observed
            case let .failure(error) where error.isDefinitiveAbsence:
                value = nil
            case let .failure(error):
                firstReadFailure = firstReadFailure ?? error
                continue
            }
            if let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines),
               !trimmed.isEmpty {
                values.append(trimmed)
            }
        }
        return .success(PluginWindowHeaderStaticTextEvidence(
            values: values,
            firstReadFailure: firstReadFailure
        ))
    }

    /// Find the parameter `AXSlider` inside a plugin window by its
    /// `AXDescription` (T0 evidence: the ONLY stable identifier — `AXIdentifier`
    /// is an unstable NSView id, and unnamed params share the locale word for
    /// "slider"). Matches against the window's slider descendants; the match is
    /// case-insensitive on the trimmed description.
    enum PluginWindowSliderResolution {
        case none
        case unique(AXUIElement)
        case ambiguous
        /// No slider description matched, and at least one other slider's
        /// description could not be read. This is unknown, not absence.
        case unreadable(AXHelpers.AXStatusError)
    }

    static func pluginWindowSliderResolution(
        in window: AXUIElement,
        axDescription: String,
        runtime: AXHelpers.Runtime = .production
    ) -> PluginWindowSliderResolution {
        switch pluginWindowSliderMatchResult(
            in: window,
            axDescription: axDescription,
            runtime: runtime
        ) {
        case .success(.none):
            return .none
        case let .success(.unique(slider)):
            return .unique(slider)
        case .success(.ambiguous):
            return .ambiguous
        case let .failure(error):
            return .unreadable(error)
        }
    }

    static func pluginWindowSlider(
        in window: AXUIElement,
        axDescription: String,
        runtime: AXHelpers.Runtime = .production
    ) -> AXUIElement? {
        if case let .unique(slider) = pluginWindowSliderResolution(
            in: window,
            axDescription: axDescription,
            runtime: runtime
        ) {
            return slider
        }
        return nil
    }

    private enum PluginSliderMatch {
        case none
        case unique(AXUIElement)
        case ambiguous
    }

    // Editor classification and control selection must see the same scope.
    // A branch extending beyond the bound cannot prove uniqueness.
    static func pluginEditorCensus(
        in window: AXUIElement, role: String, runtime: AXHelpers.Runtime
    ) -> Result<AXHelpers.Census, AXHelpers.AXStatusError> {
        AXHelpers.censusDescendantResult(
            of: window, role: role, maxDepth: 13, runtime: runtime,
            requiresCompleteTraversal: true
        )
    }

    /// A native knob may expose its noninteractive inner graphic as another
    /// AXSlider. Only the matched control's own passive leaf is accounted for.
    /// An unreadable sibling or a leaf with its own value remains a competitor.
    private static func isPassiveSliderChild(
        _ child: AXUIElement, of slider: AXUIElement, runtime: AXHelpers.Runtime
    ) -> Bool {
        guard !CFEqual(child, slider),
              let children = childrenIfRead(slider, runtime: runtime),
              children.count == 1, CFEqual(children[0], child),
              case let .success(.some(parent)) = AXHelpers.getAttributeResult(
                child, kAXParentAttribute as String, runtime: runtime
              ) as Result<AnyObject?, AXHelpers.AXStatusError>,
              CFGetTypeID(parent) == AXUIElementGetTypeID(), CFEqual(parent, slider),
              childrenIfRead(child, runtime: runtime)?.isEmpty == true,
              let outer = elementFrame(slider, runtime: runtime),
              let inner = elementFrame(child, runtime: runtime), outer.contains(inner),
              AXHelpers.isAttributeSettable(slider, kAXValueAttribute as String, runtime: runtime) == true,
              AXHelpers.isAttributeSettable(child, kAXValueAttribute as String, runtime: runtime) == false,
              case let .success(actions) = AXHelpers.getActionNamesResult(child, runtime: runtime),
              actions.isEmpty,
              case let .failure(status) = AXHelpers.getAttributeResult(
                child, kAXValueAttribute as String, runtime: runtime
              ) as Result<AnyObject?, AXHelpers.AXStatusError>,
              status.raw == AXError.noValue.rawValue else { return false }
        return true
    }

    /// Set while another application is in front. A slider is then also found by its row of the Controls view, where it
    /// has no description: changing the view needs its menu, and an open menu takes the keyboard from the user (LB-228).
    @TaskLocal static var rowSliders: RowSliders?
    static var findsSlidersByRow: Bool { rowSliders != nil }

    /// The slider with the display value in the Controls view of Channel EQ, for the description it has in the Editor
    /// view. It is kept while its label stands beside it in the same cell: a search through all 45 rows before and after
    /// every step made one write of 30 steps take 35 s.
    final class RowSliders: @unchecked Sendable {
        private var held: (window: AXUIElement, name: String, label: AXUIElement, cell: AXUIElement, slider: AXUIElement)?

        private static func name(_ description: String) -> String {
            description.hasSuffix(" Q") ? description + "-Factor" : description
        }
        private static func text(_ label: AXUIElement, _ runtime: AXHelpers.Runtime) -> String? {
            (AXHelpers.getAttribute(label, kAXValueAttribute as String, runtime: runtime) as String?).map(ParameterLabel.name)
        }
        private static func cell(of element: AXUIElement, _ runtime: AXHelpers.Runtime) -> AXUIElement? {
            var node = element
            for _ in 0..<3 {
                guard let parent: AXUIElement = AXHelpers.getAttribute(node, kAXParentAttribute as String, runtime: runtime) else { return nil }
                if AXHelpers.getRole(parent, runtime: runtime) == kAXCellRole as String { return parent }
                node = parent
            }
            return nil
        }

        func current(_ description: String, in window: AXUIElement, runtime: AXHelpers.Runtime) -> AXUIElement? {
            guard let held, CFEqual(held.window, window), held.name == Self.name(description),
                  Self.text(held.label, runtime) == held.name,
                  let beside = Self.cell(of: held.label, runtime), CFEqual(beside, held.cell),
                  let own = Self.cell(of: held.slider, runtime), CFEqual(own, held.cell) else { return nil }
            return held.slider
        }

        func find(_ description: String, in window: AXUIElement, runtime: AXHelpers.Runtime) -> AXUIElement? {
            held = nil
            let name = Self.name(description)
            guard case let .success(row) = ControlsViewSliderParameterWriter.bind(label: name + ":", in: window, runtime: runtime) else {
                return nil
            }
            if let cell = Self.cell(of: row.display, runtime),
               let label = AXHelpers.getChildren(cell, runtime: runtime).first(where: {
                   AXHelpers.getRole($0, runtime: runtime) == kAXStaticTextRole as String && Self.text($0, runtime) == name
               }) { held = (window, name, label, cell, row.display) }
            return row.display
        }
    }

    private static func pluginWindowSliderMatchResult(
        in window: AXUIElement,
        axDescription: String,
        runtime: AXHelpers.Runtime
    ) -> Result<PluginSliderMatch, AXHelpers.AXStatusError> {
        let target = axDescription.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !target.isEmpty else { return .success(.none) }
        if let row = rowSliders?.current(target, in: window, runtime: runtime) { return .success(.unique(row)) }
        let sliders: [AXUIElement]
        switch pluginEditorCensus(in: window, role: kAXSliderRole, runtime: runtime) {
        case let .success(census):
            sliders = census.matches
        case let .failure(error):
            return .failure(error)
        }
        var matches: [AXUIElement] = []
        var unreadable: [(control: AXUIElement, error: AXHelpers.AXStatusError)] = []
        for slider in sliders {
            let description: String?
            switch AXHelpers.getAttributeResult(
                slider,
                kAXDescriptionAttribute as String,
                runtime: runtime
            ) as Result<String?, AXHelpers.AXStatusError> {
            case let .success(observed):
                description = observed
            case let .failure(error) where error.isDefinitiveAbsence:
                description = nil
            case let .failure(error):
                unreadable.append((slider, error))
                continue
            }
            let trimmed = (description ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.caseInsensitiveCompare(target) == .orderedSame {
                matches.append(slider)
            }
        }
        if matches.count > 1 { return .success(.ambiguous) }
        if let failed = unreadable.first {
            guard unreadable.count == 1, let owner = matches.first,
                  isPassiveSliderChild(failed.control, of: owner, runtime: runtime)
            else { return .failure(failed.error) }
        }
        if let first = matches.first { return .success(.unique(first)) }
        if let row = rowSliders?.find(target, in: window, runtime: runtime) { return .success(.unique(row)) }
        return .success(.none)
    }

}
