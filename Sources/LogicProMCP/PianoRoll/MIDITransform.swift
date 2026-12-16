enum QuantizeGrid: String, Codable, Sendable {
    case thirtySecond
    case sixteenth
    case eighth
    case quarter
    case half
    case whole

    func ticks(ppq: Int) -> Int64 {
        guard ppq > 0 else { return 0 }
        let base = Int64(ppq)
        // Rounding the interval once shifts every later grid line, including
        // exact beats. Zero signals an unrepresentable interval to the planner.
        switch self {
        case .thirtySecond:
            return base.isMultiple(of: 8) ? base / 8 : 0
        case .sixteenth:
            return base.isMultiple(of: 4) ? base / 4 : 0
        case .eighth:
            return base.isMultiple(of: 2) ? base / 2 : 0
        case .quarter:
            return base
        case .half:
            let result = base.multipliedReportingOverflow(by: 2)
            return result.overflow ? 0 : result.partialValue
        case .whole:
            let result = base.multipliedReportingOverflow(by: 4)
            return result.overflow ? 0 : result.partialValue
        }
    }
}

enum MIDITransform: Codable, Equatable, Sendable {
    case transpose(semitones: Int)
    case setVelocity(Int)
    case scaleVelocity(factor: Double, pivot: Int)
    case quantize(grid: QuantizeGrid, strength: Double, swing: Double)
    case humanize(timingTicks: Int, velocity: Int, seed: UInt64)

    static func boundedQuantization(strength: Double, swing: Double) -> (strength: Double, swing: Double) {
        (min(max(strength, 0), 1), min(max(swing, -1), 1))
    }
}

func applyTransform(
    _ transform: MIDITransform,
    to notes: [MIDINoteEvent],
    ppq: Int
) -> [MIDINoteEvent] {
    checkedTransform(transform, to: notes, ppq: ppq) ?? notes
}

/// A plan must distinguish an unchanged selection from a prediction that
/// could not be computed for every selected occurrence.
func checkedTransform(
    _ transform: MIDITransform,
    to notes: [MIDINoteEvent],
    ppq: Int,
    onVelocityClamp: (Int) -> Void = { _ in },
    onStartClamp: (Int) -> Void = { _ in }
) -> [MIDINoteEvent]? {
    switch transform {
    case .transpose(let semitones):
        return notes.map { note in
            let (pitch, overflow) = Int(note.pitch).addingReportingOverflow(semitones)
            return replacing(note, pitch: midiPitch(overflow ? semitones.signum() * 128 : pitch))
        }
    case .setVelocity(let velocity):
        return notes.map { replacing($0, velocity: midiVelocity(velocity)) }
    case .scaleVelocity(let factor, let pivot):
        guard factor.isFinite else { return nil }
        return notes.enumerated().map { index, note in
            let original = Double(note.velocity)
            let distance = original - Double(pivot)
            // Near unity, factor - 1 is exact. Apply only the change to the
            // original velocity so cancellation at a large pivot cannot erase it.
            // Keep the established half-step rounding for MIDI pivots.
            let scaled = !(0...127).contains(pivot) && (0.5...2).contains(factor)
                ? original + distance * (factor - 1)
                : Double(pivot) + distance * factor
            // A finite factor can still overflow the product or exceed Int's range.
            let rounded = scaled.rounded()
            let velocity = UInt8(min(127, max(1, rounded)))
            if Double(velocity) != rounded { onVelocityClamp(index) }
            return replacing(note, velocity: velocity)
        }
    case .quantize(let grid, let strength, let swing):
        return quantized(notes, grid: grid, strength: strength, swing: swing, ppq: ppq)
    case .humanize(let timingTicks, let velocity, let seed):
        // The sampler converts a residue in 0...2*limit to Int64 before centering it.
        // Reject ranges that would need a sign change or truncation.
        let supported = 0...(Int.max / 2)
        guard supported.contains(timingTicks), supported.contains(velocity) else { return nil }
        return notes.enumerated().map { index, note in
            let timing = symmetricOffset(
                limit: timingTicks,
                random: deterministicWord(seed: seed, index: index, lane: 0)
            )
            let velocityOffset = symmetricOffset(
                limit: velocity,
                random: deterministicWord(seed: seed, index: index, lane: 1)
            )
            let (shiftedStart, overflow) = note.startTicks.addingReportingOverflow(timing)
            let start = overflow ? (timing < 0 ? 0 : Int64.max) : max(0, shiftedStart)
            let requested = Int(note.velocity) + Int(velocityOffset)
            let applied = midiVelocity(requested)
            if Int(applied) != requested { onVelocityClamp(index) }
            if overflow || shiftedStart < 0 { onStartClamp(index) }
            return replacing(note, startTicks: start, velocity: applied)
        }
    }
}

private func quantized(
    _ notes: [MIDINoteEvent],
    grid: QuantizeGrid,
    strength: Double,
    swing: Double,
    ppq: Int
) -> [MIDINoteEvent]? {
    let gridTicks = grid.ticks(ppq: ppq)
    guard gridTicks > 0, strength.isFinite, swing.isFinite else { return nil }
    let (appliedStrength, appliedSwing) = MIDITransform.boundedQuantization(strength: strength, swing: swing)
    guard appliedStrength > 0 else { return notes }

    var result: [MIDINoteEvent] = []
    result.reserveCapacity(notes.count)
    for note in notes {
        let gridIndex = roundedQuotient(note.startTicks, divisor: gridTicks)
        let (baseTarget, baseOverflow) = gridIndex.multipliedReportingOverflow(by: gridTicks)
        guard !baseOverflow else { return nil }

        let swingFactor = gridIndex % 2 == 0 ? 0 : appliedSwing / 2
        guard let swingOffset = scaledTicks(gridTicks, by: swingFactor) else { return nil }
        let (swungTarget, swingOverflow) = baseTarget.addingReportingOverflow(swingOffset)
        guard !swingOverflow else { return nil }

        if appliedStrength == 1 {
            result.append(replacing(note, startTicks: swungTarget))
            continue
        }

        // Convert only the grid-relative displacement. Absolute ticks may exceed
        // Double's exact integer range even when the displacement is one tick.
        let (delta, overflow) = swungTarget.subtractingReportingOverflow(note.startTicks)
        guard !overflow else { return nil }
        // Round ties away from zero in the final position, not the displacement.
        let towardZero = swungTarget.magnitude < note.startTicks.magnitude
        guard let ticks = scaledTicks(delta, by: appliedStrength, tiesTowardZero: towardZero) else { return nil }
        let (start, startOverflow) = note.startTicks.addingReportingOverflow(ticks)
        guard !startOverflow else { return nil }
        result.append(replacing(note, startTicks: start))
    }
    return result
}

private func roundedQuotient(_ value: Int64, divisor: Int64) -> Int64 {
    let quotient = value / divisor
    let remainder = value % divisor
    let threshold = divisor / 2 + divisor % 2
    guard abs(remainder) >= threshold else { return quotient }
    return quotient + (value >= 0 ? 1 : -1)
}

private func scaledTicks(_ ticks: Int64, by factor: Double, tiesTowardZero: Bool = false) -> Int64? {
    if factor == 1 { return ticks }
    if factor == -1 { return ticks == .min ? nil : -ticks }
    guard abs(factor) < 1 else { return nil }
    // Even the largest tick magnitude times a factor below 2^-64 is under half a tick.
    guard abs(factor) >= 0x1p-64 else { return 0 }

    // The exact binary fraction is significand / 2^shift. Its product with
    // a tick magnitude fits in two words, including every odd tick above 2^53.
    let shift = Double.significandBitCount - factor.exponent
    let significand = factor.significandBitPattern | (UInt64(1) << Double.significandBitCount)
    let product = ticks.magnitude.multipliedFullWidth(by: significand)
    // Keep one fractional bit. An exact half tick has its lowest set bit
    // here. Count trailing zeros in the two factors to locate that bit.
    let drop = shift - 1
    let doubled: UInt64
    if drop >= 64 {
        doubled = product.high >> (drop - 64)
    } else {
        doubled = (product.high << (64 - drop)) | (product.low >> drop)
    }
    let exactTie = ticks.magnitude.trailingZeroBitCount + significand.trailingZeroBitCount == drop
    let roundUp = !doubled.isMultiple(of: 2) && !(tiesTowardZero && exactTie)
    let magnitude = (doubled >> 1) + (roundUp ? 1 : 0)
    let negative = (ticks < 0) != (factor < 0)
    guard let rounded = Int64(exactly: magnitude) else { return nil }
    return negative ? -rounded : rounded
}

private func deterministicWord(seed: UInt64, index: Int, lane: UInt64) -> UInt64 {
    var word = seed &+ UInt64(index) &* 0x9E37_79B9_7F4A_7C15 &+ lane
    word = (word ^ (word >> 30)) &* 0xBF58_476D_1CE4_E5B9
    word = (word ^ (word >> 27)) &* 0x94D0_49BB_1331_11EB
    return word ^ (word >> 31)
}

private func symmetricOffset(limit: Int, random: UInt64) -> Int64 {
    let magnitude = UInt64(limit)
    guard magnitude > 0 else { return 0 }
    return Int64(random % (magnitude * 2 + 1)) - Int64(magnitude)
}

private func midiPitch(_ value: Int) -> UInt8 {
    UInt8(min(max(value, 0), 127))
}

private func midiVelocity(_ value: Int) -> UInt8 {
    UInt8(min(max(value, 1), 127))
}

private func replacing(
    _ note: MIDINoteEvent,
    pitch: UInt8? = nil,
    startTicks: Int64? = nil,
    velocity: UInt8? = nil
) -> MIDINoteEvent {
    MIDINoteEvent(
        pitch: pitch ?? note.pitch,
        startTicks: startTicks ?? note.startTicks,
        durationTicks: note.durationTicks,
        velocity: velocity ?? note.velocity,
        channel: note.channel
    )
}
