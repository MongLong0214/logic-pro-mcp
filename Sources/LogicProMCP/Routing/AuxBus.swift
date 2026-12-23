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
        var sendBuses: [Int] { occupiedSends.compactMap { $0.destinationDisplay.flatMap(AuxBus.number) } }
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
            for send in occupiedSends where send.destinationDisplay.flatMap(OutputAssignment.observed(slotLabel:)) == nil {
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
            let peers = occupiedSends.filter { $0.destinationDisplay.flatMap(AuxBus.number) != bus }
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

    /// Whether `now` is `before` with the source strip connected to `bus`, every other strip as it was and at most
    /// one new strip, which reads the bus. Logic rebuilds the strips when it makes an Aux, so readings are compared.
    static func landed(before: [Strip], now: [Strip], source: Int, via: Via, bus: Int, mayCreate: Bool) -> Landed? {
        func matches(_ rest: [Strip]) -> Bool {
            guard rest.count == before.count else { return false }
            return rest.indices.allSatisfy { index in
                guard index == source else { return rest[index] == before[index] }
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
