import Foundation

/// #967: what the Mixer's strips say about the busses, and what follows from it. No reads and no writes.
enum AuxBus {
    /// One strip as far as routing goes. Two readings of an untouched strip are equal.
    struct Strip: Equatable, Sendable {
        let name: String?
        let input: AXLogicProElements.InputSlotReading
        var output: AXLogicProElements.OutputSlotReading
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

        /// Which routing fields did not read. An unread input is never evidence of no slot.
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

        /// Only a live AX lookup uses row ordinals. Compare each group by its
        /// position among occupied sends, including every observed menu/mode field.
        /// Cluster membership moves with the groups, never with the padding.
        struct Content: Equatable, Sendable {
            let name: String?
            let identifier: String?
            let input: AXLogicProElements.InputSlotReading
            let output: AXLogicProElements.OutputSlotReading
            let capable: Bool?
            var groups: [SendSlotObservation]
            let clusters: [AccessibilityChannel.StripFacts.KnobCluster]
        }

        static func occupiedEvidence(_ slots: [SendSlotObservation], knobs: [AccessibilityChannel.StripFacts.KnobCluster])
            -> AccessibilityChannel.SendEvidence {
            let occupied = slots.filter { $0.state != .observedEmpty }
            let groups = occupied.enumerated().map { index, send in
                var copy = send
                copy.ordinal = index
                return copy
            }
            let clusters = knobs.map { run in
                AccessibilityChannel.StripFacts.KnobCluster(ordinals: run.ordinals.map { ordinal in
                    occupied.firstIndex { $0.ordinal == ordinal } ?? -1
                }, knobLevels: run.knobLevels)
            }
            return .init(slots: groups, clusters: clusters)
        }

        var content: Content {
            let occupied = Self.occupiedEvidence(sends ?? [], knobs: knobs)
            return Content(name: name, identifier: identifier, input: input, output: output,
                           capable: sends.map { !$0.isEmpty }, groups: occupied.slots, clusters: occupied.clusters)
        }

        static func == (lhs: Self, rhs: Self) -> Bool { lhs.content == rhs.content }

        func sameSends(as other: Strip) -> Bool {
            let a = content, b = other.content
            return a.capable == b.capable && a.groups == b.groups && a.clusters == b.clusters
        }

        /// Compare the fields that read on both sides of a redraw. Only a
        /// host-chosen summing bus may proceed with a missing peer input.
        func matchesPeer(_ other: Strip, summing: Bool = false, rerouted: Bool = false) -> Bool {
            guard name == other.name, identifier == other.identifier,
                  input == other.input || (summing && (input == .unreadable || other.input == .unreadable)),
                  rerouted || output == other.output || output == .unreadable || other.output == .unreadable
                    || AccessibilityChannel.AuxPeers.genericOutput(self)
                    || AccessibilityChannel.AuxPeers.genericOutput(other) else { return false }
            return sends == nil || other.sends == nil || sameSends(as: other)
        }

        func changes(to other: Strip) -> [String] {
            let a = content, b = other.content
            var fields: [String] = []
            if identifier != other.identifier { fields.append("identifier") }
            if name != other.name { fields.append("name") }
            if input != other.input { fields.append("input") }
            if output != other.output { fields.append("output") }
            if a.capable != b.capable { fields.append("send_capability") }
            if a.groups.count != b.groups.count { fields.append("send_count") }
            for (x, y) in zip(a.groups, b.groups) where x != y {
                let key = "occupied_sends[\(x.ordinal)]."
                if x.state != y.state { fields.append(key + "state") }
                if x.destinationDisplay != y.destinationDisplay || x.checkedDestination != y.checkedDestination
                    || x.destinationSource != y.destinationSource { fields.append(key + "destination") }
                if x.bypassed != y.bypassed { fields.append(key + "bypassed") }
                if x.levelRaw != y.levelRaw { fields.append(key + "level_raw") }
                if x.levelDescription != y.levelDescription { fields.append(key + "level_description") }
                if x.mode != y.mode || x.modeSource != y.modeSource { fields.append(key + "mode") }
                if x.independentPan != y.independentPan { fields.append(key + "independent_pan") }
                if x.checkedNonRoutingTitles != y.checkedNonRoutingTitles || x.nonRoutingSource != y.nonRoutingSource {
                    fields.append(key + "menu_checks")
                }
            }
            if a.clusters != b.clusters { fields.append("knobs") }
            return fields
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
                var a = new, b = previous
                a.ordinal = b.ordinal
                // When the old singleton joins a run, Logic only reports raw
                // levels for the entire run. Those are checked independently below.
                if knobs.contains(where: { $0.ordinals.contains(new.ordinal) })
                    || old.knobs.contains(where: { $0.ordinals.contains(previous.ordinal) }) {
                    a.levelRaw = nil
                    b.levelRaw = nil
                    a.levelDescription = nil
                    b.levelDescription = nil
                }
                return a == b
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
                return name == other.name && input == other.input && sameSends(as: other)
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
        #if DEBUG
        LanguageTrace.parses("sendNumber", label)
        #endif
        guard label.contains("→") else { return number(label) }
        let parts = label.components(separatedBy: "→")
        guard parts.count == 2, !parts[1].trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !label.contains("←") else { return nil }
        return OutputAssignment.busNumber(ofMenuItemTitle: label)
    }

    static func receivers(of bus: Int, in strips: [Strip]) -> [Int] { strips.indices.filter { strips[$0].inputBus == bus } }

    // Audio tracks can take a bus too. Only .noSlot proves there is no input.
    // The source must also support readback and rollback of its connection.
    static func allocationReadable(_ routes: [Strip], source: Int) -> Bool {
        routes.indices.contains(source) && routes[source].complete
            && routes.allSatisfy { $0.name?.isEmpty == false && $0.input != .unreadable }
    }

    static func unverified(_ routes: [Strip]) -> [String] {
        routes.enumerated().compactMap { i, route in route.complete ? nil : (route.name ?? "strip \(i)") }
    }

    /// Keep the first occurrence in Mixer order without collapsing same-name strips.
    static func includeUnverified(_ names: [String], in prior: inout [String]) {
        var seen = prior
        for name in names {
            if let i = seen.firstIndex(of: name) { seen.remove(at: i) }
            else { prior.append(name) }
        }
    }

    static func reportUnverified(_ names: [String], into body: inout [String: Any]) {
        guard !names.isEmpty else { return }
        body["unverified_strips"] = Array(names.prefix(10))
        body["unverified_strip_count"] = names.count
    }

    /// The lowest bus that no strip reads or feeds and whose menu entry names no strip.
    static func free(in strips: [Strip], offered: [(number: Int, title: String)]) -> Int? {
        guard !strips.contains(where: { $0.input == .unreadable }) else { return nil }
        let used = Set(strips.flatMap { [$0.inputBus, $0.outputBus].compactMap { $0 } + $0.sendBuses })
        let named = Set(offered.filter { $0.title.contains("\u{2192}") }.map(\.number))
        return offered.map(\.number).filter { !used.contains($0) && !named.contains($0) }.min()
    }

    struct Landed: Equatable {
        /// Where the source strip and the Aux Logic made stand now.
        let source: Int
        let created: Int?
    }

    // Logic pads every send-capable strip to the same height. No-slot
    // strips have zero rows. Validate each drawing independently of the last.
    static func uniformRows(_ strips: [Strip]) -> Bool {
        Set(strips.compactMap { $0.sends?.count }.filter { $0 > 0 }).count <= 1
    }

    static func unlinked(before: [Strip], now: [Strip], source: Int, original: Strip, via: Via) -> Bool {
        guard uniformRows(before), uniformRows(now), now.count == before.count, before.indices.contains(source),
              original.sameOutside(via, before[source]) else { return false }
        return before.indices.allSatisfy { now[$0] == ($0 == source ? original : before[$0]) }
    }

    // Diagnostic alignment only. An unread input must not turn an insertion before
    // Stereo Out into unrelated edits of Stereo Out and Master.
    static func observedChanges(before: [Strip], now: [Strip]?, source: Int, via: Via, bus: Int,
                                inserted: Int? = nil, replaced: Set<Int> = [], restoring: Strip? = nil) -> [[String: Any]] {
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
        let uneven = !uniformRows(now)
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
                if !isSource && !replacedStrip && !uneven && old == strip { continue }
                row["kind"] = isSource ? "source" : "peer"
                row["before_index"] = oldIndex
                row["before"] = old.report
                var fields = old.changes(to: strip)
                if uneven && old.sends?.count != strip.sends?.count { fields.append("send_row_count") }
                if replacedStrip { fields.append("identity") }
                row["changed_fields"] = fields
                if isSource {
                    row["same_outside_route"] = strip.sameOutside(via, old)
                    if let restoring {
                        row["route_matches"] = strip == restoring
                        row["expected"] = restoring.report
                    } else {
                        row["route_matches"] = via == .send ? strip.addingSend(to: bus, preserves: old) : strip.outputBus == bus
                    }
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
        guard uniformRows(before), uniformRows(now) else { return nil }
        func matches(_ rest: [Strip]) -> Bool {
            guard rest.count == before.count, rest.indices.contains(source) else { return false }
            return rest.indices.allSatisfy { index in
                guard index == source else {
                    return before[index].matchesPeer(rest[index]) && (!mayCreate || !rest[index].feeds(bus))
                }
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
