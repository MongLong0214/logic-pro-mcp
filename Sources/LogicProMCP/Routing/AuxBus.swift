import Foundation

/// #967: what the Mixer's strips say about the busses, and what follows from it. No reads and no writes.
enum AuxBus {
    /// One strip as far as routing goes. Two readings of an untouched strip are equal.
    struct Strip: Equatable, Sendable {
        let name: String?
        let input: AXLogicProElements.InputSlotReading
        let output: AXLogicProElements.OutputSlotReading
        /// Nil when the strip's sends did not read.
        let sends: [SendSlotObservation]?
        var knobs: [AccessibilityChannel.StripFacts.KnobCluster] = []

        // Optional independent owner evidence. Never synthesize an identifier from a position.
        var identifier: String? = nil

        var complete: Bool {
            guard let name, !name.isEmpty, unknown.isEmpty, let sends else { return false }
            return AccessibilityChannel.SendEvidence(slots: sends, clusters: knobs).isComplete
        }

        var inputBus: Int? { AccessibilityChannel.busNumber(feeding: input) }
        var outputBus: Int? {
            guard case .destination(let label) = output else { return nil }
            return AuxBus.number(label)
        }
        var outputAssignment: OutputAssignment? {
            guard case .destination(let label) = output else { return nil }
            return OutputAssignment.observed(slotLabel: label)
        }
        var occupiedSends: [SendSlotObservation] { (sends ?? []).filter { $0.state != .observedEmpty } }
        var sendBuses: [Int] { occupiedSends.compactMap { $0.destinationDisplay.flatMap(AuxBus.sendNumber) } }
        func feeds(_ bus: Int) -> Bool { outputBus == bus || sendBuses.contains(bus) }

        /// What did not say where it goes or comes from; while anything is in here no bus is known to be free.
        var unknown: [String] {
            var parts: [String] = []
            if input == .unreadable { parts.append("input") }
            switch output {
            case .unreadable: parts.append("output")
            case .destination(let label) where OutputAssignment.observed(slotLabel: label) == nil: parts.append("output '\(label)'")
            default: break
            }
            guard sends != nil else { return parts + ["sends"] }
            for send in occupiedSends where send.destinationDisplay.flatMap(AuxBus.sendNumber) == nil
                && send.destinationDisplay.flatMap(OutputAssignment.observed(slotLabel:)) == nil {
                parts.append("send \(send.ordinal)" + (send.destinationDisplay.map { " '\($0)'" } ?? ""))
            }
            return parts
        }

        /// A second send can turn individual knobs into one cluster. Compare the ordered raw
        /// controls separately from the groups, without assigning a clustered knob to a slot.
        func addingSend(to bus: Int, preserves old: Strip) -> Bool {
            func levels(_ strip: Strip) -> [Double]? {
                guard let slots = strip.sends,
                      AccessibilityChannel.SendEvidence(slots: slots, clusters: strip.knobs).isComplete else { return nil }
                var result: [Double] = []
                for slot in strip.occupiedSends {
                    if let level = slot.levelRaw { result.append(level) }
                    else if let run = strip.knobs.first(where: { $0.ordinals.first == slot.ordinal }) {
                        result += run.knobLevels.compactMap { $0 }
                    }
                }
                return result.count == strip.occupiedSends.count ? result : nil
            }
            guard let prior = levels(old), let now = levels(self), now.count == prior.count + 1,
                  !old.sendBuses.contains(bus), sendBuses.filter({ $0 == bus }).count == 1 else { return false }
            let peers = occupiedSends.filter { $0.destinationDisplay.flatMap(AuxBus.sendNumber) != bus }
            guard peers.count == prior.count, zip(peers, old.occupiedSends).allSatisfy({ new, previous in
                new.destinationDisplay == previous.destinationDisplay && new.bypassed == previous.bypassed
                    && new.checkedDestination == previous.checkedDestination
            }) else { return false }
            return now.indices.contains { index in
                var remaining = now
                remaining.remove(at: index)
                return remaining == prior
            }
        }

        /// The strip without its sends and output, for the source of a write.
        func sameOutside(_ via: Via, _ other: Strip) -> Bool {
            guard identifier == other.identifier else { return false }
            switch via {
            case .output:
                return name == other.name && input == other.input && sends == other.sends && knobs == other.knobs
            case .send:
                return name == other.name && input == other.input && output == other.output
            }
        }
    }

    enum Via: String, Sendable { case send, output }

    static func number(_ label: String) -> Int? {
        guard case .bus(let number)? = OutputAssignment.observed(slotLabel: label) else { return nil }
        return number
    }

    // Only the outgoing bus head is a number. A receiver name can itself contain digits.
    static func sendNumber(_ label: String) -> Int? {
        guard label.contains("→") else { return number(label) }
        let parts = label.components(separatedBy: "→")
        guard parts.count == 2, !parts[1].trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !label.contains("←") else { return nil }
        return OutputAssignment.busNumber(ofMenuItemTitle: label)
    }

    static func receivers(of bus: Int, in strips: [Strip]) -> [Int] { strips.indices.filter { strips[$0].inputBus == bus } }

    /// The lowest bus that no strip reads or feeds and whose menu entry names no strip.
    static func free(in strips: [Strip], offered: [(number: Int, title: String)]) -> Int? {
        let used = Set(strips.flatMap { [$0.inputBus, $0.outputBus].compactMap { $0 } + $0.sendBuses })
        let named = Set(offered.filter { $0.title.contains("\u{2192}") }.map(\.number))
        return offered.map(\.number).filter { !used.contains($0) && !named.contains($0) }.min()
    }

    struct Landed: Equatable {
        /// Where the source strip and the Aux Logic made stand now.
        let source: Int
        let created: Int?
    }

    // Logic 13 (#1618) pads other send-capable strips when the first send appears.
    // Keep Strip equality exact everywhere else, including the two settling samples.
    private static let empty = SendSlotObservation(ordinal: 0, state: .observedEmpty)
    private static let padded = [empty, SendSlotObservation(ordinal: 1, state: .observedEmpty)]

    private static func firstSend(_ before: [Strip], source: Int, after: Strip, via: Via) -> Bool {
        guard via == .send, before[source].sends == [empty],
              let slots = after.sends, slots.count == 2, slots[0] == empty, slots[1].ordinal == 1,
              slots[1].state == .occupiedUnknownDestination else { return false }
        return before.allSatisfy { ($0.sends == [] || $0.sends == [empty]) && $0.knobs.isEmpty }
    }

    private static func peerHeld(_ old: Strip, _ new: Strip, padding: Bool) -> Bool {
        old == new || (padding && old.sends == [empty] && new.sends == padded
            && old.knobs == new.knobs && new.sameOutside(.send, old))
    }

    /// The inverse of first-send padding. No occupied peer or knob may disappear.
    static func unlinked(before: [Strip], now: [Strip], source: Int, original: Strip, via: Via) -> Bool {
        guard now.count == before.count, before.indices.contains(source) else { return false }
        let lastSend = via == .send && original.sends == [empty] && before[source].occupiedSends.count == 1
            && before.indices.allSatisfy { $0 == source || before[$0].occupiedSends.isEmpty }
        guard peerHeld(original, now[source], padding: lastSend) else { return false }
        return before.indices.allSatisfy { $0 == source || peerHeld(now[$0], before[$0], padding: lastSend) }
    }

    // Diagnostic alignment only. An unread input must not turn an insertion before
    // Stereo Out into unrelated edits of Stereo Out and Master.
    static func observedChanges(before: [Strip], now: [Strip]?, source: Int, via: Via, bus: Int,
                                inserted: Int? = nil, replaced: Set<Int> = []) -> [[String: Any]] {
        guard let now else {
            return before.indices.map { ["strip_index": $0, "before": before[$0].report,
                                         "after": NSNull(), "unread": ["strip_enumeration"]] }
        }
        var added = inserted
        if added == nil, now.count == before.count + 1 {
            let readers = receivers(of: bus, in: now)
            if readers.count == 1 { added = readers[0] }
            else {
                let names = Set(before.compactMap(\.name))
                let novel = now.indices.filter { now[$0].name.map { !names.contains($0) } == true }
                if novel.count == 1 { added = novel[0] }
                else {
                    var end = before.count
                    while end > 0, now[end].name == before[end - 1].name { end -= 1 }
                    added = end
                }
            }
        }
        let sourceNow = source + ((added.map { $0 <= source } ?? false) ? 1 : 0)
        let padding = now.indices.contains(sourceNow) && before.indices.contains(source)
            && firstSend(before, source: source, after: now[sourceNow], via: via)
        var rows: [[String: Any]] = []
        var oldIndex = 0
        for index in now.indices {
            let strip = now[index]
            var row: [String: Any] = ["strip_index": index]
            if index == added || oldIndex >= before.count {
                row["kind"] = "added"
                row["before"] = NSNull()
                row["input_matches_bus"] = strip.inputBus == bus
            } else {
                let old = before[oldIndex]
                defer { oldIndex += 1 }
                let isSource = oldIndex == source
                let replacedStrip = replaced.contains(index)
                if !isSource && !replacedStrip && peerHeld(old, strip, padding: padding) { continue }
                row["kind"] = isSource ? "source" : "peer"
                row["before_index"] = oldIndex
                row["before"] = old.report
                var fields: [String] = []
                if old.identifier != strip.identifier { fields.append("identifier") }
                if old.name != strip.name { fields.append("name") }
                if old.input != strip.input { fields.append("input") }
                if old.output != strip.output { fields.append("output") }
                if old.sends != strip.sends { fields.append("sends") }
                if old.knobs != strip.knobs { fields.append("knobs") }
                if replacedStrip { fields.append("identity") }
                row["changed_fields"] = fields
                if isSource {
                    row["same_outside_route"] = strip.sameOutside(via, old)
                    row["route_matches"] = via == .send ? strip.addingSend(to: bus, preserves: old) : strip.outputBus == bus
                }
            }
            row["after"] = strip.report
            row["unread"] = strip.unreadFields
            rows.append(row)
        }
        for index in oldIndex..<before.count {
            rows.append(["kind": "missing", "before_index": index, "before": before[index].report, "after": NSNull()])
        }
        return rows
    }

    /// Whether `now` is `before` with the source strip connected to `bus`, every other strip as it was and at most
    /// one new strip, which reads the bus. Logic rebuilds the strips when it makes an Aux, so readings are compared.
    static func landed(before: [Strip], now: [Strip], source: Int, via: Via, bus: Int, mayCreate: Bool) -> Landed? {
        func matches(_ rest: [Strip]) -> Bool {
            guard rest.count == before.count, rest.indices.contains(source) else { return false }
            let padding = firstSend(before, source: source, after: rest[source], via: via)
            return rest.indices.allSatisfy { index in
                guard index == source else { return peerHeld(before[index], rest[index], padding: padding) }
                let (old, new) = (before[index], rest[index])
                guard new.sameOutside(via, old) else { return false }
                switch via {
                case .output: return new.outputBus == bus
                case .send:
                    return new.addingSend(to: bus, preserves: old)
                }
            }
        }
        if now.count == before.count { return !mayCreate && matches(now) ? Landed(source: source, created: nil) : nil }
        guard mayCreate, now.count == before.count + 1 else { return nil }
        let created = now.indices.filter { index in
            guard now[index].inputBus == bus else { return false }
            var rest = now
            rest.remove(at: index)
            return matches(rest)
        }
        guard created.count == 1 else { return nil }
        return Landed(source: source + (created[0] <= source ? 1 : 0), created: created[0])
    }
}

private extension AuxBus.Strip {
    var unreadFields: [String] {
        var fields = unknown
        if name == nil { fields.append("name") }
        for slot in occupiedSends {
            let key = "sends[\(slot.ordinal)]"
            if slot.state == .unreadable { fields.append(key + ".state") }
            if slot.destinationDisplay == nil { fields.append(key + ".destination_display") }
            if slot.bypassed == nil { fields.append(key + ".bypassed") }
            if !knobs.contains(where: { $0.ordinals.contains(slot.ordinal) }) {
                if slot.levelRaw == nil { fields.append(key + ".level_raw") }
                if slot.levelDescription == nil { fields.append(key + ".level_description") }
            }
        }
        for (index, cluster) in knobs.enumerated() where !cluster.isRead {
            fields.append("knobs[\(index)].levels")
        }
        return fields
    }

    var report: [String: Any] {
        var result: [String: Any] = ["name": name as Any? ?? NSNull(), "unread": unreadFields]
        result["identifier"] = identifier
        switch input {
        case .source(let label): result["input"] = label
        case .noSlot: result["input"] = "no_slot"
        case .unreadable: result["input"] = NSNull()
        }
        switch output {
        case .destination(let label): result["output"] = label
        case .noSlot: result["output"] = "no_slot"
        case .unreadable: result["output"] = NSNull()
        }
        if let sends, let data = try? JSONEncoder().encode(sends),
           let slots = try? JSONSerialization.jsonObject(with: data) {
            result["sends"] = slots
        } else { result["sends"] = NSNull() }
        result["knobs"] = knobs.map { cluster -> [String: Any] in
            ["ordinals": cluster.ordinals, "levels": cluster.knobLevels.map { $0 as Any? ?? NSNull() }]
        }
        return result
    }
}
