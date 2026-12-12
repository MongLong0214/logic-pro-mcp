import Foundation

/// Compare values for diagnostics only. Neither a caller's notes nor a
/// TempoMapSnapshot proves an independent observation of a Logic project.
/// A positive grant belongs to the host's independent ingestion boundary.
enum ScoreReadback {
    enum Comparison: Equatable {
        case equalUnverified
    }

    enum Failure: Error, Equatable {
        case staleRegion, incompleteObservation, noteMismatch, conductorMismatch
    }

    static func compareRegion(_ observed: MIDIRegionNoteSnapshot, region: MIDIRegionReference,
                              epoch: UInt64, expected: [MIDINoteEvent], ppq: Int) throws -> Comparison {
        guard observed.regionReference == region, observed.projectEpoch == epoch else {
            throw Failure.staleRegion
        }
        guard observed.complete, observed.provenance == .eventListAX,
              observed.conversionPipelineID == MIDIRegionNoteSnapshot.eventListConversionID else {
            throw Failure.incompleteObservation
        }
        guard ppq > 0, observed.ppq == ppq, !expected.isEmpty,
              midiRegionNoteDigest(expected, ppq: ppq) == midiRegionNoteDigest(observed.notes, ppq: ppq)
        else { throw Failure.noteMismatch }
        return .equalUnverified
    }

    static func compareTempo(_ observed: TempoMapSnapshot, in file: SMFReader.Document) throws -> Comparison {
        guard observed.complete else { throw Failure.incompleteObservation }
        guard isValidTempoMap(observed), file.ticksPerQuarter > 0,
              SMFReader.validPositions(observed.timeSignatures.map(\.tick)),
              SMFReader.validPositions(file.tempoChanges.map(\.tick)),
              SMFReader.validPositions(file.timeSignatures.map(\.tick)),
              observed.events.count == file.tempoChanges.count,
              observed.timeSignatures.count == file.timeSignatures.count else {
            throw Failure.conductorMismatch
        }
        func samePosition(_ tick: Int64, _ target: Int) -> Bool {
            let a = tick.multipliedReportingOverflow(by: Int64(file.ticksPerQuarter))
            let b = Int64(target).multipliedReportingOverflow(by: Int64(observed.ppq))
            return !a.overflow && !b.overflow && a.partialValue == b.partialValue
        }
        for (actual, expected) in zip(observed.events, file.tempoChanges) {
            guard samePosition(actual.tick, expected.tick), actual.bpm > 0, actual.bpm.isFinite,
                  (60_000_000 / actual.bpm).rounded() == Double(expected.microsecondsPerQuarter)
            else { throw Failure.conductorMismatch }
        }
        for (actual, expected) in zip(observed.timeSignatures, file.timeSignatures) {
            guard samePosition(actual.tick, expected.tick),
                  actual.numerator == expected.signature.numerator,
                  actual.denominator == expected.signature.denominator else { throw Failure.conductorMismatch }
        }
        return .equalUnverified
    }
}
