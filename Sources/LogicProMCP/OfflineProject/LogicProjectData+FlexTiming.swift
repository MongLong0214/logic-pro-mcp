import Foundation

/// Moving, resizing, splitting and merging Flex Pitch notes (#305), as Logic 13.0 writes them
/// (24 single edits, each saved, undone and saved again).
///
/// A block's tick is where its source frame sounds, and between two blocks the audio is stretched
/// evenly. Logic's ordinary drag also moves the next note. To edit just one note, pin the ends on
/// either side of a changed start with a plain (00) block. The 04 block that Logic writes when the
/// last note is dragged has no sound: with it a bounce kept the old end, with 00 the end moved (#305).
extension LogicProjectData {
    enum FlexTimingEdit: Equatable {
        case move(by: Int), start(by: Int), end(by: Int)
        /// `project`: the bundle whose audio is measured for the new pitch.
        case split(TimelineEdit.Place, project: String?), merge(project: String?)
    }

    private enum FlexKind { static let end: UInt8 = 0x03, noteEnd: UInt8 = 0x04, plain: UInt8 = 0x00, selected: UInt8 = 0x80 }

    /// A block's place in 1/65536 tick from the region's start.
    private static func flexPosition(_ b: [UInt8]) -> Int { Int(Int32(bitPattern: UInt32(u32(b, FlexLayout.tick)))) << 16 | u16(b, FlexLayout.tick - 2) }

    private static func setFlexPosition(_ b: inout [UInt8], _ p: Int) {
        put32(&b, FlexLayout.tick, p >> 16)
        b[FlexLayout.tick - 2] = UInt8(p & 0xFF); b[FlexLayout.tick - 1] = UInt8((p >> 8) & 0xFF)
    }

    mutating func changeFlexTiming(_ which: String, note number: Int, _ edit: FlexTimingEdit, pitch measured: ((_ frame: Int, _ frames: Int, _ near: Double) throws -> Double)? = nil) throws {
        typealias F = FlexLayout
        let r = try regionEntry(which)
        guard r.kind == .audio else { throw Failure.outOfRange("region \(which) is not an audio region; Flex Pitch belongs to audio") }
        let first = r.entryHead + 16 * (1 + F.entryLines)
        var blocks: [[UInt8]] = [], at = first
        while at + F.block <= bytes.count, bytes[at + 7] == F.mark { blocks.append(Array(bytes[at..<(at + F.block)])); at += F.block }
        func isNote(_ b: [UInt8]) -> Bool { b[5] & F.note != 0 && Self.u32(b, F.length) > 0 }
        func kind(_ b: [UInt8]) -> UInt8 { b[6] & ~FlexKind.selected }
        // An 04 has no effect on the sound, so no place may be measured from it.
        blocks.removeAll { !isNote($0) && kind($0) == FlexKind.noteEnd }
        let notes = blocks.indices.filter { isNote(blocks[$0]) }
        guard !notes.isEmpty else {
            throw Failure.outOfRange("region \(which) has no analysed Flex Pitch notes; turn on Flex Pitch for its track in Logic, wait for the analysis and save")
        }
        guard number >= 1, number <= notes.count else { throw Failure.outOfRange("region \(which) has no Flex Pitch note \(number); it has \(notes.count)") }
        let k = notes[number - 1], place = blocks.map(Self.flexPosition), frame = blocks.map { Self.u32($0, F.frame) }
        // Only lists whose sound was measured: notes, the plain (00) marks set below, the region's end last (03, or 00 once it was moved).
        var heardEnd = 0
        for i in blocks.indices.dropLast() {
            if isNote(blocks[i]) { heardEnd = frame[i] + Self.u32(blocks[i], F.length) }
            guard kind(blocks[i]) == FlexKind.plain,
                  isNote(blocks[i]) || i > 0 && isNote(blocks[i - 1]) && frame[i] == heardEnd
                    || isNote(blocks[i + 1]) && frame[i] == F.hold(frame[i + 1], after: heardEnd) else {
                throw Failure.outOfRange("region \(which) holds flex markers that are not Flex Pitch notes; their timing is not edited")
            }
        }
        guard !isNote(blocks[blocks.count - 1]), [FlexKind.end, FlexKind.plain].contains(kind(blocks[blocks.count - 1])),
              zip(place, place.dropFirst()).allSatisfy({ $0 < $1 }), zip(frame, frame.dropFirst()).allSatisfy({ $0 < $1 }) else {
            throw Failure.outOfRange("region \(which) holds flex markers that are not Flex Pitch notes; their timing is not edited")
        }
        let next = k + 1, last = blocks.count - 1, tickUnit = 1 << 16
        let endFrame = frame[k] + Self.u32(blocks[k], F.length)
        guard endFrame <= frame[next] else { throw Failure.outOfRange("Flex Pitch note \(number) overlaps the next marker; its timing is not edited") }
        let slope = Double(place[next] - place[k]) / Double(frame[next] - frame[k])
        let endPlace = place[k] + Int((Double(endFrame - frame[k]) * slope).rounded())

        /// Refuses a block that would reach one of its neighbours; Logic stops a drag one tick before them.
        func check(_ p: Int, after low: Int?, before high: Int?, _ what: String) throws {
            guard p >= low.map({ $0 + tickUnit }) ?? 0 else {
                throw Failure.outOfRange("\(what) of Flex Pitch note \(number) would lie \(low == nil ? "before the region" : "on or before the marker before it")")
            }
            guard high.map({ p <= $0 - tickUnit }) ?? true else { throw Failure.outOfRange("\(what) of Flex Pitch note \(number) would reach the next note or the region's end") }
        }
        func anchor(_ source: Int, _ position: Int) -> [UInt8] {
            var mark = [UInt8](repeating: 0, count: F.block)
            Self.put32(&mark, F.frame, source)
            mark[7] = F.mark
            for line in 1..<F.blockLines { mark[16 * line + 7] = 0x88 }
            Self.setFlexPosition(&mark, position)
            return mark
        }
        /// Where a source frame sounds now.
        func heard(_ f: Int) -> Int {
            let after = frame.firstIndex { $0 >= f } ?? last
            let (f0, p0) = after == 0 ? (0, 0) : (frame[after - 1], place[after - 1])
            return p0 + Int((Double(place[after] - p0) * Double(f - f0) / Double(frame[after] - f0)).rounded())
        }
        let previous = number > 1 ? notes[number - 2] : nil, following = number < notes.count ? notes[number] : last
        /// Moves the note's start and end and nothing else. A plain mark holds each end. A second one shortly before
        /// an attack keeps the original speed up to it: without that, 13 frames of -100 dBFS came 3 ms before the
        /// next note, which no drag in Logic's own editor leaves, and that note began up to 4 ms early (#305).
        func shift(start: Int, end: Int) throws {
            let to = place[k] + start * tickUnit, stop = endPlace + end * tickUnit
            let previousEnd = previous.map { frame[$0] + Self.u32(blocks[$0], F.length) }
            if start != 0 {
                if previousEnd == frame[k] { throw Failure.outOfRange("Flex Pitch note \(number) shares its start with the preceding end") }
                try check(to, after: previousEnd.map(heard), before: end == 0 ? endPlace : nil, "the start")
            }
            if end != 0 {
                if endFrame == frame[following] { throw Failure.outOfRange("Flex Pitch note \(number) shares its end marker with the next start") }
                try check(stop, after: to, before: place[following], "the end")
            }
            var list = Array(blocks[..<k]), note = blocks[k]
            Self.setFlexPosition(&note, to)
            if start != 0 {
                list = previous.map { Array(blocks[...$0]) } ?? []
                let low = previousEnd.map(heard) ?? 0
                if let previousEnd { list.append(anchor(previousEnd, low)) }
                if let f = F.hold(frame[k], after: previousEnd ?? 0) {
                    let p = heard(f) + start * tickUnit
                    if p >= low + tickUnit { list.append(anchor(f, p)) }
                }
            }
            list.append(note)
            if endFrame < frame[following] {
                list.append(anchor(endFrame, stop))
                if following < last, let f = F.hold(frame[following], after: endFrame), heard(f) >= stop + tickUnit {
                    list.append(anchor(f, heard(f)))
                }
            }
            blocks = list + blocks[following...]
        }
        switch edit {
        case .move(let by):
            guard by != 0 else { throw Failure.outOfRange("flex_move needs a distance other than 0") }
            try shift(start: by, end: by)
        case .start(let by):
            guard by != 0 else { throw Failure.outOfRange("flex_resize needs a distance other than 0") }
            try shift(start: by, end: 0)
        case .end(let by):
            guard by != 0 else { throw Failure.outOfRange("flex_resize needs a distance other than 0") }
            try shift(start: 0, end: by)
        case let .split(where_, project):
            let p = (try where_.position(in: self) - r.start) * tickUnit
            guard p >= place[k] + tickUnit, p <= endPlace - tickUnit else { throw Failure.outOfRange("the split at tick \(p / tickUnit + r.start) is not inside Flex Pitch note \(number), which sounds from tick \(place[k] / tickUnit + r.start) to \(endPlace / tickUnit + r.start)") }
            let cut = frame[k] + Int(Double(p - place[k]) / slope)
            guard cut > frame[k], cut < endFrame else { throw Failure.outOfRange("the split leaves an empty part of Flex Pitch note \(number)") }
            var second = blocks[k]
            second[6] = FlexKind.plain
            second[5] &= ~F.near                                                // Logic leaves it on the first half alone,
            for line in 2..<F.blockLines { second[16 * line + 6] = 0 }          // with the byte it keeps in these lines
            Self.put32(&second, F.frame, cut)
            Self.setFlexPosition(&second, p)
            Self.put32(&second, F.length, endFrame - cut)
            for field in [F.correction, F.vibrato, F.driftIn, F.formant, F.driftOut] { Self.put32(&second, field, 0) }   // Logic copies gain and shift alone
            Self.put32(&blocks[k], F.length, cut - frame[k])
            let near = Self.float(blocks[k], F.detected)
            func pitch(_ start: Int, _ frames: Int) throws -> Double {
                if let measured { return try measured(start, frames, near) }
                let audio = try flexAudioFile(entryHead: r.entryHead, project: project)
                let sound = try OfflineFlexAudio.samples(audio.url, start: audio.offset + start, frames: frames)
                guard let p = OfflineFlexAudio.pitch(sound.samples, rate: sound.rate, near: near) else {
                    throw Failure.outOfRange("no pitch was found in one half of Flex Pitch note \(number); it is too short or not voiced there")
                }
                return p
            }
            Self.put32(&blocks[k], F.detected, Int(Float(try pitch(frame[k], cut - frame[k])).bitPattern))
            Self.put32(&second, F.detected, Int(Float(try pitch(cut, endFrame - cut)).bitPattern))
            blocks.insert(second, at: next)
        case .merge(let project):
            guard number < notes.count else { throw Failure.outOfRange("Flex Pitch note \(number) is the last one; flex_merge joins a note with the one after it") }
            let other = notes[number]
            guard other == next else { throw Failure.outOfRange("a marker lies between Flex Pitch notes \(number) and \(number + 1); Logic's result for that is not known") }
            let long = frame[other] + Self.u32(blocks[other], F.length) - frame[k]
            func pitch() throws -> Double {
                if let measured { return try measured(frame[k], long, Self.float(blocks[k], F.detected)) }
                let audio = try flexAudioFile(entryHead: r.entryHead, project: project)
                let gap = (endFrame - frame[k])..<(frame[other] - frame[k])
                let sound = try OfflineFlexAudio.samples(audio.url, start: audio.offset + frame[k], frames: long,
                                                         mergeGap: gap, near: blocks[k][5] & F.near != 0)
                guard let p = OfflineFlexAudio.mergedPitch(sound.samples, rate: sound.rate, span: sound.span) else {
                    throw Failure.outOfRange("the pitch of the merged Flex Pitch notes could not be measured")
                }
                return p
            }
            Self.put32(&blocks[k], F.detected, Int(Float(try pitch()).bitPattern))
            Self.put32(&blocks[k], F.length, long)
            blocks[k][5] = blocks[k][5] & ~F.near | blocks[other][5] & F.near
            blocks.remove(at: other)
        }
        guard let song = songContainer(), first >= song.events.payload, at <= song.events.end else { throw Failure.unknownRegion(which) }
        let payload = Array(bytes[song.events.payload..<first]) + blocks.flatMap { $0 } + Array(bytes[at..<song.events.end])
        self = try replacingPayload(of: song.events, with: payload)
    }
}
