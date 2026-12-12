import Foundation
import Testing
@testable import LogicProMCP

struct SMFPerformanceTests {
    private typealias E = SMFReader.Event
    private let conductor: [E] = [
        E(tick: 0, bytes: [255,81,3,7,161,32]),
        E(tick: 0, bytes: [255,88,4,4,2,24,8]),
        E(tick: 7680, bytes: [255,81,3,9,39,192]),
        E(tick: 7680, bytes: [255,88,4,6,3,24,8]),
        E(tick: 10560, bytes: [255,47,0])
    ]
    private let part: [E] = [
        E(tick: 0, bytes: [255,3,1,65]),
        E(tick: 0, bytes: [176,11,107]),
        E(tick: 0, bytes: [11,107]),
        E(tick: 2880, bytes: [144,61,91]),
        E(tick: 2880, bytes: [61,91]),
        E(tick: 3100, bytes: [224,31,71]),
        E(tick: 3700, bytes: [176,64,127]),
        E(tick: 3840, bytes: [128,61,37]),
        E(tick: 3840, bytes: [61,38]),
        E(tick: 3840, bytes: [144,61,87]),
        E(tick: 4560, bytes: [61,0]),
        E(tick: 4640, bytes: [176,64,0]),
        E(tick: 10560, bytes: [255,47,0])
    ]

    @Test func preservesWireOrderAndDuplicateNotes() throws {
        let score = SMFReader.Performance(format: 1, ticksPerQuarter: 960, tracks: [conductor, part])
        let data = try SMFWriter.generatePerformance(score)
        #expect(try SMFReader.parsePerformance(data) == score)
        let timeline = try SMFReader.parseDocument(data)
        #expect(timeline.notes.count == 3)
        #expect(timeline.notes[0] == timeline.notes[1])
        #expect(timeline.notes[1].endTick == timeline.notes[2].startTick)
        let observed = TempoMapSnapshot(
            events: [.init(tick: 0, bpm: 120), .init(tick: 3840, bpm: 100)],
            timeSignatures: [.init(tick: 0, numerator: 4, denominator: 4),
                             .init(tick: 3840, numerator: 6, denominator: 8)],
            ppq: 480, complete: true, partialReason: nil)
        #expect(try ScoreReadback.compareTempo(observed, in: timeline) == .equalUnverified)
        let wrong = TempoMapSnapshot(events: observed.events, timeSignatures: observed.timeSignatures,
                                     ppq: 960, complete: true, partialReason: nil)
        #expect(throws: ScoreReadback.Failure.conductorMismatch) {
            _ = try ScoreReadback.compareTempo(wrong, in: timeline)
        }
    }

    @Test(arguments: [true, false])
    func conflictingConductorCannotVerifyItself(tempo: Bool) throws {
        let conflict = E(tick: 0, bytes: tempo ? conductor[2].bytes : conductor[3].bytes)
        let events = [conductor[0], conductor[1], conflict, E(tick: 0, bytes: [255,47,0])]
        #expect(throws: SMFReaderError.malformedEvent) {
            try SMFWriter.generatePerformance(.init(format: 1, ticksPerQuarter: 480, tracks: [events, part]))
        }

        // Parse an independent external file even when generation is correctly refused.
        let chunk: [UInt8] = events.flatMap { [UInt8(0)] + $0.bytes }
        let data = Data([77,84,104,100,0,0,0,6,0,0,0,1,1,224,77,84,114,107,0,0,0,UInt8(chunk.count)] + chunk)
        let timeline = try SMFReader.parseDocument(data)
        let observed = TempoMapSnapshot(
            events: timeline.tempoChanges.map {
                .init(tick: Int64($0.tick), bpm: 60_000_000 / Double($0.microsecondsPerQuarter))
            },
            timeSignatures: timeline.timeSignatures.map {
                .init(tick: Int64($0.tick), numerator: $0.signature.numerator, denominator: $0.signature.denominator)
            }, ppq: 480, complete: true, partialReason: nil)
        #expect(throws: ScoreReadback.Failure.conductorMismatch) {
            _ = try ScoreReadback.compareTempo(observed, in: timeline)
        }
    }

    @Test func validFileCannotWitnessItsOwnTempo() throws {
        let file = SMFReader.Performance(format: 1, ticksPerQuarter: 960, tracks: [conductor, part])
        let timeline = try SMFReader.parseDocument(SMFWriter.generatePerformance(file))
        let copied = TempoMapSnapshot(
            events: timeline.tempoChanges.map {
                .init(tick: Int64($0.tick), bpm: 60_000_000 / Double($0.microsecondsPerQuarter))
            },
            timeSignatures: timeline.timeSignatures.map {
                .init(tick: Int64($0.tick), numerator: $0.signature.numerator, denominator: $0.signature.denominator)
            }, ppq: timeline.ticksPerQuarter, complete: true, partialReason: nil)
        #expect(try ScoreReadback.compareTempo(copied, in: timeline) == .equalUnverified)
    }

    @Test func refusesUnownedOrAmbiguousEvents() {
        var program = part
        program.insert(E(tick: 0, bytes: [192, 33]), at: 1)
        var packed = part
        packed[1] = E(tick: 0, bytes: [176,11,107,0,192,33])
        var malformed = part
        malformed[3] = E(tick: -1, bytes: [144,61,91])
        for tracks in [[conductor, part, part], [conductor, program], [conductor, packed],
                       [conductor, malformed], [part, conductor], [conductor, Array(part.dropLast())]] {
            #expect(throws: SMFReaderError.self) {
                try SMFWriter.generatePerformance(.init(format: 1, ticksPerQuarter: 960, tracks: tracks))
            }
        }
    }

    #if FAULT_TEST_SEAM
    @Test func copiedNotesCannotVerifyThemselves() throws {
        let region = MIDIRegionReference(targetRef: TargetReference(rawValue: "fixture"), regionIndex: 2)
        let item = MIDINoteEvent(pitch: 40, startTicks: 480, durationTicks: 720, velocity: 87, channel: 1)
        let observed = MIDIRegionNoteSnapshot.makeCompleteForTesting(
            regionReference: region, projectEpoch: 5, ppq: 480, notes: [item, item])
        let comparison = try ScoreReadback.compareRegion(
            observed, region: region, epoch: 5, expected: observed.notes, ppq: 480)
        #expect(comparison == .equalUnverified)
        guard case .incompleteCannotVerify = verifyRegion(observed: observed, expected: .unproven) else {
            Issue.record("Copied notes must have no independent authority")
            return
        }
    }

    @Test func identityAndMultiplicityAreRequired() throws {
        let region = MIDIRegionReference(targetRef: TargetReference(rawValue: "fixture"), regionIndex: 2)
        let item = MIDINoteEvent(pitch: 40, startTicks: 480, durationTicks: 720, velocity: 87, channel: 1)
        let read = MIDIRegionNoteSnapshot.makeCompleteForTesting(
            regionReference: region, projectEpoch: 5, ppq: 480, notes: [item, item])
        let comparison = try ScoreReadback.compareRegion(
            read, region: region, epoch: 5, expected: [item, item], ppq: 480)
        #expect(comparison == .equalUnverified)
        #expect(throws: ScoreReadback.Failure.noteMismatch) {
            _ = try ScoreReadback.compareRegion(read, region: region, epoch: 5, expected: [item], ppq: 480)
        }
        #expect(throws: ScoreReadback.Failure.staleRegion) {
            _ = try ScoreReadback.compareRegion(read, region: region, epoch: 6, expected: [item, item], ppq: 480)
        }
    }
    #endif
}
