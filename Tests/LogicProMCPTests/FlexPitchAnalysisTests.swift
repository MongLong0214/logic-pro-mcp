import AppKit
import AVFoundation
import Foundation
import Testing
@testable import LogicProMCP

@Suite struct FlexPitchAnalysisTests {
    /// Help texts and headers as Logic 13.0 shows them (censuses of 2026-12-12); the audio help is the table's own row.
    @Test func editorIsRecognisedInEveryLanguage() {
        let shown: [(header: String, region: String, flex: String)] = [
            ("Track 1 “Audio 1”", "Region starts at 1 bar  and ends at 2 bars , Audio region. An editable object", "Show/Hide Flex   F"),
            ("1개의 ‘Audio 1’ 트랙", "리전은 1 마디 에서 시작하여 2 마디 에서 끝납니다., 오디오 리전. 녹음되거나", "Flex 보기/가리기   F"),
            ("トラック1の“Audio 1”", "リージョンの開始位置は1 bar 、終了位置は2 小節 です, オーディオリージョン. 録音", "Flexを表示/非表示   F"),
            ("Spur 1 „Audio 1“", "Region beginnt bei 1 Takt  und endet bei 2 Takte , Audioregion. Editierbares Objekt", "Flex ein-/ausblenden   F"),
            ("Pista 1 “Audio 1”", "El pasaje comienza en 1 compás  y termina en 2 compases , Pasaje de audio. Objeto", "Mostrar/ocultar Flex   F"),
            ("Piste 1 «\u{A0}Audio 1\u{A0}»", "La région commence à 1 mesure  et se termine à 2 mesures , Région audio . objet", "Afficher/Masquer Flex   F"),
            ("Traccia 1 “Audio 1”", "Inizio regione: 1 misura ; fine regione: 2 misure ", "Mostra/nascondi Flex   F"),
            ("Pista 1 “Audio 1”", "A região começa em 1 compasso  e termina em 2 compassos ", "Mostrar/Ocultar Flex   F"),
            ("轨道 1“Audio 1”", "片段开始于 1 小节 ，结束于 2 小节 , 音频片段. 表示录音", "显示/隐藏 Flex   F"),
            ("音軌 1「Audio 1」", "區段起始於 1 小節 ，並結束於 2 小節 ", "顯示/隱藏 Flex   F"),
        ]
        for text in shown {
            #expect(FlexPitchLive.trackName(text.header) == "Audio 1", "\(text.header)")
            #expect(FlexPitchLive.showsRegion(text.region, start: 1, finish: 2), "\(text.region)")
            #expect(!FlexPitchLive.showsRegion(text.region, start: 1, finish: 3))
            #expect(AXLocalePolicy.flexToggle.hasPrefixAny(text.flex), "\(text.flex)")
        }
        #expect(!FlexPitchLive.showsRegion("Region starts at 1 bar  and ends at 2 bars , MIDI region. Contains", start: 1, finish: 2))
        #expect(AXLocalePolicy.flexPitchMode.matches("Flex Pitch") && AXLocalePolicy.flexPitchMode.matches("Flex 音高"))
        #expect(!AXLocalePolicy.flexPitchMode.matches("Flex Time – Slicing"))
    }

    @Test func flexHeaderExcludesClosingOutput() {
        let rows = [88, 104, 92, 96, 80]
        #expect(FlexPitchLive.headerIndex(rows, object: 96, row: 4, headerCount: 4) == 3)
        #expect(FlexPitchLive.headerIndex(rows, object: 96, row: 1, headerCount: 4) == nil)
        #expect(FlexPitchLive.headerIndex(rows, object: 80, row: 5, headerCount: 4) == nil)
        #expect(FlexPitchLive.headerIndex(rows, object: 96, row: 4, headerCount: 3) == nil)
        #expect(FlexPitchLive.headerIndex([96, 96, 80], object: 96, row: 1, headerCount: 2) == nil)
    }

    @Test func editorBindsByTrackNameNotLaneLabel() {
        // Measured 13.0.1: header "Track 4 “Audio 3”", editor lane "Track 1 “Audio 1”", legend "Audio 3".
        let headers = ["Track 1 “Audio 1”", "Track 2 “Audio 2”", "Track 4 “Audio 3”"]
        #expect(FlexPitchLive.editorBinds(header: headers[2], others: headers, legends: ["Audio 3", "All regions selected (1)"]))
        // Counterexamples: the edited region lies on another track, no or two legends, a twin name among headers.
        #expect(!FlexPitchLive.editorBinds(header: headers[2], others: headers, legends: ["Audio 1"]))
        #expect(!FlexPitchLive.editorBinds(header: headers[2], others: headers, legends: []))
        #expect(!FlexPitchLive.editorBinds(header: headers[2], others: headers, legends: ["Audio 3", "Audio 3"]))
        #expect(!FlexPitchLive.editorBinds(header: headers[2], others: headers + ["Track 5 “Audio 3”"], legends: ["Audio 3"]))
        #expect(!FlexPitchLive.editorBinds(header: "Track 4", others: ["Track 4"], legends: ["Track 4"]))
    }

    @Test func flexRenderUsesObservedBounceOrigin() {
        func offset(_ origin: String?) -> Int? {
            FlexPitchTone.renderOffset(start: 103200, origin: origin, barTicks: 3840, bpm: 120)
        }
        #expect(offset("2 1 1 1") == 7200)
        #expect(offset("1 1 1 1") == 103200)
        #expect(offset("3 1 1 1") == nil)
        #expect(offset("2 2 1 1") == nil)
        #expect(offset("2 ? 1 1") == nil)
        #expect(offset(nil) == nil)
    }

    private func tone(_ hz: Double, rate: Double = 48000) -> [Float] {
        (0..<Int(rate / 2)).map { Float(0.25 * sin(2 * Double.pi * hz * Double($0) / rate)) }
    }

    @Test func isolatedToneOnly() throws {
        for rate in [44100.0, 48000.0] {
            for hz in [220.0, 440, 659.255] {
                let reading = try #require(FlexPitchTone.measure(tone(hz, rate: rate), rate: rate))
                #expect(abs(reading.hz - hz) < 0.1)
            }
        }
        let a = tone(440), b = tone(554)
        var fixture = tone(220)
        for harmonic in 2...6 {
            let part = tone(220 * Double(harmonic))
            let amplitude = Float(pow(Double(harmonic), -1.3))
            for i in fixture.indices { fixture[i] += part[i] * amplitude }
        }
        let measured = try #require(FlexPitchTone.measure(fixture, rate: 48000))
        #expect(abs(measured.hz - 220) < 0.1)
        // Changed from the fixed-signal rule: a voice an octave above shares the
        // period, so it reads as the one note at the lower fundamental.
        #expect(try #require(FlexPitchTone.measure(zip(a, tone(880)).map(+), rate: 48000)).hz.distance(to: 440) < 0.5)
        var seed: UInt32 = 1
        let noise = a.map { _ -> Float in
            seed = seed &* 1664525 &+ 1013904223
            return Float(seed) / Float(UInt32.max) - 0.5
        }
        for bad in [noise, tone(0), a.map { $0 / 1000 }, zip(a, b).map(+), a + b,
                    Array(a.prefix(1000)), zip(a, noise).map({ $0 + 0.3 * $1 })] {
            #expect(FlexPitchTone.measure(bad, rate: 48000) == nil)
        }
    }

    @Test func readsGeneralMonophonicNotesWithoutOctaveErrors() throws {
        func sine(_ hz: Double, _ t: Double, phase: Double = 0) -> Double { sin(2 * Double.pi * hz * t + phase) }
        func make(_ f: (Double) -> Double) -> [Float] {
            (0..<24000).map { (i: Int) -> Float in Float(0.25 * f(Double(i) / 48000)) }
        }
        func partials(_ f0: Double, _ hs: [Int]) -> [Float] {
            let raw = make { (t: Double) -> Double in
                var sum = 0.0
                for h in hs.map(Double.init) { sum += sine(f0 * h, t, phase: 0.3 * h) / h }
                return sum
            }
            let peak: Float = raw.map(abs).max() ?? 1
            return raw.map { (v: Float) -> Float in v / peak * 0.25 }
        }
        func hz(_ samples: [Float]) -> Double? { FlexPitchTone.measure(samples, rate: 48000)?.hz }
        for pitch in [82.4, 110, 220, 440, 659.255, 880, 998] {
            let reading = try #require(FlexPitchTone.measure(make { sine(pitch, $0) }, rate: 48000))
            #expect(abs(reading.hz - pitch) < 0.1 && reading.minimumFit > 0.99)
        }
        for pitch in [110.0, 220, 440] {
            let saw = make { (t: Double) -> Double in 2 * (pitch * t).truncatingRemainder(dividingBy: 1) - 1 }
            let read = try #require(hz(saw))
            #expect(abs(read - pitch) < 0.5)
        }
        for set in [[1, 2, 3], [1, 2]] {
            let read = try #require(hz(partials(220, set)))
            #expect(abs(read - 220) < 0.1)
        }
        // A period without energy of its own: a chord (just and tempered fifth, fourth, thirds, also of rich
        // voices) or a note without its fundamental. Neither may be read as a low note.
        for other in [660.0, 659.255, 586.67, 550, 554.365, 528, 466.16] {
            #expect(hz(make { (t: Double) -> Double in 0.8 * sine(440, t) + 0.8 * sine(other, t) }) == nil)
        }
        #expect(hz(partials(220, [2, 3, 4, 6, 8, 9])) == nil)
        #expect(hz(partials(220, [2, 3, 4, 5])) == nil)
        // Vibrato of 0.3% (5 cents) is one pitch; 2% and a glide are not.
        func swept(_ pitch: (Double) -> Double) -> [Float] {
            var phase = 0.0
            return make { (t: Double) -> Double in
                phase += 2 * Double.pi * pitch(t) / 48000
                return sin(phase)
            }
        }
        #expect(hz(swept { 220 * (1 + 0.003 * sine(5.5, $0)) }) != nil)
        #expect(hz(swept { 220 * (1 + 0.02 * sine(5.5, $0)) }) == nil)
        #expect(hz(swept { 220 * pow(2, $0 / 6) }) == nil)
        // A splice near the end is no other note; one in the middle, or one that takes a third, is no single note.
        func spliced(at: Double, for length: Double) -> [Float] {
            var seed: UInt32 = 7
            return make { (t: Double) -> Double in
                seed = seed &* 1664525 &+ 1013904223
                return t >= at && t < at + length ? Double(seed) / Double(UInt32.max) * 2 - 1 : sine(246.8, t)
            }
        }
        let shifted = try #require(hz(spliced(at: 0.43, for: 0.02)))
        #expect(abs(shifted - 246.8) < 0.2)
        #expect(hz(spliced(at: 0.24, for: 0.02)) == nil)
        #expect(hz(spliced(at: 0.33, for: 0.17)) == nil)
        // Clipping and pitches outside the range.
        #expect(hz(make { (t: Double) -> Double in max(-0.3, min(0.3, 3.6 * sine(220, t))) * 4 / 3 }) == nil)
        #expect(hz(make { sine(1100, $0) }) == nil)
        #expect(hz(make { sine(70, $0) }) == nil)
    }

    @Test func comparesRenderedPitchSeparatelyFromDominantBin() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        func write(_ hz: Double) throws -> String {
            let url = root.appendingPathComponent("\(hz).wav")
            let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 1))
            let file = try AVAudioFile(forWriting: url, settings: format.settings)
            let samples = tone(hz)
            let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: UInt32(samples.count)))
            buffer.frameLength = buffer.frameCapacity
            let channels = try #require(buffer.floatChannelData)
            channels[0].update(from: samples, count: samples.count)
            try file.write(from: buffer)
            return url.path
        }
        let before = try write(440), after = try write(493.8833)
        let result = AudioDispatcher.handle(command: "compare_spectra", params: [
            "before_path": .string(before), "after_path": .string(after), "comparison_mode": .string("dominant_peak")
        ])
        let body = try #require(sharedJSONObject(sharedToolText(result)))
        let f0 = try #require(body["isolatedTone"] as? [String: Any])
        let delta = try #require(f0["deltaSemitones"] as? Double)
        #expect(abs(delta - 2) < 0.01)
        #expect(body["dominantPeakComparison"] != nil)
        let high = try write(2000)
        let unsupported = AudioDispatcher.handle(command: "compare_spectra", params: [
            "before_path": .string(before), "after_path": .string(high), "comparison_mode": .string("dominant_peak")
        ])
        let report = try #require(sharedJSONObject(sharedToolText(unsupported)))
        #expect(report["dominantPeakComparison"] != nil)
        #expect(report["isolatedTone"] == nil)
        #expect(report["isolatedToneUnread"] as? String != nil)
    }
}

extension FlexPitchAnalysisTests {
    typealias Fixture = Issue884OfflineTimelineTests

    @Test func exactSavedReferencesAndInverse() throws {
        var data = try Fixture.flexed()
        let region = try data.regionEntry("#1")
        let before = data.flexSnapshot(region)
        let refs = before.compactMap { $0["saved_note_ref"] as? String }
        #expect(Set(refs).count == 3)
        #expect(before[1]["source_frame"] as? Int == 31024)
        let beforeSavedAnalysisComplete = try #require(before[1]["saved_analysis_complete"] as? Bool)
        #expect(beforeSavedAnalysisComplete)
        #expect(data.flexSnapshot(region).compactMap { $0["saved_note_ref"] as? String } == refs)
        let original = data.bytes
        try Fixture.apply(["field": "flex_notes", "region": "#1", "note": 2, "change": ["pitch_by": 2]], to: &data)
        let after = data.flexSnapshot(region)
        #expect(after[1]["pitch"] as? Double == 63.3)
        #expect(Set(refs).isDisjoint(with: after.compactMap { $0["saved_note_ref"] as? String }))
        try Fixture.apply(["field": "flex_notes", "region": "#1", "note": 2, "change": ["pitch_by": -2]], to: &data)
        #expect(data.bytes == original)
    }

    @Test func damagedAnalysisCannotRetargetAnOrdinal() throws {
        let data = try Fixture.flexed()
        let region = try data.regionEntry("#1")
        let notes = try Fixture.flex(data)
        for (offset, value) in [(notes[1].at, notes[0].frame), (notes[1].at, notes[0].frame + 33),
                                (notes[1].at + 40, Int(Float.nan.bitPattern)), (notes[1].at + 32, Int(Float.infinity.bitPattern)),
                                (notes[2].at + 80 + 6, 0)] {
            var bad = data
            LogicProjectData.put32(&bad.bytes, offset, value)
            let rows = bad.flexSnapshot(region)
            #expect(rows.allSatisfy { $0["saved_note_ref"] == nil && $0["partial_reason"] != nil })
            #expect(JSONSerialization.isValidJSONObject(rows))
            let before = bad.bytes
            #expect(throws: LogicProjectData.Failure.self) {
                try Fixture.apply(["field": "flex_notes", "region": "#1", "note": 2, "change": ["pitch_by": 1]], to: &bad)
            }
            #expect(bad.bytes == before)
        }
    }
}

extension FlexPitchAnalysisTests {
    @Test func changedRegionOrReanalysisInvalidatesSavedObservation() throws {
        let data = try Fixture.flexed()
        let region = try data.regionEntry("#1")
        let old = try #require(data.flexSnapshot(region).first?["saved_note_ref"] as? String)
        var moved = data
        try moved.moveRegion("#1", toTick: 42000)
        #expect(try moved.flexSnapshot(moved.regionEntry("#1")).first?["saved_note_ref"] as? String != old)
        var replaced = data
        let other = try Fixture.flex(data)[2]
        LogicProjectData.put32(&replaced.bytes, other.at + 40, Fixture.bits(64.1))
        #expect(replaced.flexSnapshot(region).first?["saved_note_ref"] as? String != old)
        var fraction = data
        fraction.bytes[other.at + 10] ^= 1
        #expect(fraction.flexState() != data.flexState())
    }

    @Test func cancelledEditLeavesOriginalAlone() async throws {
        let original = try Fixture.flexed()
        let task = Task {
            var copy = original
            withUnsafeCurrentTask { $0?.cancel() }
            do {
                try Fixture.apply(["field": "flex_notes", "region": "#1", "note": 2, "change": ["pitch_by": 2]], to: &copy)
                return false
            } catch { return copy.bytes == original.bytes }
        }
        #expect(await task.value)
    }

    @Test func unrelatedEditCannotPassScalarReadback() throws {
        let data = try Fixture.flexed()
        let notes = try Fixture.flex(data)
        var other = data
        try Fixture.apply(["field": "flex_notes", "region": "#1", "note": 3, "change": ["pitch_by": 1]], to: &other)
        #expect(throws: LogicProjectData.Failure.self) {
            try data.checkFlexReadback(other, region: data.regionEntry("#1"), before: notes,
                                       chosen: [notes[1]], changes: [.pitchBy(1)])
        }
    }
}

extension FlexPitchAnalysisTests {
    @Test func resaveLosingEndTimingCannotVerifyAnEdit() async throws {
        typealias Base = Issue1906OfflineEditorTests
        let (dir, scratch) = try Base.tempDir()
        defer { scratch.remove() }
        let original = try Fixture.flexed()
        let source = try Base.makeProject(in: dir, bytes: original.bytes)
        let target = dir.appendingPathComponent("Shift.logicx")
        let anchor = try Fixture.flex(original)[2].at + LogicProjectData.FlexLayout.block
        let logic = Base.FakeLogic()
        logic.resave = { bytes in
            var changed = bytes
            changed[anchor + 10] ^= 1
            return changed
        }
        let request = try OfflineProjectEditor.parse([
            "source": source.path, "destination": target.path,
            "edits": [["field": "flex_notes", "region": "#1", "note": 2, "change": ["pitch_by": 2]]]
        ])
        let result = await OfflineProjectEditor.run(request, session: logic.session())
        #expect(!result.success)
        let editWriteAttempted = try #require(result.json["write_attempted"] as? Bool)
        #expect(editWriteAttempted)
        let editVerified = try #require(result.json["verified"] as? Bool)
        #expect(!editVerified)
        #expect(logic.log == ["open", "save", "close"])
        #expect(try OfflineProjectEditor.load(source).bytes == original.bytes)
    }
}

extension FlexPitchAnalysisTests {
    @Test func unreachableInverseAndEmptyAnalysis() throws {
        var d = try Fixture.flexed()
        let original = d.bytes
        #expect(throws: LogicProjectData.Failure.self) {
            try Fixture.apply(["field":"flex_notes", "region":"#1", "note":3, "change":["pitch_by":63.75]], to: &d)
        }
        #expect(d.bytes == original)
        for note in try Fixture.flex(d) {
            LogicProjectData.put32(&d.bytes, note.at + 40, Int(Float.nan.bitPattern))
        }
        let rows = try #require(OfflineProjectEditor.snapshot(d)["regions"] as? [[String: Any]])
        #expect(rows[0]["flex_analysis_status"] as? String == "partial")
        #expect(rows[0]["flex_partial_reason"] as? String == "no_readable_saved_notes")
    }

    @Test func unsupportedReferencesNeverBecomeBulkEdits() throws {
        for key in ["saved_note_ref", "note_ref", "region_ref", "unknown_ref"] {
            let edit: [String: Any] = ["field":"flex_notes", "region":"#1", key:"stale", "change":["pitch_by":2]]
            #expect(throws: LogicProjectData.Failure.self) {
                _ = try OfflineProjectEditor.parse(["source":"/tmp/no-source.logicx", "destination":"/tmp/copy.logicx", "edits":[edit]])
            }
        }
    }

    @Test func renderProofRequiresBothAbsolutePitches() {
        #expect(FlexPitchProof.matches(440, 493.8833, pitch: 69, delta: 2))
        #expect(!FlexPitchProof.matches(440, 440, pitch: 69, delta: 2))
        #expect(!FlexPitchProof.matches(880, 987.7666, pitch: 69, delta: 2))
    }
}

extension FlexPitchAnalysisTests {
    @Test func wrongRegionLengthIsPartial() throws {
        let fixture = try Fixture.flexed()
        let region = try fixture.regionEntry("#1")
        var d = fixture
        let snapshotSavedAnalysisComplete = try #require(d.flexSnapshot(region).first?["saved_analysis_complete"] as? Bool)
        #expect(snapshotSavedAnalysisComplete)
        let anchor = try Fixture.flex(d)[2].at + 80
        LogicProjectData.put32(&d.bytes, anchor, 882000)
        let row = try #require(d.flexSnapshot(region).first)
        #expect(row["partial_reason"] as? String == "flex_end_outside_region")
        #expect(row["saved_note_ref"] == nil)
    }

    @Test func ordinalAndUnsupportedSelectorsAreRefused() throws {
        let edit: [String: Any] = ["field":"flex_notes", "region":"#1", "note":2, "change":["pitch_by":1]]
        #expect(throws: LogicProjectData.Failure.self) {
            _ = try OfflineProjectEditor.parse(["confirmed":true, "source":"/tmp/test.logicx", "destination":"/tmp/result.logicx", "edits":[edit]])
        }
        #expect(throws: LogicProjectData.Failure.self) {
            _ = try TimelineEdit.parse(field:"flex_notes", ["region":"#1", "saved_note_ref":"old", "change":["pitch_by":1]])
        }
    }
}

extension FlexPitchAnalysisTests {
    @Test func cancellationAfterWriteClosesAndKeepsCopy() async throws {
        typealias Base = Issue1906OfflineEditorTests
        let (dir, scratch) = try Base.tempDir()
        defer { scratch.remove() }
        let original = try Fixture.flexed()
        let source = try Base.makeProject(in: dir, bytes: original.bytes)
        let target = dir.appendingPathComponent("Interrupted.logicx")
        let request = try OfflineProjectEditor.parse([
            "source": source.path, "destination": target.path,
            "edits": [["field":"flex_notes", "region":"#1", "note":2, "change":["pitch_by":2]]]
        ])
        let logic = Base.FakeLogic()
        let task = Task {
            var session = logic.session()
            let open = session.open
            session.open = { path in
                let opened = await open(path)
                withUnsafeCurrentTask { $0?.cancel() }
                return opened
            }
            let result = await OfflineProjectEditor.run(request, session: session)
            return !result.success && result.json["error"] as? String == "timeout" &&
                (result.json["copy_retained"] as? Bool ?? false) && result.json["path"] as? String == target.path
        }
        #expect(await task.value)
        #expect(logic.log == ["open", "close"])
        #expect(try OfflineProjectEditor.load(target).bytes != original.bytes)
        #expect(try OfflineProjectEditor.load(source).bytes == original.bytes)
    }
}

extension FlexPitchAnalysisTests {
    @Test func savedTargetNeedsNoEditorAndCannotFollowReplacement() async throws {
        typealias Base = Issue1906OfflineEditorTests
        let (dir, scratch) = try Base.tempDir()
        defer { scratch.remove() }
        let original = try Fixture.flexed()
        let source = try Base.makeProject(in: dir, bytes: original.bytes)
        let target = dir.appendingPathComponent("Saved.logicx")
        let params: [String: Any] = [
            "confirmed": true, "source": source.path, "destination": target.path,
            "edits": [["field":"flex_notes", "region":"#1", "note":2, "change":["pitch_by":2]]]
        ]
        let reading = OfflineProjectEditor.read(path: source.path)
        #expect(reading.success)
        let request = try OfflineProjectEditor.parse(params)
        let logic = Base.FakeLogic()
        var session = logic.session()
        session.watchOpen = {
            let watch = OfflineProjectEditor.Session.OpenWatch(logic: .current, keyboardOwner: { nil })
            return { watch?.finish() }
        }
        let result = await OfflineProjectEditor.run(request, session: session)
        #expect(result.json["front_taken_ms"] is NSNull)
        #expect(logic.log == ["open", "save", "close", "open", "save", "close"])
        #expect(result.success)
        let saved = try #require(result.json["saved_values_verified"] as? Bool)
        #expect(saved)
        #expect(result.json["flex_render_unread"] != nil)
        let replacement = try OfflineProjectEditor.load(target)
        try Data(replacement.bytes).write(to: OfflineProjectEditor.projectDataURL(source), options: .atomic)
        #expect(throws: LogicProjectData.Failure.self) {
            _ = try OfflineProjectEditor.parse(params)
        }
        let other = dir.appendingPathComponent("Stale.logicx")
        let pending = OfflineProjectEditor.Request(source: source.path, destination: other.path, owned: false,
                        operations: request.operations, flexSource: request.flexSource)
        let stopped = await OfflineProjectEditor.run(pending, session: logic.session())
        #expect(!stopped.success)
        #expect(!FileManager.default.fileExists(atPath: other.path))
    }
}

extension FlexPitchAnalysisTests {
    @Test func missingAudioRegionCannotAuthorizeNotes() throws {
        var data = try Fixture.flexed()
        let r = try data.regionEntry("#1")
        LogicProjectData.put32(&data.bytes, r.entryHead + LogicProjectData.Audio.entryOrdinalAt, 12345)
        let notes = try Fixture.flex(data)
        #expect(data.flexAnalysisIssue(r, notes: notes) == "missing_audio_region")
        let before = data.bytes
        #expect(throws: LogicProjectData.Failure.self) {
            try Fixture.apply(["field":"flex_notes","region":"#1","note":1,"change":["pitch_by":1]], to: &data)
        }
        #expect(data.bytes == before)
    }

    @Test func splitThenShiftNewOrdinal() async throws {
        typealias Base = Issue1906OfflineEditorTests
        typealias Audio = Issue1906OfflineRegionsTests
        let (dir, scratch) = try Base.tempDir()
        defer { scratch.remove() }
        let data = try Fixture.installing([(Fixture.one, 57), (Fixture.two, 61), (Fixture.three, 64),
                                           (Fixture.end, 0)], in: LogicProjectData(bytes: Audio.audioProjectBytes()))
        let source = try Base.makeProject(in: dir, bytes: data.bytes)
        let media = source.appendingPathComponent("Media/Audio Files")
        try FileManager.default.createDirectory(at: media, withIntermediateDirectories: true)
        var wav = Audio.wav(frames: 88200)
        for i in 0..<88200 {
            let word = Int16(8000 * sin(2 * Double.pi * 329.63 * Double(i) / 44100))
            wav[44 + 2*i] = UInt8(truncatingIfNeeded: word)
            wav[45 + 2*i] = UInt8(truncatingIfNeeded: word >> 8)
        }
        try Data(wav).write(to: media.appendingPathComponent("tone.wav"))
        let dst = dir.appendingPathComponent("Split.logicx")
        let edits = [Fixture.timing("flex_split", 3, ["tick":41500]),
                     Fixture.timing("flex_notes", 4, ["change":["pitch_by":2]])]
        _ = OfflineProjectEditor.read(path: source.path)
        let req = try OfflineProjectEditor.parse(["confirmed":true, "source":source.path, "destination":dst.path, "edits":edits])
        let result = await OfflineProjectEditor.run(req, session: Base.FakeLogic().session())
        #expect(result.success, "\(result.json)")
        let notes = try Fixture.flex(OfflineProjectEditor.load(dst))
        #expect(notes.count == 4)
        #expect(notes.last?.shift == 2)
    }
}

extension FlexPitchAnalysisTests {
    private func signal(_ span: Range<Int>, gain: Double = 0,
                        pitch: (Double) -> Double = { _ in 69 }) -> FlexNoteSound.Audio {
        var samples = [Float](repeating: 0, count: max(24000, span.upperBound + 2400))
        var phase = 0.0
        for i in span {
            let t = Double(i - span.lowerBound) / 48000
            phase += 2 * .pi * 440 * pow(2, (pitch(t) - 69) / 12) / 48000
            samples[i] = Float(0.3 * pow(10, gain / 20) * sin(phase))
        }
        return .init(left: samples, right: samples, region: 0)
    }

    @Test func noteLevelAndUnrelatedStereoSamples() throws {
        let span = 2400..<12000
        let a = signal(span), b = signal(span, gain: -6)
        let plan = FlexNoteSound(before: span, after: span, change: .gain(-6))
        let result = try #require(try plan.compare(a, b))
        let db = try #require(result["delta_db"] as? Double)
        #expect(abs(db + 6) < 0.01)
        #expect(throws: LogicProjectData.Failure.self) { _ = try plan.compare(a, signal(span, gain: -5.4)) }
        var right = b.right
        right[16000] = 0.1
        let other = FlexNoteSound.Audio(left: b.left, right: right, region: 0)
        #expect(throws: LogicProjectData.Failure.self) { _ = try plan.compare(a, other) }
    }

    @Test func quantizedSilenceStillRequiresIdenticalOutsidePCM() throws {
        let span = 2400..<12000
        func audio(_ db: Double, first: Float) -> FlexNoteSound.Audio {
            var samples = signal(span, gain: db).left.map { $0 == 0 ? Float(1.0 / 8388608) : $0 }
            samples[0] = first
            return .init(left: samples, right: samples, region: 0)
        }
        let plan = FlexNoteSound(before: span, after: span, change: .gain(-6))
        let a = audio(0, first: 0)
        #expect(try plan.compare(a, audio(-6, first: 0)) != nil)
        #expect(throws: LogicProjectData.Failure.self) { _ = try plan.compare(a, audio(-6, first: 1.0 / 8388608)) }
    }

    @Test func soundExtendsFortyMillisecondsPastSavedMarkers() throws {
        let span = 4800..<16800
        func extended(_ range: Range<Int>, gain: Double = 0) -> FlexNoteSound.Audio {
            signal((range.lowerBound - 1920)..<(range.upperBound + 1920), gain: gain)
        }
        let original = extended(span), quieter = extended(span, gain: -6)
        let gain = FlexNoteSound(before: span, after: span, change: .gain(-6))
        let result = try #require(try gain.compare(original, quieter))
        #expect(result["before_frames"] as? [Int] == [2880, 18720])
        for edited in [6600..<18600, 6600..<16800, 4800..<15000] {
            let timing = FlexNoteSound(before: span, after: edited, change: .timing)
            #expect(try timing.compare(original, extended(edited)) != nil)
        }

        var right = quieter.right
        right[18720] = 1.0 / 8388608
        let spill = FlexNoteSound.Audio(left: quieter.left, right: right, region: 0)
        #expect(throws: LogicProjectData.Failure.self) { _ = try gain.compare(original, spill) }
        let shared = FlexNoteSound(before: span, after: span, change: .gain(-6),
                                   othersBefore: [17000..<18000])
        #expect(try shared.compare(original, quieter) == nil)
        let unbounded = signal(0..<18720)
        #expect(try gain.compare(unbounded, quieter) == nil)
    }

    @Test func monoFringeHasBothTimeAndAmplitudeLimits() throws {
        let span = 2400..<12000
        let plan = FlexNoteSound(before: span, after: span, change: .gain(-6))
        let a = signal(span)
        func changed(_ index: Int, _ steps: Float) -> FlexNoteSound.Audio {
            var samples = signal(span, gain: -6).left
            samples[index] = steps / 8388608
            return .init(left: samples, right: samples, region: 0)
        }
        #expect(try plan.compare(a, changed(12300, 1)) != nil)
        for b in [changed(2399, 1), changed(12480, 1), changed(12300, 2)] {
            #expect(throws: LogicProjectData.Failure.self) { _ = try plan.compare(a, b) }
        }
    }

    @Test func neighbourPhaseMayChangeButAttackLevelPitchAndSilenceAreChecked() throws {
        let span = 1200..<9600, other = 12000..<21600
        let plan = FlexNoteSound(before: span, after: span, change: .gain(-6),
                                 othersBefore: [other], othersAfter: [other])
        func pair(_ db: Double, delay: Int = 0, gain: Double = 0, pitch: Double = 69,
                  tail: Float = 0) -> FlexNoteSound.Audio {
            let range = (other.lowerBound + delay)..<other.upperBound
            var samples = signal(span, gain: db).left
            samples.replaceSubrange(range, with: signal(range, gain: gain) { _ in pitch }.left[range])
            samples[23999] = tail
            return .init(left: samples, right: samples, region: 0)
        }
        let a = pair(0)
        #expect(try plan.compare(a, pair(-6, delay: 54)) != nil)
        for (b, reason) in [(pair(-6, delay: 1920), "1920"), (pair(-6, gain: 0.6), "dB"),
                            (pair(-6, pitch: 69.2), "semitones")] {
            do {
                _ = try plan.compare(a, b)
                Issue.record("Missing neighbour mismatch for \(reason)")
            } catch let LogicProjectData.Failure.outOfRange(message) {
                #expect(message.contains("note 2") && message.contains(reason))
            }
        }
        #expect(throws: LogicProjectData.Failure.self) { _ = try plan.compare(a, pair(-6, tail: 85.0 / 8388608)) }
    }

    @Test func timingRejectsDuplicateAndOccupiedDestination() throws {
        let a = 2400..<12000, b = 50400..<60000
        let moved = signal(b)
        var old = moved.left
        old.replaceSubrange(b, with: repeatElement(Float.zero, count: b.count))
        old.replaceSubrange(a, with: signal(a).left[a])
        let original = FlexNoteSound.Audio(left: old, right: old, region: 0)
        let mixed = zip(old, moved.left).map(+)
        let both = FlexNoteSound.Audio(left: mixed, right: mixed, region: 0)
        let plan = FlexNoteSound(before: a, after: b, change: .timing)
        #expect(try plan.compare(original, moved) != nil)
        var gap = moved.right
        gap[24000] = -Float.zero
        let changedGap = FlexNoteSound.Audio(left: moved.left, right: gap, region: 0)
        #expect(throws: LogicProjectData.Failure.self) { _ = try plan.compare(original, changedGap) }
        #expect(throws: LogicProjectData.Failure.self) { _ = try plan.compare(original, both) }
        #expect(throws: LogicProjectData.Failure.self) { _ = try plan.compare(both, moved) }
    }

    @Test func audibleEdgesAndSplit() throws {
        let a = 2400..<16800, b = 3840..<15600
        let plain = signal(a), moved = signal(b)
        let timing = FlexNoteSound(before: a, after: b, change: .timing)
        let reading = try #require(FlexNoteSound.measure(moved.left, near: b))
        #expect(abs(reading.edges.lowerBound - b.lowerBound) < 10)
        #expect(abs(reading.edges.upperBound - b.upperBound) < 10)
        #expect(try timing.compare(plain, moved) != nil)
        #expect(throws: LogicProjectData.Failure.self) { _ = try timing.compare(plain, plain) }
        let stepped = signal(a) { $0 < 0.15 ? 69 : 69.5 }
        let split = FlexNoteSound(before: a, after: a, change: .boundary(split: true, at: 9600))
        let join = FlexNoteSound(before: a, after: a, change: .boundary(split: false, at: 9600))
        #expect(try split.compare(plain, stepped) != nil)
        #expect(try join.compare(stepped, plain) != nil)
        #expect(try split.compare(plain, plain) == nil)
    }

    @Test func localPitchTracksVibratoAndDrift() throws {
        let span = 2400..<16800
        let plain = signal(span)
        let vibrato = signal(span) { 69 + 0.35 * sin(2 * .pi * 5 * $0) }
        let reading = try #require(FlexNoteSound.measure(vibrato.left, near: span))
        for (i, p) in reading.pitch.enumerated() {
            let t = 0.035 + Double(i) * 0.005
            #expect(abs(p - 69 - 0.35 * sin(2 * .pi * 5 * t)) < 0.05)
        }
        let flat = FlexNoteSound(before: span, after: span, change: .vibrato(from: 1, to: 0))
        #expect(try flat.compare(vibrato, plain) != nil)
        let residual = signal(span) { 69 + 0.20 * sin(2 * .pi * 5 * $0) }
        do {
            _ = try flat.compare(vibrato, residual)
            Issue.record("Residual vibrato exceeds the pitch tolerance")
        } catch let LogicProjectData.Failure.outOfRange(message) {
            #expect(message.contains("note 1") && message.contains("semitones"))
        }
        // Logic's own curve runs 7.5 ms late (#305): that much is allowed, 25 ms is not.
        func lagged(_ late: Double) -> FlexNoteSound.Audio {
            signal(span) { 69 + 0.5 * sin(2 * .pi * 5.5 * $0) - 0.5 * sin(2 * .pi * 5.5 * ($0 - late)) }
        }
        let wide = signal(span) { 69 + 0.5 * sin(2 * .pi * 5.5 * $0) }
        #expect(try flat.compare(wide, lagged(0.0075)) != nil)
        #expect(throws: LogicProjectData.Failure.self) { _ = try flat.compare(wide, lagged(0.025)) }
        #expect(throws: LogicProjectData.Failure.self) { _ = try flat.compare(wide, wide) }
        let drift = FlexNoteSound(before: span, after: span, change: .drift(start: true, by: 0.6))
        let falling = signal(span) { 69 + 0.6 * (1 - $0 / 0.3) }
        #expect(try drift.compare(plain, falling) != nil)
        #expect(throws: LogicProjectData.Failure.self) { _ = try drift.compare(falling, plain) }
        let second = signal(span) { _ in 76 }
        let chord = zip(plain.left, second.left).map { $0 + $1 }
        #expect(FlexNoteSound.measure(chord, near: span) == nil)
        #expect(FlexNoteSound.measure(Array(repeating: 0, count: 24000), near: span) == nil)
    }

    @Test func formantExplainsSavedOnlyResult() async throws {
        typealias Base = Issue1906OfflineEditorTests
        let (dir, scratch) = try Base.tempDir()
        defer { scratch.remove() }
        let source = try Base.makeProject(in: dir, bytes: Fixture.flexed().bytes)
        _ = OfflineProjectEditor.read(path: source.path)
        let request = try OfflineProjectEditor.parse([
            "confirmed": true, "source": source.path, "destination": dir.appendingPathComponent("Formant.logicx").path,
            "edits": [["field":"flex_notes", "region":"#1", "note":2, "change":["formant":50]]]
        ])
        let result = await OfflineProjectEditor.run(request, session: Base.FakeLogic().session())
        #expect(result.json["state"] as? String == "B")
        let reason = try #require(result.json["flex_render_unread"] as? String)
        #expect(reason.contains("timbre"))
    }
}

extension FlexPitchAnalysisTests {
    @Test func liveGainNeedsTwoMatchingBounces() async throws {
        typealias Base = Issue1906OfflineEditorTests
        typealias Audio = Issue1906OfflineRegionsTests
        let (dir, scratch) = try Base.tempDir()
        defer { scratch.remove() }
        let data = try Fixture.installing([(Fixture.one, 69), (Fixture.two, 61), (Fixture.three, 64),
                                           (Fixture.end, 0)], in: LogicProjectData(bytes: Audio.audioProjectBytes()))
        let source = OfflineProjectEditor.canonical(try Base.makeProject(in: dir, bytes: data.bytes))
        let media = source.appendingPathComponent("Media/Audio Files")
        try FileManager.default.createDirectory(at: media, withIntermediateDirectories: true)
        try Data(Audio.wav(frames: 88200)).write(to: media.appendingPathComponent("tone.wav"))
        let r = try data.regionEntry("#1")
        let generation = try FlexPitchLive.generation(source, data: data, region: r)
        let saved = data.savedFlexReference(data.savedFlexRegion(r), note: try Fixture.flex(data)[0])
        let token = FlexPitchLive.token(generation, saved)
        let request = try OfflineProjectEditor.parse([
            "confirmed": true, "source": source.path, "destination": dir.appendingPathComponent("Gain.logicx").path,
            "edits": [["field":"flex_notes", "region":"#1", "note_ref":token, "change":["gain_db":-6]]]
        ])
        let logic = Base.FakeLogic()
        var session = logic.session()
        func bounce(_ db: Double) -> FlexNoteSound.Audio {
            var samples = signal(65017..<93600) { _ in 64 }.left
            let second = 33768..<60000
            samples.replaceSubrange(second, with: signal(second) { _ in 61 }.left[second])
            let first = 2508..<28800
            samples.replaceSubrange(first, with: signal(first, gain: db).left[first])
            return .init(left: samples, right: samples, region: 0)
        }
        let before = bounce(0), after = bounce(-6)
        session.flexBounce = { _, start, count in
            guard start == 0, count == 0 else { return nil }
            return .init(hz: nil, audio: logic.log.contains("save") ? after : before)
        }
        let result = await OfflineProjectEditor.run(request, session: session)
        #expect(result.json["state"] as? String == "A", "\(result.json)")
        let receipt = try #require(result.json["flex_render"] as? [String: Any])
        let db = try #require(receipt["delta_db"] as? Double)
        #expect(abs(db + 6) < 0.01)
        #expect(logic.log == ["open", "close", "open", "save", "close", "open", "save", "close", "open", "close"])
    }
}
