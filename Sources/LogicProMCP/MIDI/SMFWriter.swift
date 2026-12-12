import Foundation

enum SMFWriterError: Error {
    case emptyEvents
    case invalidPitch(UInt8)
    case invalidVelocity(UInt8)
    case tickOutOfRange(Int)
}

struct SMFWriter {
    struct NoteEvent {
        let pitch: UInt8
        let offsetTicks: Int
        let durationTicks: Int
        let velocity: UInt8
        let channel: UInt8
    }

    static func generate(
        events: [NoteEvent],
        bar: Int = 1,
        tempo: Double,
        timeSignature: (numerator: Int, denominator: Int),
        ticksPerQuarter: Int = 480
    ) throws -> Data {
        guard !events.isEmpty else { throw SMFWriterError.emptyEvents }
        for e in events {
            guard e.pitch <= 127 else { throw SMFWriterError.invalidPitch(e.pitch) }
            guard e.velocity <= 127 else { throw SMFWriterError.invalidVelocity(e.velocity) }
        }

        // A "beat" in SMF is the note value the denominator names, not a fixed
        // quarter. ticksPerQuarter counts a quarter (denominator 4), so a beat
        // is ticksPerQuarter * 4 / denominator (an 8th = tpq/2 in 6/8).
        // Multiplying the bar offset by ticksPerQuarter directly assumed 4/4 and
        // placed 6/8 bars 2× too far. Guard denominator ≤ 0 (invalid input would
        // divide-by-zero) by falling back to 4, matching the meta-event default.
        let denominator = timeSignature.denominator > 0 ? timeSignature.denominator : 4
        let ticksPerBeat = ticksPerQuarter * 4 / denominator
        let barOffsetTicks = (bar - 1) * timeSignature.numerator * ticksPerBeat

        var track = Data()
        track.append(tempoMetaEvent(bpm: tempo))
        track.append(timeSignatureMetaEvent(numerator: timeSignature.numerator, denominator: timeSignature.denominator))

        // Logic Pro's MIDI File import silently STRIPS leading empty delta
        // before the first channel event — meaning a SMF where note-on is at
        // tick 17280 gets placed at bar 1 of a new region regardless of the
        // intended bar offset. Workaround: emit a harmless channel event at
        // tick 0 (CC#110 value 0 on channel 0, an undefined/unused MIDI CC
        // that has no audible or UI side effects on any standard instrument)
        // so Logic preserves the full tick timeline. The region will span
        // from bar 1 through the last note, with the caller's notes landing
        // precisely at their encoded tick positions inside the region.
        // The padding goes on the earliest note's channel: Logic's import splits
        // a file by channel, so a channel-1 padding under notes on another
        // channel became a second, note-less track of its own.
        if barOffsetTicks > 0 {
            let first = events.min { ($0.offsetTicks, $0.channel) < ($1.offsetTicks, $1.channel) }
            let channel = (first?.channel ?? 0) & 0x0F
            track.append(contentsOf: [0x00, 0xB0 | channel, 0x6E, 0x00])
        }

        let midiEvents = buildMIDIEvents(events: events, barOffset: barOffsetTicks)
        // #1692: an SMF delta is at most 28 bits. A longer one was read back by Logic as a region
        // ending at bar 2 (record_sequence bar 999999, 2026-12-12), so refuse instead of writing it.
        var lastTick = 0
        for event in midiEvents {
            let delta = max(0, event.tick - lastTick)
            guard delta <= 0x0FFF_FFFF else { throw SMFWriterError.tickOutOfRange(event.tick) }
            track.append(contentsOf: encodeVLQ(delta))
            track.append(contentsOf: event.bytes)
            lastTick = event.tick
        }

        let endDelta = 0
        track.append(contentsOf: encodeVLQ(endDelta))
        track.append(contentsOf: [0xFF, 0x2F, 0x00])

        var data = Data()
        data.append(header(ticksPerQuarter: ticksPerQuarter))
        data.append(trackChunk(track))
        return data
    }

    static func msToTicks(
        offsetMs: Int,
        durationMs: Int,
        tempo: Double,
        ticksPerQuarter: Int = 480
    ) -> (offsetTicks: Int, durationTicks: Int) {
        let ticksPerMs = tempo * Double(ticksPerQuarter) / 60000.0
        let offset = Int((Double(offsetMs) * ticksPerMs) + 0.5)
        let duration = max(1, Int((Double(durationMs) * ticksPerMs) + 0.5))
        return (offset, duration)
    }

    // MARK: - Private

    private struct TimedMIDIEvent: Comparable {
        let tick: Int
        let bytes: [UInt8]
        let isNoteOff: Bool

        static func < (lhs: TimedMIDIEvent, rhs: TimedMIDIEvent) -> Bool {
            if lhs.tick != rhs.tick { return lhs.tick < rhs.tick }
            if lhs.isNoteOff != rhs.isNoteOff { return lhs.isNoteOff }
            return false
        }
    }

    private static func buildMIDIEvents(events: [NoteEvent], barOffset: Int) -> [TimedMIDIEvent] {
        var midi: [TimedMIDIEvent] = []
        for e in events {
            let onTick = barOffset + e.offsetTicks
            let offTick = onTick + e.durationTicks
            let status: UInt8 = 0x90 | (e.channel & 0x0F)
            midi.append(TimedMIDIEvent(tick: onTick, bytes: [status, e.pitch, e.velocity], isNoteOff: false))
            midi.append(TimedMIDIEvent(tick: offTick, bytes: [status, e.pitch, 0x00], isNoteOff: true))
        }
        return midi.sorted()
    }

    /// The first track owns the conductor. Each subsequent track is one
    /// independently editable strip. Validate the exact emitted byte stream
    /// through the same parser as readback, including running status.
    static func generatePerformance(_ score: SMFReader.Performance) throws -> Data {
        guard score.format == 1, (1...0x7fff).contains(score.ticksPerQuarter),
              (2...0xffff).contains(score.tracks.count) else { throw SMFReaderError.malformedHeader }
        var result = header(ticksPerQuarter: score.ticksPerQuarter, trackCount: score.tracks.count)
        var names: Set<String> = []
        for (index, track) in score.tracks.enumerated() {
            var chunk = Data()
            var previous = 0
            var hasName = false
            var hasTempo = false
            var hasMeter = false
            for event in track {
                guard event.tick >= previous, event.tick - previous <= 0x0fff_ffff,
                      let status = event.bytes.first else { throw SMFReaderError.malformedEvent }
                if status == 0xff {
                    guard event.bytes.count >= 3 else { throw SMFReaderError.malformedEvent }
                    let type = event.bytes[1]
                    if type == 0x51 || type == 0x58 {
                        guard index == 0 else { throw SMFReaderError.malformedEvent }
                        if event.tick == 0 {
                            if type == 0x51 { hasTempo = true } else { hasMeter = true }
                        }
                    }
                    if type == 0x03 {
                        let nameBytes = event.bytes.dropFirst(3)
                        guard event.tick == 0, !hasName, (1...127).contains(nameBytes.count),
                              Int(event.bytes[2]) == nameBytes.count,
                              nameBytes.allSatisfy({ (32...126).contains($0) }),
                              let name = String(bytes: nameBytes, encoding: .ascii),
                              name.trimmingCharacters(in: .whitespaces) == name,
                              names.insert(name.lowercased()).inserted else {
                            throw SMFReaderError.malformedEvent
                        }
                        hasName = true
                    }
                } else {
                    // The host binds each voice explicitly. A program change
                    // or opaque SysEx must never select a patch on import.
                    guard index > 0, hasName, status < 0xf0, status & 0xf0 != 0xc0 else {
                        throw SMFReaderError.malformedEvent
                    }
                }
                chunk.append(contentsOf: encodeVLQ(event.tick - previous))
                chunk.append(contentsOf: event.bytes)
                previous = event.tick
            }
            guard index == 0 ? (hasTempo && hasMeter) : hasName,
                  chunk.count <= Int(UInt32.max) else { throw SMFReaderError.malformedEvent }
            result.append(trackChunk(chunk))
        }
        guard try SMFReader.parsePerformance(result) == score else { throw SMFReaderError.malformedEvent }
        return result
    }

    private static func header(ticksPerQuarter: Int, trackCount: Int = 1) -> Data {
        var d = Data()
        d.append(contentsOf: [0x4D, 0x54, 0x68, 0x64]) // MThd
        d.append(contentsOf: uint32BE(6))                 // length
        d.append(contentsOf: uint16BE(trackCount == 1 ? 0 : 1))
        d.append(contentsOf: uint16BE(trackCount))
        d.append(contentsOf: uint16BE(ticksPerQuarter))   // division
        return d
    }

    private static func trackChunk(_ trackData: Data) -> Data {
        var d = Data()
        d.append(contentsOf: [0x4D, 0x54, 0x72, 0x6B]) // MTrk
        d.append(contentsOf: uint32BE(trackData.count))
        d.append(trackData)
        return d
    }

    private static func tempoMetaEvent(bpm: Double) -> Data {
        // Guard bpm ≤ 0 / NaN / ∞: Int(60_000_000 / bpm) would trap (Int(∞) and
        // Int(NaN) are runtime traps) on invalid input. Fall back to the MIDI
        // default 120 BPM; valid tempos are unaffected (byte-identical output).
        let safeBPM = (bpm.isFinite && bpm > 0) ? bpm : 120.0
        let microsPerQuarter = Int(60_000_000.0 / safeBPM)
        var d = Data()
        d.append(contentsOf: encodeVLQ(0)) // delta time 0
        d.append(0xFF)
        d.append(0x51)
        d.append(0x03)
        d.append(UInt8((microsPerQuarter >> 16) & 0xFF))
        d.append(UInt8((microsPerQuarter >> 8) & 0xFF))
        d.append(UInt8(microsPerQuarter & 0xFF))
        return d
    }

    private static func timeSignatureMetaEvent(numerator: Int, denominator: Int) -> Data {
        let denomLog2: UInt8
        switch denominator {
        case 1: denomLog2 = 0
        case 2: denomLog2 = 1
        case 4: denomLog2 = 2
        case 8: denomLog2 = 3
        case 16: denomLog2 = 4
        default: denomLog2 = 2
        }
        var d = Data()
        d.append(contentsOf: encodeVLQ(0)) // delta time 0
        d.append(0xFF)
        d.append(0x58)
        d.append(0x04)
        d.append(UInt8(clamping: numerator))  // UInt8(numerator) traps for >255 / <0
        d.append(denomLog2)
        d.append(0x18) // 24 MIDI clocks per metronome click
        d.append(0x08) // 8 thirty-second notes per quarter
        return d
    }

    static func encodeVLQ(_ value: Int) -> [UInt8] {
        guard value >= 0 else { return [0] }
        if value == 0 { return [0x00] }
        var v = value
        var result: [UInt8] = []
        result.append(UInt8(v & 0x7F))
        v >>= 7
        while v > 0 {
            result.append(UInt8((v & 0x7F) | 0x80))
            v >>= 7
        }
        return result.reversed()
    }

    private static func uint16BE(_ value: Int) -> [UInt8] {
        [UInt8((value >> 8) & 0xFF), UInt8(value & 0xFF)]
    }

    private static func uint32BE(_ value: Int) -> [UInt8] {
        [
            UInt8((value >> 24) & 0xFF),
            UInt8((value >> 16) & 0xFF),
            UInt8((value >> 8) & 0xFF),
            UInt8(value & 0xFF),
        ]
    }
}
