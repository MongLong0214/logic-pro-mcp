import Foundation

// #1906 phase 1 (WP1): pure readers for what Logic draws on the Mackie Control surface — the LCD
// track-name cells, the ten-digit time display and the transport button LEDs. No I/O here; the
// MCU channel feeds them from its feedback stream and decides what a reading proves.

/// Whether an MCU LCD name cell can be the track the caller named.
///
/// Logic draws each strip's name into a seven-character cell (six characters and a separator on
/// most rows). A name that does not fit is cut, and Logic may also abbreviate it by dropping
/// characters, so a cell is compatible with a name when it is the name itself, a prefix of it,
/// or the name with characters left out (same first character, the rest in order). Anything else
/// is a different track.
enum MCULCDIdentity: Equatable, Sendable {
    /// The cell is compatible with the name and no other visible cell is.
    case match
    /// The cell is compatible, but so is another visible strip's cell (duplicate or colliding
    /// names). The LCD cannot tell them apart; another proof (the Select probe) must.
    case ambiguous
    /// The cell names something else: the strip is not this track.
    case mismatch(observed: String)
    /// The row was never drawn, the cell is blank, or the name could not be read.
    case unavailable

    var wireValue: String {
        switch self {
        case .match: return "match"
        case .ambiguous: return "ambiguous"
        case .mismatch: return "mismatch"
        case .unavailable: return "unavailable"
        }
    }

    static func verdict(trackName: String?, cells: [String], strip: Int) -> MCULCDIdentity {
        guard let rawName = trackName else { return .unavailable }
        let name = lcdProjection(rawName)
        guard !name.isEmpty, cells.indices.contains(strip) else { return .unavailable }
        let cell = cells[strip].trimmingCharacters(in: .whitespaces)
        guard !cell.isEmpty else { return .unavailable }
        guard cellCanShow(cell, name: name) else { return .mismatch(observed: cell) }
        let others = cells.indices.filter { $0 != strip }.filter {
            let other = cells[$0].trimmingCharacters(in: .whitespaces)
            return !other.isEmpty && cellCanShow(other, name: name)
        }
        return others.isEmpty ? .match : .ambiguous
    }

    /// Whether only the cell of `strip` differs between two rows, with another name beside it to hold on to. After a
    /// fader of a new folder was moved, Logic writes "Volume" over its name for a while (live 2026-12-31). The other
    /// seven cells then still say that the surface shows the same strips.
    static func onlyCellChanged(from held: [String], to row: [String], strip: Int) -> Bool {
        let blank = { (cell: String) in cell.allSatisfy { $0 == " " } }
        guard held.count == row.count, held.indices.contains(strip), !blank(row[strip]) else { return false }
        let others = held.indices.filter { $0 != strip }
        return others.contains { !blank(held[$0]) } && others.allSatisfy { held[$0] == row[$0] }
    }

    /// The MCU LCD is 7-bit ASCII. Logic drops characters it cannot draw, so a Korean
    /// default name "오디오 1" reaches the cell as "1" (live 2026-12-19). Identity compares
    /// against the name as the LCD can carry it; a name with nothing drawable is unavailable.
    static func lcdProjection(_ name: String) -> String {
        let drawable = String(name.unicodeScalars.filter { $0.isASCII && $0.value >= 0x20 && $0.value < 0x7F }
            .map(Character.init))
        return drawable.split(separator: " ", omittingEmptySubsequences: true).joined(separator: " ")
    }

    /// True when `cell` is how Logic could draw `name` in a seven-character cell.
    static func cellCanShow(_ cell: String, name: String) -> Bool {
        let cellChars = Array(cell)
        let nameChars = Array(name)
        guard cellChars.count <= 7, !cellChars.isEmpty else { return false }
        if cell == name { return true }
        if nameChars.count > cellChars.count, Array(nameChars.prefix(cellChars.count)) == cellChars {
            return true
        }
        // Abbreviation by deletion: same first character, the cell's characters in order.
        guard nameChars.first == cellChars.first else { return false }
        var i = 0
        for ch in nameChars where i < cellChars.count && ch == cellChars[i] { i += 1 }
        return i == cellChars.count
    }
}

/// The ten-digit time display Logic sends to a Mackie Control (CC 0x40..0x49, CC 0x40 the
/// rightmost digit). In Beats mode it reads bars(3) beats(2) divisions(2) ticks(3); in SMPTE mode
/// hours(3) minutes(2) seconds(2) frames(3). Which mode is shown is the SMPTE / BEATS LED pair.
struct MCUTimeDisplay: Equatable, Sendable {
    enum Mode: String, Sendable { case beats, smpte }

    /// Left to right, ten characters; a digit never drawn is a space.
    private(set) var digits: [Character] = Array(repeating: " ", count: 10)
    /// How many digit writes have arrived since the last reset. Zero means cold.
    private(set) var writes: UInt64 = 0
    var mode: Mode?

    /// Applies one CC 0x40..0x49 write. Returns false for a CC outside the display.
    @discardableResult
    mutating func apply(cc: UInt8, value: UInt8) -> Bool {
        guard (0x40...0x49).contains(cc) else { return false }
        let fromRight = Int(cc - 0x40)
        digits[9 - fromRight] = Self.character(value)
        writes &+= 1
        return true
    }

    /// The Mackie 7-segment code: the low six bits are ASCII 0x40..0x7F folded onto 0x00..0x3F
    /// (codes 0x20..0x3F are the ASCII characters themselves). Bit 6 is the decimal point.
    static func character(_ value: UInt8) -> Character {
        let code = value & 0x3F
        let ascii = code < 0x20 ? code + 0x40 : code
        return Character(UnicodeScalar(ascii))
    }

    private func field(_ range: Range<Int>) -> Int? {
        let text = String(digits[range]).trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty else { return nil }
        return Int(text)
    }

    /// Bar, beat, division, tick — only in Beats mode and only when every field is drawn.
    var musicalPosition: [Int]? {
        guard mode == .beats, writes > 0,
              let bar = field(0..<3), let beat = field(3..<5),
              let division = field(5..<7), let tick = field(7..<10) else { return nil }
        return [bar, beat, division, tick]
    }

    /// Hours, minutes, seconds, frames — only in SMPTE mode and only when every field is drawn.
    /// The frame field is three digits wide; only its first two are compared, the third is not
    /// measured on Logic 13 (live checklist).
    var smptePosition: [Int]? {
        guard mode == .smpte, writes > 0,
              let hours = field(0..<3), let minutes = field(3..<5),
              let seconds = field(5..<7), let frames = field(7..<9) else { return nil }
        return [hours, minutes, seconds, frames]
    }
}

/// The transport button LEDs Logic lights on a Mackie Control. Cold (every state nil) until Logic
/// draws one after a (re)connect; a cold LED is never read as off.
struct MCUTransportLEDs: Equatable, Sendable {
    private(set) var cycle: Bool?
    private(set) var click: Bool?
    private(set) var play: Bool?
    private(set) var writes: UInt64 = 0

    mutating func apply(note: UInt8, on: Bool) {
        switch note {
        case MCUProtocol.ButtonFunction.cycle.rawValue: cycle = on
        case MCUProtocol.ButtonFunction.click.rawValue: click = on
        case MCUProtocol.ButtonFunction.play.rawValue: play = on
        default: return
        }
        writes &+= 1
    }

    func state(for command: MCUProtocol.TransportCommand) -> Bool? {
        switch command {
        case .cycle: return cycle
        case .click: return click
        default: return nil
        }
    }
}

/// Parses a `transport.goto_position` request into what the time display can be compared with.
enum MCUGotoTarget: Equatable, Sendable {
    case musical([Int])
    case smpte([Int])

    init?(_ raw: String) {
        let text = raw.trimmingCharacters(in: .whitespaces)
        if text.contains(":") {
            let parts = text.split(separator: ":", omittingEmptySubsequences: false).map { Int($0) }
            guard parts.count == 4, parts.allSatisfy({ $0 != nil }) else { return nil }
            let v = parts.map { $0! }
            guard (0...23).contains(v[0]), (0...59).contains(v[1]), (0...59).contains(v[2]),
                  (0...29).contains(v[3]) else { return nil }
            self = .smpte(v)
        } else {
            let parts = text.split(separator: ".", omittingEmptySubsequences: false).map { Int($0) }
            guard parts.count == 4, parts.allSatisfy({ $0 != nil }) else { return nil }
            let v = parts.map { $0! }
            guard v[0] >= 1, v[1] >= 1, v[2] >= 1, v[3] >= 1 else { return nil }
            self = .musical(v)
        }
    }
}

/// MMC locate time as one ordered number, for bisection. 24 frames a second is used because frames
/// 0..23 are valid at every SMPTE rate Logic offers; at 25 and 30 fps the frames above 23 are never
/// sent, so a position that only they reach is not found and the seek gives up (honest fallback).
struct MMCLocateTime: Equatable, Sendable, Comparable {
    static let framesPerSecond = 24
    static let subframesPerFrame = 100
    static let max = MMCLocateTime(index: 24 * 3600 * framesPerSecond * subframesPerFrame - 1)

    let index: Int

    init(index: Int) { self.index = Swift.max(0, Swift.min(index, 24 * 3600 * Self.framesPerSecond * Self.subframesPerFrame - 1)) }

    init(hours: Int, minutes: Int, seconds: Int, frames: Int, subframes: Int = 0) {
        let totalSeconds = (hours * 60 + minutes) * 60 + seconds
        self.init(index: (totalSeconds * Self.framesPerSecond + frames) * Self.subframesPerFrame + subframes)
    }

    var components: (hours: UInt8, minutes: UInt8, seconds: UInt8, frames: UInt8, subframes: UInt8) {
        let subframes = index % Self.subframesPerFrame
        let totalFrames = index / Self.subframesPerFrame
        let frames = totalFrames % Self.framesPerSecond
        let totalSeconds = totalFrames / Self.framesPerSecond
        return (UInt8(totalSeconds / 3600), UInt8((totalSeconds / 60) % 60), UInt8(totalSeconds % 60),
                UInt8(frames), UInt8(subframes))
    }

    /// The MMC LOCATE (target) SysEx for this time, frame-rate bits zero, device 0x7F.
    var sysEx: [UInt8] {
        let c = components
        return MMCCommands.locate(hours: c.hours, minutes: c.minutes, seconds: c.seconds,
                                  frames: c.frames, subframes: c.subframes)
    }

    static func < (lhs: MMCLocateTime, rhs: MMCLocateTime) -> Bool { lhs.index < rhs.index }
}
