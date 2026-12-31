// Ported from logicxkit (https://github.com/phierceweb/logicxkit, Apache-2.0), modified.
// Source: src/logicxkit/logic/services/mixer/{binding,routing,route_words,sends,sends_write,levels,mixer}.py at 6713ad3.
import Foundation

/// #1906 phase 3: channel output and input, and existing sends' level and bus, in a closed project.
///
/// A class-7 `OCuA` channel record ends with three UUIDs: its own (`[len-48, len-32)`), its
/// output destination's own (`[len-32, len-16)`) and its input channel's own (`[len-16, len)`).
/// Beside them it keeps index words, written to agree: output at +92 (0xFFFF none; below half the
/// device inputs the pair `Output 2w+1-2w+2`, from there `Bus w - half + 1`), input at +94 (on an
/// audio channel `Input w+1`, on an aux `Bus w - base + 1`, base half the inputs when +86 is 1).
/// The device input count is the `nCuA` count record's +36 word.
///
/// A send is a 76-byte `UCuA` under its channel's owner at key 0-2: slot at +4 (u32 >> 16), level
/// position at +17 and as an 8.24 word at +24 (`dB = 40 log10(v / 90)`), destination bus at +20
/// (bus + device inputs - 1) and the bus channel's own UUID at +60.
extension LogicProjectData {
    enum Route {
        static let mixerClass = 7, uuidLength = 16
        static let outputWordAt = 92, inputWordAt = 94, inputFormatAt = 86, noRoute = 0xFFFF
        static let countTag = "nCuA", countHead = 132, countTotalAt = 26, deviceInputsAt = 36
    }

    enum Send {
        static let tag = "UCuA", keys = 0...2, minPayload = 76, maxPayload = 128
        static let slotAt = 4, levelAt = 17, busAt = 20, levelWordAt = 24, destUUIDAt = 60
        static let busOffset = 31, markMargin = 256
    }

    struct RoutedChannel: Equatable {
        let owner: Int
        let label: String
        let inUse: Bool
        let own: [UInt8]
        let destination: [UInt8]
        let input: [UInt8]
        let stereoInput: Bool
        let isClass7: Bool
    }

    struct SendState: Equatable {
        let owner: Int
        let slot: Int
        let bus: Int
        let levelWord: Int
        let record: Record
    }

    /// Every mixer channel by owner, in use or not, from its longest record.
    func routedChannels() -> [RoutedChannel] {
        var best: [Int: Record] = [:]
        for r in records where isMixerRecord(r) {
            if let b = best[r.owner], b.payloadSize >= r.payloadSize { continue }
            best[r.owner] = r
        }
        return best.values.sorted { $0.owner < $1.owner }.map { r in
            let p = r.payload, class7 = recordClass(r) == Route.mixerClass
            func uuid(_ fromEnd: Int) -> [UInt8] {
                class7 ? Array(bytes[(r.end - fromEnd)..<(r.end - fromEnd + Route.uuidLength)]) : [UInt8](repeating: 0, count: Route.uuidLength)
            }
            let raw = bytes[(p + Channel.labelAt)..<(p + Channel.labelAt + Channel.labelMax)]
            return RoutedChannel(
                owner: r.owner,
                label: String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self).trimmingCharacters(in: .whitespaces),
                inUse: bytes[p + Channel.inUseAt] == 1 && bytes[p + Channel.inUseAt + 1] == 1,
                own: uuid(48),
                destination: uuid(32), input: uuid(16),
                stereoInput: bytes[p + Route.inputFormatAt] == 1, isClass7: class7)
        }
    }

    func isMixerRecord(_ r: Record) -> Bool {
        r.tag == Channel.tag && r.key == 0xFFFF && r.payloadSize > Channel.minPayload
    }

    /// The one in-use channel labelled `label`, with its routing.
    func routedChannel(_ label: String) throws -> RoutedChannel {
        let owner = try channel(label).owner
        guard let c = routedChannels().first(where: { $0.owner == owner }) else { throw Failure.unknownChannel(label) }
        return c
    }

    /// The one in-use channel with this UUID, whatever its label.
    func routedChannel(uuid: [UInt8]) throws -> RoutedChannel {
        let hits = routedChannels().filter { $0.inUse && $0.own == uuid }
        guard !Self.isZero(uuid), hits.count == 1, let channel = hits.first else {
            throw Failure.outOfRange("\(hits.count) channels in use carry this UUID")
        }
        return channel
    }

    private static func isZero(_ u: [UInt8]) -> Bool { !u.contains { $0 != 0 } }

    private func labelOf(uuid: [UInt8]) -> String? {
        guard !Self.isZero(uuid) else { return nil }
        return routedChannels().first { $0.own == uuid }?.label
    }

    /// The label the channel outputs to and the one feeding it ("none" for no route, "unknown"
    /// for a UUID no channel carries).
    func routing(of c: RoutedChannel) -> (output: String, input: String) {
        func name(_ u: [UInt8]) -> String { Self.isZero(u) ? "none" : labelOf(uuid: u) ?? "unknown" }
        return (name(c.destination), name(c.input))
    }

    /// The input count the project was created with, from the channel-count record.
    func deviceInputs() -> Int? {
        for r in records where r.tag == Route.countTag && r.payloadSize >= Route.countHead {
            let total = Self.u16(bytes, r.payload + Route.countTotalAt)
            guard total > 0, r.payloadSize == Route.countHead + 4 * total else { continue }
            let n = Self.u16(bytes, r.payload + Route.deviceInputsAt)
            return n == 0 ? nil : n
        }
        return nil
    }

    static func outputWord(_ label: String, inputs: Int) -> Int? {
        let parts = label.split(separator: " ", maxSplits: 1).map(String.init)
        guard parts.count == 2 else { return nil }
        if parts[0] == "Output", parts[1].contains("-"), let first = Int(parts[1].split(separator: "-")[0]) { return (first - 1) / 2 }
        if parts[0] == "Bus", let n = Int(parts[1]) { return n - 1 + inputs / 2 }
        return nil
    }

    static func inputWord(_ label: String, inputs: Int, stereo: Bool, aux: Bool) -> Int? {
        let parts = label.split(separator: " ", maxSplits: 1).map(String.init)
        guard parts.count == 2, let first = Int(parts[1].split(separator: "-")[0]) else { return nil }
        if parts[0] == "Input" { return first - 1 }
        if parts[0] == "Bus", aux { return first - 1 + (stereo ? inputs / 2 : inputs) }
        return nil
    }

    /// Rewrites a UUID in every mixer record the owner has, then its index words to agree.
    private mutating func stampRoute(_ owner: Int, label: String, fromEnd: Int, uuid: [UInt8]) throws {
        let mine = records.filter { isMixerRecord($0) && $0.owner == owner }
        guard !mine.isEmpty else { throw Failure.unknownChannel(label) }
        guard mine.allSatisfy({ recordClass($0) == Route.mixerClass }) else {
            throw Failure.outOfRange("channel \(label) has a mixer record of a class whose routing is not measured; open and save the project in the current Logic first")
        }
        for r in mine { bytes.replaceSubrange((r.end - fromEnd)..<(r.end - fromEnd + Route.uuidLength), with: uuid) }
        syncRouteWords(owner)
    }

    private mutating func syncRouteWords(_ owner: Int) {
        guard let inputs = deviceInputs(), let c = routedChannels().first(where: { $0.owner == owner }),
              c.label.hasPrefix("Audio ") || c.label.hasPrefix("Inst ") || c.label.hasPrefix("Aux ") else { return }
        let aux = c.label.hasPrefix("Aux ")
        let out: Int? = Self.isZero(c.destination) ? Route.noRoute
            : labelOf(uuid: c.destination).flatMap { Self.outputWord($0, inputs: inputs) }
        var input: Int?
        if c.label.hasPrefix("Audio ") || aux, !(aux && Self.isZero(c.input)) {
            input = Self.isZero(c.input) ? Route.noRoute
                : labelOf(uuid: c.input).flatMap { Self.inputWord($0, inputs: inputs, stereo: c.stereoInput, aux: aux) }
        }
        for r in records where isMixerRecord(r) && r.owner == owner {
            if let out { bytes[r.payload + Route.outputWordAt] = UInt8(out & 0xFF); bytes[r.payload + Route.outputWordAt + 1] = UInt8(out >> 8) }
            if let input { bytes[r.payload + Route.inputWordAt] = UInt8(input & 0xFF); bytes[r.payload + Route.inputWordAt + 1] = UInt8(input >> 8) }
        }
    }

    /// The channel with own UUID labelled `label`, in use or not (`Bus 3`, `Output 1-2`, `Input 1`).
    private func target(_ label: String, _ what: String) throws -> RoutedChannel {
        let hits = routedChannels().filter { $0.label == label && !Self.isZero($0.own) }
        guard hits.count == 1, let one = hits.first else {
            throw Failure.outOfRange("the project has no \(what) channel labelled \(label) to route to")
        }
        return one
    }

    /// Routes channel `label` to the channel labelled `destination` (a bus or an output pair).
    mutating func setOutput(_ label: String, to destination: String) throws {
        let c = try routedChannel(label)
        let d = try target(destination, "destination")
        guard d.owner != c.owner else { throw Failure.outOfRange("a channel cannot output to itself") }
        // Measured in Logic 13 (2026-12-23): an output written straight to an aux is saved back as no output.
        guard d.label.hasPrefix("Bus ") || d.label.hasPrefix("Output ") else {
            let bus = d.label.hasPrefix("Aux ") ? routing(of: d).input : ""
            throw Failure.outOfRange("an output is a Bus or an Output pair, not \(destination)"
                + (bus.hasPrefix("Bus ") ? "; \(destination) is fed by \(bus), send the output there" : ""))
        }
        if d.label.hasPrefix("Bus ") { try requireAux(fedFrom: d, "output") }
        try stampRoute(c.owner, label: label, fromEnd: 32, uuid: d.own)
    }

    /// A bus that feeds no aux strip is silent: the caller must prove or create the return before stamping the route.
    private func requireAux(fedFrom bus: RoutedChannel, _ what: String) throws {
        guard routedChannels().contains(where: { $0.label.hasPrefix("Aux ") && $0.inUse && $0.input == bus.own }) else {
            throw Failure.outOfRange("\(bus.label) feeds no aux strip; the \(what) would go nowhere")
        }
    }

    /// Feeds channel `label` from `source` (`Input N`, `Input N-M`, or a `Bus N` on an aux), or no input.
    mutating func setInput(_ label: String, from source: String?) throws {
        let c = try routedChannel(label)
        guard let source else {
            guard !c.label.hasPrefix("Aux ") else {
                throw Failure.outOfRange("clearing an aux's input also unbinds an instrument output, which this editor does not write")
            }
            return try stampRoute(c.owner, label: label, fromEnd: 16, uuid: [UInt8](repeating: 0, count: Route.uuidLength))
        }
        let s = try target(source, "input")
        let aux = c.label.hasPrefix("Aux ")
        guard s.label.hasPrefix("Input ") || (aux && s.label.hasPrefix("Bus ")) else {
            throw Failure.outOfRange("an input is an Input channel, or a Bus on an aux, not \(source)")
        }
        if c.label.hasPrefix("Audio "), s.label.hasPrefix("Input "), s.label.contains("-") != c.stereoInput {
            throw Failure.outOfRange("\(label) records \(c.stereoInput ? "stereo" : "mono") and \(source) is \(s.label.contains("-") ? "a pair" : "one input"); set the channel's width in Logic first")
        }
        try stampRoute(c.owner, label: label, fromEnd: 16, uuid: s.own)
    }

    // MARK: - Sends

    func sendBase() -> Int {
        let inputs = deviceInputs() ?? routedChannels().filter { $0.label.hasPrefix("Input ") && !$0.label.contains("-") }.count
        return inputs > 0 ? inputs - 1 : Send.busOffset
    }

    func sends(owner: Int) -> [SendState] { sendsByOwner()[owner] ?? [] }

    /// The sends of every channel, by owner, in file order.
    func sendsByOwner() -> [Int: [SendState]] {
        let base = sendBase()
        let found = records.filter {
            $0.tag == Send.tag && Send.keys.contains($0.key)
                && (Send.minPayload..<Send.maxPayload).contains($0.payloadSize)
        }.map { r in
            SendState(owner: r.owner, slot: Self.u32(bytes, r.payload + Send.slotAt) >> 16,
                      bus: Self.u16(bytes, r.payload + Send.busAt) - base,
                      levelWord: Self.u32(bytes, r.payload + Send.levelWordAt), record: r)
        }
        return Dictionary(grouping: found, by: \.owner)
    }

    /// The send in slot `slot` (1-based, as the mixer shows it) of channel `label`.
    func send(_ label: String, slot: Int) throws -> SendState {
        let owner = try channel(label).owner
        let hits = sends(owner: owner).filter { $0.slot == slot - 1 }
        guard hits.count == 1, let one = hits.first else {
            throw Failure.outOfRange("channel \(label) has no send in slot \(slot); adding a send is not supported offline")
        }
        return one
    }

    /// The 8.24 word of a send at `db`, just above its mark so Logic's knob shows that value.
    static func sendLevelWord(decibels db: Double) throws -> Int {
        if db == -.infinity { return 0 }
        guard db.isFinite, db <= Channel.topDB else {
            throw Failure.outOfRange("a send level is -inf or a number of dB up to \(Channel.topDB)")
        }
        let position = min(Channel.unity * pow(10, db / 40), Channel.top)
        return min(Int((position * Channel.fixedOne).rounded()) + Send.markMargin, Int(Channel.top) << 24)
    }

    mutating func setSendLevel(_ label: String, slot: Int, decibels db: Double) throws {
        let word = try Self.sendLevelWord(decibels: db)
        let s = try send(label, slot: slot)
        Self.put32(&bytes, s.record.payload + Send.levelWordAt, word)
        bytes[s.record.payload + Send.levelAt] = UInt8(word >> 24)
    }

    /// Points an existing send at `Bus N`. The bus must have a channel with its own UUID and an
    /// aux strip fed from it: adding the aux Logic would create is not something this editor writes.
    mutating func setSendBus(_ label: String, slot: Int, bus: Int) throws {
        guard (1...256).contains(bus) else { throw Failure.outOfRange("a send bus is 1 to 256") }
        let s = try send(label, slot: slot)
        let b = try target("Bus \(bus)", "bus")
        try requireAux(fedFrom: b, "send")
        let p = s.record.payload, word = bus + sendBase()
        bytes[p + Send.busAt] = UInt8(word & 0xFF)
        bytes[p + Send.busAt + 1] = UInt8(word >> 8)
        bytes.replaceSubrange((p + Send.destUUIDAt)..<(p + Send.destUUIDAt + Route.uuidLength), with: b.own)
    }
}

/// Routing edits not ported yet: refused (State C, `not_implemented`, nothing written).
extension OfflineProjectEditor {
    static let unconfirmedRoutingFields: [String: String] = [:]

    /// The refusal for a field this editor knows of but cannot yet write.
    static func unconfirmedField(_ field: String) -> LogicProjectData.Failure? {
        (unconfirmedTrackFields[field] ?? unconfirmedRoutingFields[field]).map { .unconfirmed(field, $0) }
    }
}
