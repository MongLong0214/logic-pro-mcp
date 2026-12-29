import AVFoundation
import Foundation

struct FlexPitchProof: Equatable, Sendable {
    let region: String
    let number: Int
    let reference: String
    let pitch: Double
    let delta: Double?
    let start: Int
    let count: Int
    let media: String
    var renderUnread: String?

    static func matches(_ before: Double, _ after: Double, pitch: Double, delta: Double) -> Bool {
        let a = 69 + 12 * log2(before / 440), b = 69 + 12 * log2(after / 440)
        return abs(a - pitch) <= 0.15 && abs(b - pitch - delta) <= 0.15 &&
            abs(b - a - delta) <= 0.1 && abs(delta) > 0.2
    }

    static func resolve(_ source: URL, data: LogicProjectData, region: String, reference: String,
                        number: Int?, delta: Double?) throws -> Self {
        let r = try data.regionEntry(region)
        let failure = LogicProjectData.Failure.outOfRange("stale or ambiguous Flex reference; inspect the selected saved region again")
        guard r.kind == .audio, data.audioRegionRecord(entryHead: r.entryHead) != nil else { throw failure }
        let notes = data.flexNotes(entryHead: r.entryHead, regionStart: r.start)
        if let reason = data.flexAnalysisIssue(r, notes: notes) { throw LogicProjectData.Failure.outOfRange(reason) }
        let generation = try FlexPitchLive.generation(source, data: data, region: r)
        let key = data.savedFlexRegion(r)
        let candidates = notes.filter {
            FlexPitchLive.token(generation, data.savedFlexReference(key, note: $0)) == reference
        }
        guard candidates.count == 1, let n = candidates.first, number == nil || number == n.number else { throw failure }
        let audio = try data.flexAudioFile(entryHead: r.entryHead, project: source.path)
        let file = try AVAudioFile(forReading: audio.url)
        let media = try mediaDigest(audio.url)
        func savedOnly(_ reason: String) -> Self {
            Self(region: region, number: n.number, reference: reference, pitch: n.pitch,
                 delta: delta, start: 0, count: 0, media: media, renderUnread: reason)
        }
        guard file.processingFormat.sampleRate == 44100 || file.processingFormat.sampleRate == 48000,
              file.length <= 480000 * 6, !r.muted, !r.looped else {
            return savedOnly("Render needs short 44.1 or 48 kHz audio in an unmuted, unlooped region")
        }
        // A constant tempo binds the measured note interval to the project bounce.
        let rate = file.processingFormat.sampleRate
        let tempo = data.tempo()
        let ticksPerSecond = (tempo?.bpm ?? 0) * 960 / 60
        var start = 0
        let count = Int(Double(n.frames) * 48000 / rate)
        if delta == nil {
            guard tempo?.eventCount == 1, ticksPerSecond >= 1, ticksPerSecond.isFinite,
                  let origin = Int(exactly: (Double(r.start - 38400) * 48000 / ticksPerSecond).rounded()),
                  origin >= 0 else { return savedOnly("Cannot locate the region at constant tempo") }
            return Self(region: region, number: n.number, reference: reference, pitch: n.pitch,
                        delta: nil, start: origin, count: 0, media: media)
        }
        if let delta {
            guard tempo?.eventCount == 1, ticksPerSecond >= 1, ticksPerSecond.isFinite else {
                return savedOnly("Cannot establish one constant tempo for the render interval")
            }
            start = Int((Double(n.tick - 38400) * 48000 / ticksPerSecond).rounded())
            let next = n.at + LogicProjectData.FlexLayout.block
            let ticks = LogicProjectData.u32(data.bytes, next + 12) - (n.tick - r.start)
            let frames = LogicProjectData.u32(data.bytes, next) - n.frame
            guard abs(delta) > 0.2, start >= 0, count >= 16320, count <= 480000 else {
                return savedOnly("Render needs a 0.34–10 second note and a shift over 0.2 semitones")
            }
            guard abs(Double(ticks) / ticksPerSecond - Double(frames) / rate) < 0.002,
                  abs(Double(n.tick - r.start) / ticksPerSecond - Double(n.frame) / rate) < 0.002 else { throw failure }
        }
        return Self(region: region, number: n.number, reference: reference, pitch: n.pitch, delta: delta,
                    start: start + 2400, count: count - 4800, media: media)
    }

    private static func mediaDigest(_ url: URL) throws -> String {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        guard let bytes = try file.read(upToCount: 32_000_001), bytes.count <= 32_000_000 else {
            throw LogicProjectData.Failure.outOfRange("Flex audio exceeds the measurement limit")
        }
        return OfflineOrganize.sha256(Array(bytes))
    }

    func validate(_ source: URL, expected: LogicProjectData) throws {
        try Task.checkCancellation()
        let current = try OfflineProjectEditor.load(source)
        guard current.bytes == expected.bytes,
              try Self.resolve(source, data: current, region: region, reference: reference, number: number, delta: delta) == self
        else { throw LogicProjectData.Failure.outOfRange("stale Flex generation") }
    }

    func checkCopy(_ target: URL, expected: LogicProjectData) throws {
        let actual = try OfflineProjectEditor.load(target)
        let r = try actual.regionEntry(region)
        let audio = try actual.flexAudioFile(entryHead: r.entryHead, project: target.path)
        guard audio.url.resolvingSymlinksInPath().deletingLastPathComponent().path ==
                target.appendingPathComponent("Media/Audio Files").standardizedFileURL.path,
              actual.bytes == expected.bytes, try Self.mediaDigest(audio.url) == media else {
            throw LogicProjectData.Failure.outOfRange("Flex copy or media changed")
        }
    }

    func measure(_ target: URL, expected: LogicProjectData, session: OfflineProjectEditor.Session) async throws -> FlexPitchTone.Render {
        let failure = LogicProjectData.Failure.outOfRange("could not verify the isolated Flex render or close its project")
        try checkCopy(target, expected: expected)
        guard let bounce = session.flexBounce, await session.openDocuments() == [] else { throw failure }
        try Task.checkCancellation()
        guard await session.open(target.path) else {
            _ = await OfflineProjectEditor.abandon(target, session)
            throw failure
        }
        let end = ContinuousClock.now + .seconds(30)
        while !Task.isCancelled, ContinuousClock.now < end, !(await OfflineProjectEditor.isFront(target, session)) {
            await session.sleep(0.25)
        }
        var render: FlexPitchTone.Render?
        if !Task.isCancelled, await OfflineProjectEditor.isFront(target, session) {
            render = await bounce(target.path, start, count)
        }
        let closed = await OfflineProjectEditor.abandon(target, session)
        guard !closed.open, let render else { throw failure }
        if let why = render.unbound {
            throw LogicProjectData.Failure.outOfRange("could not verify the isolated Flex render: \(why)")
        }
        try checkCopy(target, expected: expected)
        try Task.checkCancellation()
        return render
    }
}
