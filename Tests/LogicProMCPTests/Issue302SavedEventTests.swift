import Foundation
import MCP
import Testing
@testable import LogicProMCP

@Suite struct Issue302SavedEventTests {
    private func row(position: [Int64] = [3, 2, 2, 1], status: String = "Note") -> RawEventRow {
        [
            .init(id: "Position"): RawCell(valueDescription: nil, displayedGroup: position),
            .init(id: "Length/Info"): RawCell(valueDescription: nil, displayedGroup: [0, 0, 2, 0]),
            .init(id: "Status"): RawCell(valueDescription: status),
            .init(id: "Num"): RawCell(sliderValue: 60),
            .init(id: "Ch"): RawCell(sliderValue: 1),
            .init(id: "Val"): RawCell(valueDescription: "100"),
            .init(id: "M"): RawCell(), .init(id: "L"): RawCell()
        ]
    }

    private let saved = LogicProjectData.Note(tick: 38_640, pitch: 60, velocity: 100,
                                               channel: 1, length: 480, at: 0)

    @Test func noteTimingWithUnavailableLockAndMuteStillRequiresAllNoteFields() throws {
        var raw = row(position: [1, 1, 1, 1])
        raw.removeValue(forKey: .init(id: "L"))
        raw.removeValue(forKey: .init(id: "M"))
        let note = LogicProjectData.Note(tick: 38400, pitch: 60, velocity: 100, channel: 1, length: 480, at: 0)
        let timing = try #require(SavedEventTiming.resolve([raw], notes: [note], origin: 0, locale: "en-US"))
        #expect(timing.divisions == 4)
        for column in raw.keys {
            var missing = raw
            missing.removeValue(forKey: column)
            #expect(SavedEventTiming.resolve([missing], notes: [note], origin: 0, locale: "en-US") == nil)
        }
        raw[.init(id: "unexpected")] = RawCell()
        #expect(SavedEventTiming.resolve([raw], notes: [note], origin: 0, locale: "en-US") == nil)
    }

    @Test func savedVelocityCanEqualThePitchAfterAnEdit() throws {
        var edited = row(position: [1, 1, 1, 1])
        edited[.init(id: "Val")] = RawCell(valueDescription: "60")
        let note = LogicProjectData.Note(tick: 38400, pitch: 60, velocity: 60, channel: 1, length: 480, at: 0)
        let timing = try #require(SavedEventTiming.resolve([edited], notes: [note], origin: 0, locale: "en-US"))
        #expect(timing.calibration?.pitch == 60)
        #expect(timing.calibration?.velocity == 60)
    }

    @Test func noteStatusMustMatchTheObservedLocale() {
        for (locale, status) in [("en-US", "노트"), ("ko-KR", "Note"), ("it-IT", "Note"), ("en-US", "Notes")] {
            #expect(SavedEventTiming.resolve([row(status: status)], notes: [saved], origin: 8640, locale: locale) == nil)
        }
    }

    @Test func nonzeroOriginAndDuplicateOccurrences() throws {
        let rows = Array(repeating: row(status: "노트"), count: 1_000)
        let notes = Array(repeating: saved, count: 1_000)
        let timing = try #require(SavedEventTiming.resolve(rows, notes: notes, origin: 8640, locale: "ko-KR"))
        #expect(timing.divisions == 4)
        #expect(SavedEventTiming.resolve(rows, notes: Array(notes.dropLast()), origin: 8640, locale: "ko-KR") == nil)
        #expect(SavedEventTiming.resolve(rows, notes: notes, origin: 8639, locale: "ko-KR") == nil)
    }

    @Test func rejectsWrongStatusInvalidGridAndUncorroboratedPitch() {
        for bad in [row(status: "Control"), row(position: [3, 2, 2, 0]), row(position: [Int64.max, 2, 2, 1]),
                    row().merging([.init(id: "Num"): RawCell(sliderValue: 61)], uniquingKeysWith: { _, new in new })] {
            #expect(SavedEventTiming.resolve([bad], notes: [saved], origin: 8640, locale: "en-US") == nil)
        }
    }

    @Test func ambiguousDisplayAndZeroVelocityAreNotNotes() {
        let plain = row(position: [3, 2, 1, 1]).merging(
            [AXColumnID(id: "Length/Info"): RawCell(valueDescription: nil, displayedGroup: [0, 1, 0, 0])],
            uniquingKeysWith: { _, new in new })
        let note = LogicProjectData.Note(tick: 38400, pitch: 60, velocity: 100, channel: 1, length: 960, at: 0)
        #expect(SavedEventTiming.resolve([plain], notes: [note], origin: 8640, locale: "en-US") == nil)
        let release = LogicProjectData.Note(tick: 38640, pitch: 60, velocity: 0, channel: 1, length: 480, at: 0)
        #expect(SavedEventTiming.resolve([row()], notes: [saved, release], origin: 8640, locale: "en-US") != nil)
        #expect(SavedEventTiming.resolve([row()], notes: [release], origin: 8640, locale: "en-US") == nil)
    }

    @Test func countRequiresRegionEventUnit() {
        #expect(SavedEventTiming.eventCountMatches("1,000 Events", total: 1000, locale: "en-US"))
        #expect(SavedEventTiming.eventCountMatches("1,000개의 이벤트", total: 1000, locale: "ko-KR"))
        // Read with a region of three events: en, ko and ja on Logic 13.0.1 (2026-12-30), the others on 13.0 (2026-12-25 and 26).
        let three = ["en-US": "3 Events", "ko-KR": "3개의 이벤트", "ja-JP": "3個のイベント", "de-DE": "3 Events", "es-ES": "3 eventos",
                     "fr-FR": "3 évènements", "it-IT": "3 eventi", "pt-BR": "3 eventos", "zh-CN": "3 个事件", "zh-TW": "3 個事件"]
        for (locale, text) in three {
            #expect(SavedEventTiming.eventCountMatches(text, total: 3, locale: locale), "\(locale)")
            #expect(!SavedEventTiming.eventCountMatches(text, total: 2, locale: locale), "\(locale)")
            #expect(AXLocalePolicy.eventListNoteStatus(locale: locale) != nil, "\(locale)")
        }
        for (locale, text) in [("ja-JP", "3個のイベントを選択"), ("ja-JP", "3個のリージョン"), ("ko-KR", "3개의 이벤트 선택됨"), ("ko-KR", "3이벤트"),
                               ("zh-CN", "3 个已选定的事件"), ("zh-TW", "3 個區段"), ("nl-NL", "3 Events")] {
            #expect(!SavedEventTiming.eventCountMatches(text, total: 3, locale: locale), "\(locale) \(text)")
        }
        #expect(SavedEventTiming.eventCountMatches("0 évènement", total: 0, locale: "fr-FR"))
        #expect(SavedEventTiming.eventCountMatches("0 Events", total: 0, locale: "de-DE"))
        for text in ["1000 Regions", "1000 Events selected", "10,00 Events", "999 Events", "1000"] {
            #expect(!SavedEventTiming.eventCountMatches(text, total: 1000, locale: "en-US"))
        }
    }

    @Test func savedPlacementRequiresTrackAndExplicitMeter() throws {
        typealias R = Issue1906OfflineRegionsTests
        var data = try LogicProjectData(bytes: Issue1906OfflineTrackCreateTests.projectBytes())
        for index in try data.arrangeRun() {
            data.bytes[data.records[index].payload + LogicProjectData.Rows.depthAt] = 0
        }
        let folder = try #require(data.trackObjects().first { $0.objectID == 52 })
        data.bytes[folder.record.payload + LogicProjectData.Rows.objectKindAt] = 9
        let song = try #require(data.records.first { $0.tag == "qSvE" })
        let placement = R.entry(0x20, tick: 47040, slot: 40, object: 44) + R.end
        data = try data.replacingPayload(of: song, with: placement)
        let header = R.regionHeader("Solo", length: 3840, start: 47040)
        var bytes = data.bytes + R.record("qeSM", slot: 40, header)
        bytes += R.record("qSvE", slot: 40, R.note(38640, 60, length: 480) + R.end)
        func observation(_ input: [UInt8]) -> SelectedMIDIRegion.SavedObservation {
            var file = input
            LogicProjectData.put32(&file, 16, input.count - 24)
            return .init(project: .init(epoch: 1, path: "/Fixture.logicx"), bytes: Data(file),
                         modified: Date(), locale: "en-US", version: "13.0", build: "7801")
        }
        #expect(observation(bytes).placement(named: "Solo", track: 2) == nil)
        bytes += R.record("qeSM", [UInt8](repeating: 0, count: 64))
        bytes += R.record("qSvE", R.line([0: 0x30, 11: 2, 12: 4]) + R.end)
        let populated = try LogicProjectData(bytes: Array(observation(bytes).bytes))
        let sequence = try #require(populated.sequence(slot: 40))
        let empty = try populated.replacingPayload(of: sequence.events, with: R.end)
        let zero = try #require(observation(empty.bytes).placement(named: "Solo", track: 2))
        #expect(zero.notes.isEmpty)
        let missing = try populated.replacingPayload(of: sequence.events, with: [])
        #expect(observation(missing.bytes).placement(named: "Solo", track: 2) == nil)
        let saved = observation(bytes)
        let found = try #require(saved.placement(named: "Solo", track: 2))
        #expect(found.origin == 8640)
        #expect(found.notes.map(\.pitch) == [60])
        #expect(saved.placement(named: "Solo", track: 3) == nil)
        #expect(saved.placement(named: "Other", track: 2) == nil)
    }

    @Test func onlyTwoObservedDifferentProjectsProveAChange() {
        let identity = StateCache.ProjectIdentity(epoch: 1, path: "/Song.logicx")
        #expect(!SelectedMIDIRegion.projectChanged(nil, identity))
        #expect(!SelectedMIDIRegion.projectChanged(identity, nil))
        #expect(!SelectedMIDIRegion.projectChanged(identity, identity))
        #expect(SelectedMIDIRegion.projectChanged(identity, .init(epoch: 2, path: identity.path)))
        #expect(SelectedMIDIRegion.projectChanged(identity, .init(epoch: 1, path: "/Other.logicx")))
    }

    @Test func unreadBarAlignmentIsNotAnObservedMove() {
        #expect(!SelectedMIDIRegion.barAlignmentChanged(nil, true))
        #expect(!SelectedMIDIRegion.barAlignmentChanged(false, nil))
        #expect(!SelectedMIDIRegion.barAlignmentChanged(true, true))
        #expect(SelectedMIDIRegion.barAlignmentChanged(true, false))
    }

    @Test func eventListRequiresAnExactReceiptAcrossDeclaredLocales() {
        let registry = QualifiedProviderRegistry(receipt: nil)
        let locales = AXLocalePolicy.topLevelMenuTitlesByLocale.map { $0.locale }
        #expect(Set(locales).count == 10)
        for locale in locales {
            #expect(registry.permitsEventList(version: "13.0", build: "7801", locale: locale))
            #expect(registry.permitsEventList(version: "13.0.1", build: "7801.111.1", locale: locale))
            #expect(!registry.permitsEventList(version: "13.0.1", build: "7801", locale: locale))
            #expect(!registry.permitsEventList(version: "13.0", build: "7802", locale: locale))
            #expect(!registry.permitsEventList(version: "13.1", build: "7801", locale: locale))
        }
    }

    @Test func liveBoundsAndUnqualifiedBuild() throws {
        let help = "Region starts at 3 bars and ends at 4 bars, MIDI region."
        #expect(SelectedMIDIRegion.barOrigin(help: help, start: 3, end: 4) == 7680)
        #expect(SelectedMIDIRegion.barOrigin(help: help, start: 2, end: 4) == nil)
        #expect(SelectedMIDIRegion.barOrigin(help: help, start: 3, end: 5) == nil)
        #expect(SelectedMIDIRegion.barOrigin(help: "Region starts at 3 bars 2 beats and ends at 4 bars",
                                             start: 3, end: 4) == nil)
        #expect(!QualifiedProviderRegistry().permitsEventList(version: "13.0", build: "unknown", locale: "ko-KR"))
        let empty = try #require(SavedEventTiming.resolve([], notes: [], origin: 7680, locale: "ko-KR"))
        #expect(empty.divisions == nil)
        #expect(empty.calibration == nil)
        #expect(SavedEventTiming.resolve([], notes: [saved], origin: 7680, locale: "ko-KR") == nil)
    }

    #if FAULT_TEST_SEAM
    @Test func completeObservationIsNotAnAuthoredMatch() throws {
        typealias Reader = SelectedRegionEventListReader
        let region = MIDIRegionReference(targetRef: .init(rawValue: "rgn_00000000-0000-0000-0000-000000000001"), regionIndex: 0)
        let note = MIDINoteEvent(pitch: 60, startTicks: 240, durationTicks: 480, velocity: 100, channel: 1)
        let snapshot = MIDIRegionNoteSnapshot.makeCompleteForTesting(
            regionReference: region, projectEpoch: 7, ppq: 960, notes: [note])
        var read = Reader.PartialRead(
            selectedRegionObservation: .init(name: "A", trackIndex: 1, startBar: 3, endBar: 4, kind: "midi"),
            rawRows: [row()], liveHeaderTitles: ["L", "M", "Position", "Status", "Ch", "Num", "Val", "Length/Info"],
            rawItemCountText: "1 Event", rawRegionPath: "A",
            observedRowsContentStable: true, canonicalNotesComplete: false,
            partialReason: .identityTimingAndTraversalUnproven, writeAttempted: false)
        read.canonical = .init(snapshot: snapshot, origin: 8640, divisions: 4, version: "13.0", build: "7801", locale: "en-US")
        #expect(sharedJSONObject(Reader.responseJSON(read))?["notes"] == nil)
        read.binding = RegionIdentityRegistrySeam.mint(boundRegion: region,
            identity: .init(name: "A", ordinal: 0, startTick: 8640))
        #expect(read.canonicalNotesComplete)
        let body = try #require(sharedJSONObject(Reader.responseJSON(read)))
        let bodyCanonicalNotesComplete = try #require(body["canonical_notes_complete"] as? Bool)
        #expect(bodyCanonicalNotesComplete)
        let bodyVerified = try #require(body["verified"] as? Bool)
        #expect(!bodyVerified)
        #expect(body["sequence_comparison"] == nil)
        #expect(body["state"] as? String == "B")
        #expect((body["notes"] as? [[String: Int]])?.first?["start_ticks"] == 240)
        let oracle = try #require(SemanticOracleTable.byOperationID[.midiReadSelectedRegionEvents])
        func accepts(_ candidate: [String: Any]) throws -> Bool {
            let response = try JSONSerialization.data(withJSONObject: candidate)
            return oracle.evaluate(responseData: response, readbackData: Data("{}".utf8)) == true
        }
        #expect(try accepts(body))
        var missingFlags = body
        var rows = try #require(body["raw_rows"] as? [[String: Any]])
        rows[0].removeValue(forKey: "L")
        rows[0].removeValue(forKey: "M")
        missingFlags["raw_rows"] = rows
        #expect(try !accepts(missingFlags))
        missingFlags["unavailable_event_flags"] = [["row_index": 0, "columns": ["L", "M"]]]
        #expect(try accepts(missingFlags))
        missingFlags["unavailable_event_flags"] = [["row_index": 0, "columns": ["M"]]]
        #expect(try !accepts(missingFlags))
        var unqualified = read
        unqualified.candidate = unqualified.canonical
        unqualified.canonical = nil
        unqualified.comparison = .match
        let partial = try #require(sharedJSONObject(Reader.responseJSON(unqualified)))
        let partialCanonicalNotesComplete = try #require(partial["canonical_notes_complete"] as? Bool)
        #expect(!partialCanonicalNotesComplete)
        let partialVerified = try #require(partial["verified"] as? Bool)
        #expect(!partialVerified)
        #expect(partial["notes"] == nil)
        #expect(partial["sequence_comparison"] == nil)
        #expect(partial["qualification_comparison"] as? String == "match")
        #expect(partial["qualification_sha256"] as? String == "4Fu4QPZY+MtBqhnxhlchDZsxg+0aoByWzvalCPmOqGk=")
        for field in ["region_ref", "notes", "logic_build", "origin_ticks_from_bar_one", "ppq"] {
            var incomplete = body
            incomplete.removeValue(forKey: field)
            #expect(try !accepts(incomplete))
        }
        for titles in [Array(repeating: "Num", count: 8),
                       ["L", "M", "Position", "Status", "Ch", "Val", "Num", "Length/Info"]] {
            var bad = body
            bad["live_header_titles"] = titles
            #expect(try !accepts(bad))
        }
        var changed = body
        changed["notes"] = [["pitch": 61, "channel": 1, "velocity": 100, "start_ticks": 240, "duration_ticks": 480]]
        #expect(try !accepts(changed))
        read.binding = RegionIdentityRegistrySeam.mint(boundRegion: region,
            identity: .init(name: "A", ordinal: 0, startTick: 0))
        #expect(!read.canonicalNotesComplete)
        #expect(sharedJSONObject(Reader.responseJSON(read))?["notes"] == nil)
    }
    #endif
}

extension Issue302SavedEventTests {
    @Test func unknownReferenceRefusesBeforeAnyAXRead() async throws {
        let result = await MIDIDispatcher.handle(command: "read_region_events",
            params: ["region_ref": .string("rgn_" + UUID().uuidString)], router: ChannelRouter(), cache: StateCache())
        let body = try #require(sharedJSONObject(sharedToolText(result)))
        let resultIsError = try #require(result.isError)
        #expect(resultIsError)
        #expect(body["reason"] as? String == "stale_region_ref")
        let bodyWriteAttempted = try #require(body["write_attempted"] as? Bool)
        #expect(!bodyWriteAttempted)
    }

    @Test func authoredTicksIncludePaddingAndConvertChannels() {
        let events = [SMFWriter.NoteEvent(pitch: 83, offsetTicks: 120, durationTicks: 240, velocity: 91, channel: 15)]
        #expect(RecordedMIDIIntent.notes(events, bar: 3) == [
            MIDINoteEvent(pitch: 83, startTicks: 3960, durationTicks: 240, velocity: 91, channel: 16)
        ])
    }
}

extension Issue302SavedEventTests {
    @Test func predictedCalibrationNeedsAtLeastOneUsableRow() {
        let first = row(position: [1, 1, 1, 1])
        func note(_ pitch: UInt8, _ velocity: UInt8) -> MIDINoteEvent {
            .init(pitch: pitch, startTicks: 0, durationTicks: 480, velocity: velocity, channel: 1)
        }
        #expect(!SavedEventTiming.canCalibrate([first], index: 0, after: note(60, 1)))
        #expect(!SavedEventTiming.canCalibrate([first], index: 0, after: note(16, 90)))
        #expect(SavedEventTiming.canCalibrate([first, row()], index: 0, after: note(16, 1)))
    }
}
