import Foundation

extension OfflineProjectEditor {
    /// Region notes are stored from bar 1 (tick 38400, 960 per quarter); the export starts its
    /// file at the region's own start, so tick 38400 becomes 0.
    static let regionOrigin = 38_400
    static let ticksPerQuarter = 960

    /// A format-0 Standard MIDI File of one region's notes, PPQ 960, named after the region.
    static func standardMIDIFile(_ region: LogicProjectData.MIDIRegion) throws -> Data {
        guard region.notes.allSatisfy({ $0.tick >= regionOrigin && $0.length >= 0 }) else {
            throw LogicProjectData.Failure.outOfRange("region \(region.name) holds a note before its start; not exported")
        }
        // (tick, order, bytes): at one tick, note-offs go before note-ons, so a note ending where
        // the next starts closes first; a zero-length note keeps its length 0 and its off after
        // its own on (order 2), or a reader would see the off before the note it ends.
        var events: [(Int, Int, [UInt8])] = []
        for n in region.notes {
            let ch = UInt8(n.channel - 1)
            let on = n.tick - regionOrigin
            events.append((on, 1, [0x90 | ch, UInt8(n.pitch), UInt8(n.velocity)]))
            events.append((on + n.length, n.length == 0 ? 2 : 0, [0x80 | ch, UInt8(n.pitch), 0]))
        }
        events.sort { ($0.0, $0.1) < ($1.0, $1.1) }
        let name = Array(region.name.utf8)
        var track: [UInt8] = [0x00, 0xFF, 0x03] + vlq(name.count) + name
        var last = 0
        for (tick, _, bytes) in events {
            track += vlq(tick - last) + bytes
            last = tick
        }
        track += [0x00, 0xFF, 0x2F, 0x00]
        var out: [UInt8] = Array("MThd".utf8) + be32(6) + [0, 0, 0, 1] + be16(ticksPerQuarter)
        out += Array("MTrk".utf8) + be32(track.count) + track
        return Data(out)
    }

    /// Writes the region's notes to a new `.mid` and reads the file back: success only when every
    /// note (pitch, velocity, channel, start, length) comes back as the project holds it.
    static func exportMIDI(source: String, region: String, destination: String) -> Outcome {
        func refuse(_ error: String, _ hint: String, wrote: Bool = false) -> Outcome {
            Outcome(success: false, json: ["success": false, "verified": false, "state": "C", "error": error, "hint": hint,
                                           "write_attempted": wrote])
        }
        let fm = FileManager.default
        let dest = URL(fileURLWithPath: destination).standardizedFileURL
        guard destination.hasPrefix("/"), dest.pathExtension.lowercased() == "mid", !fm.fileExists(atPath: dest.path),
              fm.fileExists(atPath: dest.deletingLastPathComponent().path) else {
            return refuse("invalid_params", "midi_destination must be a new absolute .mid path in an existing folder")
        }
        let r: LogicProjectData.MIDIRegion
        let file: Data
        do {
            r = try load(URL(fileURLWithPath: source)).region(region)
            file = try standardMIDIFile(r)
            try file.write(to: dest, options: .withoutOverwriting)
        } catch {
            return refuse("invalid_params", "\(error)")
        }
        let want = r.notes.map { "\($0.tick - regionOrigin):\($0.length):\($0.pitch):\($0.velocity):\($0.channel)" }.sorted()
        let got = ((try? SMFReader.parseDocument(Data(contentsOf: dest)))?.notes ?? [])
            .map { "\($0.startTick):\($0.durationTicks):\($0.pitch):\($0.velocity):\($0.channel)" }.sorted()
        guard got == want else {
            return refuse("readback_mismatch", "the written file reads \(got.count) notes, the region holds \(want.count)", wrote: true)
        }
        return Outcome(success: true, json: ["success": true, "verified": true, "state": "A", "write_attempted": true, "path": dest.path,
                                             "region": r.name, "note_count": r.notes.count, "ticks_per_quarter": ticksPerQuarter])
    }

    static func vlq(_ v: Int) -> [UInt8] {
        var v = v, out = [UInt8(v & 0x7F)]
        v >>= 7
        while v > 0 { out.insert(UInt8(v & 0x7F) | 0x80, at: 0); v >>= 7 }
        return out
    }

    static func be32(_ v: Int) -> [UInt8] { [24, 16, 8, 0].map { UInt8((v >> $0) & 0xFF) } }
    static func be16(_ v: Int) -> [UInt8] { [UInt8((v >> 8) & 0xFF), UInt8(v & 0xFF)] }
}
