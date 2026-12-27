"""Joined audio clock, owned project and export checks without a running host."""
import io
from pathlib import Path
from tempfile import TemporaryDirectory
import unittest

import mido

from .score_project import package


def fixture(folder):
    from .livekit.probe_1752 import fixture as make
    from hashlib import sha256
    score, raw, recover = make(folder)
    def simulated(project, epoch):
        tracks = [dict(slot=i+1, region=l.region, strip=i+1, part=l.region, epoch=epoch,
                       role="noise" if i == 0 else "tonal") for i, l in enumerate(score.lines)]
        return recover(raw, dict(source="fixture", project=project, epoch=epoch,
                                 export=sha256(raw).hexdigest(), tracks=tracks))
    return score, raw, simulated


class Populated(unittest.TestCase):
    def test_shared_clock_and_diagnostic_voices(self):
        from .score_rebuild import instruments, runner
        with TemporaryDirectory() as folder:
            root = Path(folder).resolve()
            score, raw, recover = fixture(root)
            doc = mido.MidiFile(file=io.BytesIO(raw))
            self.assertFalse(any(m.type in ("time_signature", "set_tempo") for m in doc.tracks[0]))
            aligned, plan = recover("copy", 1)
            self.assertEqual(plan["timeline"]["meters"], [["0", 4, 4], ["8", 6, 8]])
            self.assertEqual(plan["timeline"]["tempi"], [["0", 500000], ["8", 600000]])
            self.assertTrue(plan["complete"], plan["diagnostics"])
            self.assertEqual(plan["timeline"]["evidence"]["downbeat_errors"], [0]*5)
            self.assertEqual(len(plan["voices"]), sum(len(l.rows) for l in score.lines))
            from .livekit.probe_1752 import check_attacks
            check_attacks(score, raw, plan)
            voice = next(iter(plan["voices"].values()))
            voice["attack_frame"] += 1
            with self.assertRaisesRegex(ValueError, "attack_assignment"):
                check_attacks(score, raw, plan)
            for line in score.lines:
                instruments.load(*runner.program_files(root, line))

    def test_observed_strips_and_conductor_only_import(self):
        from .score_project.populated import observed, conductor
        from .score_rebuild import midi, beat
        from .livekit.probe_1752 import fixture
        from dataclasses import replace
        from unittest.mock import Mock
        from hashlib import sha256
        with TemporaryDirectory() as folder:
            root = Path(folder).resolve()
            score, _, recover = fixture(root)
            copy = root/"copy.logicx"
            copy.mkdir()
            host = Mock()
            host.doc.return_value = copy
            host.rows.return_value = (["x", "y", "z"], [])
            host.same.side_effect = lambda a,b: a == b
            host.mapping.return_value = {l.region:(r,None) for l,r in zip(score.lines,"zyx")}
            doc = mido.MidiFile(file=io.BytesIO(midi.smf(replace(score, clock=beat.Clock.make([500000]*5)))))
            doc.ticks_per_beat = 480
            for track in doc.tracks:
                for msg in track:
                    msg.time //= 2
            buf = io.BytesIO()
            doc.save(file=buf)
            raw = buf.getvalue()
            base = observed(host, root/"source.logicx", copy, raw, {l.region:("noise" if not i else "tonal")
                                                               for i,l in enumerate(score.lines)})
            self.assertEqual([r["strip"] for r in base["tracks"]], [3,2,1])
            aligned, plan = recover(raw, base)
            from .livekit.probe_1752 import check_coverage
            check_coverage(score, raw, base, recover, plan)
            with self.assertRaisesRegex(ValueError, "missing_attack_accepted"):
                check_coverage(score, raw, base, lambda *a, **kw: (aligned, plan), plan)
            self.assertEqual(plan["baseline"], sha256(raw).hexdigest())
            clock = mido.MidiFile(file=io.BytesIO(conductor(aligned, plan, raw)))
            self.assertEqual(len(clock.tracks), 1)
            self.assertTrue(all(m.type in ("time_signature","set_tempo","end_of_track") for m in clock.tracks[0]))
            tick = 0
            changes = []
            for msg in clock.tracks[0]:
                tick += msg.time
                if msg.type == "time_signature":
                    changes.append((tick,msg.numerator,msg.denominator))
            self.assertEqual(changes, [(0,4,4),(3840,6,8)])
            host.rows.return_value = (["x","y","y","z"], [])
            with self.assertRaisesRegex(ValueError, "ambiguous_strip"):
                observed(host, root/"source.logicx", copy, raw, dict.fromkeys(host.mapping(), "tonal"))

    def test_clock_import_has_a_silent_region_and_requires_both_transitions_before_cleanup(self):
        from .score_project.populated import clock_import, verify_clock_import, CLOCK_REGION
        from .score_performance.wire import inspect_song
        from hashlib import sha256

        def dump(doc):
            out = io.BytesIO()
            doc.save(file=out)
            return out.getvalue()

        before = (Path(__file__).parent/"fixtures/logic13-1752.mid").read_bytes()
        doc = mido.MidiFile(file=io.BytesIO(before))
        titles = {t.name: "Studio Grand" for t in doc.tracks[1:]}
        doc.tracks[0].insert(-1, mido.MetaMessage("set_tempo", tempo=600000))
        doc.tracks[0].insert(-1, mido.MetaMessage("time_signature", numerator=6, denominator=8))
        aligned = dump(doc)
        plan = dict(complete=True, diagnostics=[], baseline=sha256(before).hexdigest(),
                    sha256=sha256(aligned).hexdigest())
        payload = clock_import(aligned, plan, before)
        clock, carrier = inspect_song(payload)["tracks"]
        self.assertEqual([e["bytes"] for e in clock if e["tick"] == 3840],
                         [[255,81,3,9,39,192], [255,88,4,6,3,24,8]])
        self.assertEqual([(e["tick"], e["bytes"]) for e in carrier if e["bytes"][0] != 255],
                         [(0,[176,11,127]), (9599,[176,11,127])])
        track = mido.MidiFile(file=io.BytesIO(payload)).tracks[1]
        self.assertEqual(track.name, CLOCK_REGION)
        track.insert(0, mido.MetaMessage("channel_prefix", channel=0))
        track.insert(2, mido.MetaMessage("instrument_name", name="Studio Grand"))
        doc.tracks.insert(2, track)
        verify_clock_import(aligned, dump(doc), titles)
        with self.assertRaisesRegex(ValueError, "missing_clock_region"):
            verify_clock_import(aligned, before, titles)
        for i in (-2, -3):
            event = doc.tracks[0].pop(i)
            with self.assertRaisesRegex(ValueError, "track=0"):
                verify_clock_import(aligned, dump(doc), titles)
            doc.tracks[0].insert(i+1, event)
        track.insert(3, mido.Message("note_on", note=60))
        with self.assertRaisesRegex(ValueError, "unexpected_clock_region"):
            verify_clock_import(aligned, dump(doc), titles)

    def test_logic13_import_requires_every_measured_controller_and_wheel_step(self):
        from dataclasses import replace
        from .livekit.probe_1752 import check_import
        from .score_rebuild import beat
        # The 02:02 Korean run, exported from this synthetic fixture after saving and reopening.
        raw = (Path(__file__).parent/"fixtures/logic13-1752.mid").read_bytes()
        with TemporaryDirectory() as folder:
            score, _, _ = fixture(Path(folder).resolve())
        setup = replace(score, clock=beat.Clock.make([500000]*5))
        titles = {line.region: "Studio Grand" for line in setup.lines}
        self.assertEqual(check_import(setup, raw, titles)["maxTicks"], 0)
        for track, index, field, value in (
                (0, 0, "numerator", 3), (0, 1, "key", "G"), (0, 2, "hours", 2),
                (1, 0, "channel", 1), (1, 18, "value", 38), (1, 18, "time", 31),
                (2, 5, "velocity", 63), (2, 11, "pitch", -3840),
                (3, 11, "remove", None), (1, 18, "duplicate", None)):
            with self.subTest(track=track, field=field):
                doc = mido.MidiFile(file=io.BytesIO(raw))
                lane = doc.tracks[track]
                if field == "remove":
                    delta = lane.pop(index).time
                    lane[index].time += delta
                elif field == "duplicate":
                    lane.insert(index+1, lane[index].copy(time=0))
                else:
                    setattr(lane[index], field, value)
                out = io.BytesIO()
                doc.save(file=out)
                with self.assertRaisesRegex(ValueError, rf"track={track} index=\d+ expected=.+ actual=.+"):
                    check_import(setup, out.getvalue(), titles)

    def test_recovered_probe_keeps_stage_files(self):
        from .livekit.probe_1752 import remove_recovered
        with TemporaryDirectory() as folder:
            root = Path(folder)/"Stages"
            stage = root/"Build/Fixture/Host/baseline.mid"
            stage.parent.mkdir(parents=True)
            stage.write_bytes(b"stage")
            remove_recovered(root, {"originals-and-restoration"})
            self.assertEqual(stage.read_bytes(), b"stage")

    def test_native_subset_and_marker_loss_retry(self):
        from .score_rebuild.locales import missing_markers, convert_markers
        from unittest.mock import Mock
        from .score_rebuild.storage import Refuse
        self.assertEqual(missing_markers(["A","B"], [[["AXCell","A"]]]), ["B"])
        with self.assertRaises(ValueError):
            missing_markers(["A","B"], [[["AXCell","other"]]])
        s = Mock()
        retry = Mock()
        with unittest.mock.patch("Scripts.score_rebuild.locales.markers",
                                 side_effect=[Refuse("native_markers_changed"), None]) as mark:
            convert_markers(s, retry)
            retry.assert_called_once_with()
            mark.assert_called_with(s, verify_cleanup=True, retain=True)

    def test_wrong_named_bank_and_cold_restart(self):
        from .livekit.probe_1754 import mislabeled, cold
        from .score_rebuild import proof
        from unittest.mock import Mock
        with TemporaryDirectory() as folder:
            root = Path(folder).resolve()
            score, _, _ = fixture(root)
            correct = proof.expected(root, score)
            bad = proof.expected(mislabeled(root, score), score)
            self.assertEqual(correct["Keys 1"].keys(), bad["Keys 1"].keys())
            self.assertNotEqual(correct["Keys 1"], bad["Keys 1"])
            self.assertEqual(correct["Keys 2"], bad["Keys 2"])
            s = Mock(own=None, policy=None, output=None, collection=None)
            s.windows.return_value = []
            live = Mock()
            live.read_document_count.return_value = 1
            with self.assertRaisesRegex(ValueError, "unsafe_restart"):
                cold(s, live)

    def test_pending_preference_protects_workspace(self):
        from .livekit.probe_1752 import remove_recovered
        with TemporaryDirectory() as folder:
            root = Path(folder)/"run"
            record = root/"Preferences/policy.json"
            record.parent.mkdir(parents=True)
            record.write_text("pending")
            with self.assertRaises(ValueError):
                remove_recovered(root, {"originals-and-restoration"})
            self.assertTrue(record.exists())
            record.unlink()
            with self.assertRaises(ValueError):
                remove_recovered(root, set())
            self.assertTrue(root.exists())
            remove_recovered(root, {"originals-and-restoration"})
            self.assertFalse(root.exists())

    def test_sheet_reveals_type_and_details_and_records_what_was_seen(self):
        from .score_rebuild.logic import UI
        from unittest.mock import patch
        ui = object.__new__(UI)
        ui.locale = "en-US"
        w = dict(Role="AXWindow", Title="Untitled 1 - Tracks")
        sheet = dict(Role="AXSheet", Title="New Track")
        choices = [dict(Role="AXButton", Title="MIDI")]
        presses, rows = [], []
        ui.same = lambda a,b: a is b
        ui.at = lambda window: self.assertIs(window, w)
        ui.v = lambda e,k: e.get(k)
        ui.walk = lambda e, depth=10: [(item,item["Role"]) for item in
                                      ([sheet] if e is w and choices else choices)]
        ui.record_step = lambda **row: rows.append(row)
        def press(e, window, **kw):
            presses.append(e["Title"])
            if e["Title"] == "MIDI":
                choices[:] = [dict(Role="AXRadioButton", Title="Software Instrument", Value=0)]
            elif e["Title"] == "Software Instrument":
                e["Value"] = 1
                choices.append(dict(Role="AXDisclosureTriangle", Title="Details", Expanded=False))
            elif e["Title"] == "Details":
                choices.extend([dict(Role="AXPopUpButton", Value="Default Patch"),
                                dict(Role="AXPopUpButton", Title="Stereo Output"),
                                dict(Role="AXTextField", Identifier="_NS:597", Value="1"),
                                dict(Role="AXButton", Title="Create")])
            else:
                choices.clear()
        ui.press = press
        with patch("Scripts.score_rebuild.logic.read", return_value=[w]):
            ui.new_track(w, sheet)
        self.assertEqual(presses, ["MIDI","Software Instrument","Details","Create"])
        self.assertEqual(rows[0]["observed"]["buttons"][0]["title"], "MIDI")
        ui.own, ui.created, ui.initial = w, True, []
        ui.done = lambda window: False
        choices.append(dict(Role="AXButton", Title="Cancel"))
        with self.assertRaisesRegex(RuntimeError, "unowned"):
            ui.cancel_new_track(w, sheet.copy())
        ui.cancel_new_track(w, sheet)
        self.assertEqual(presses[-1], "Cancel")

    def test_track_sheet_census_and_menu_detection(self):
        from . import ui_flows
        from .locale_labels import SUPPORTED_LOCALES
        import json
        for locale in SUPPORTED_LOCALES:
            with self.subTest(locale=locale):
                path = ui_flows.ROOT/f"docs/observations/evidence/2026-12-12-{locale}-navigation-free.census.jsonl"
                with path.open() as stream:
                    self.assertEqual(ui_flows.detect_locale(json.loads(next(stream))["menu_bar"]), locale)
                self.assertEqual(ui_flows.track_sheet(locale)["toggle"], "_NS:54")
        if Path("/Applications/Logic Pro.app").exists():
            self.assertEqual(ui_flows.menu("settings_general", "de-DE")[0], "Logic Pro")
            self.assertEqual(ui_flows.label("기본 패치", "Default patch", "de-DE"), "Standardpatch")
        self.assertEqual(ui_flows.track_sheet("de-DE")["count"], "_NS:602")
        self.assertEqual(ui_flows.track_sheet("fr-FR")["details"], "Détails")

    def test_conflicting_track_selection_and_failed_cleanup_trace(self):
        from .score_rebuild.logic import UI
        from .livekit.probe_1752 import restore
        from unittest.mock import patch, Mock
        ui = object.__new__(UI)
        ui.locale = "en-US"
        ui.at = lambda w: None
        ui.same = lambda a,b: a is b
        ui.v = lambda e,k: e.get(k)
        sheet = dict(Title="New Track")
        group = dict(Description="MIDI, External MIDI, selected")
        radio = dict(Description="Software Instrument", Value=1)
        ui.walk = lambda e, depth=10: ([(sheet,"AXSheet")] if e == "w" else
                                      [(group,"AXGroup"), (radio,"AXRadioButton")])
        ui.press = Mock()
        with self.assertRaisesRegex(RuntimeError, "contradictory"):
            ui.new_track("w", sheet)
        ui.press.assert_not_called()
        ui.record_step = Mock(side_effect=OSError("full disk"))
        with patch("Scripts.score_rebuild.logic.read", return_value=[]), patch(
                "Scripts.livekit.probe_1752.cleanup") as cleanup:
            restore(ui)
            cleanup.assert_called_once_with(ui)
        self.assertIsNone(ui.record_step)
        self.assertIn("full disk", ui.trace_error)
        from .score_rebuild import logic
        session = object.__new__(logic.Session)
        session.root = Path("/unused")
        session.record_step = None
        with patch.object(logic, "_JOURNAL", []), patch.object(Path, "open", side_effect=OSError("disk full")) as writer:
            session.log("restoring", {})
            session.log("closing", {})
            writer.assert_called_once()
        self.assertIn("disk full", session.trace_error)

    def test_note_deletion_preserves_every_independent_reading(self):
        from .score_project.populated import check_empty_state
        original = dict(channels=[dict(pan=0)], routing=[1], effects=["zone"],
                        automation=[], markers=[], tempo_map=[], time_signatures=[])
        for field in original:
            with self.subTest(field=field), self.assertRaisesRegex(ValueError, field):
                check_empty_state(original, dict(original, **{field: [42]}))

    def test_saved_owners_do_not_collapse_duplicate_strip_names(self):
        import sys
        from unittest.mock import patch
        with patch.object(sys, "path", [str(Path(__file__).parent/name) for name in
                                       ("livekit","song_rebuild")] + sys.path):
            import session_build, project_edits
        import struct
        def strip(owner, dest):
            p = bytearray(256)
            p[24:26] = b"\1\1"
            p[60:64] = b"Keys"
            p[-48], p[-32] = owner, dest
            return b"OCuA", owner, 65535, bytes(p)
        def routes(dest):
            with patch.object(session_build, "records", return_value=[strip(1,dest),strip(2,0)]):
                return session_build.routes_on_disk(None, by_owner=True)
        self.assertNotEqual(routes(2), routes(0))
        with TemporaryDirectory() as tmp:
            path = Path(tmp)
            file = project_edits.data(path)
            file.parent.mkdir(parents=True)
            def snapshot(zone):
                raw = bytes(24) + struct.pack("<4s10xH12xI4x", b"OCuA",1,256) + bytes(256)
                for owner in (1,2):
                    payload = bytes(120) + b"Sampler\0" + (zone if owner == 1 else b"B")
                    raw += struct.pack("<4s10xH12xI4x", b"UCuA",owner,len(payload)) + payload
                file.write_bytes(raw)
                return project_edits.effects(path, by_owner=True)
            self.assertNotEqual(snapshot(b"A"), snapshot(b"C"))
            state = {k: [] for k in project_edits.SAME}
            state["channels"] = [dict(pan=0)]
            def server(command, **params):
                return dict(path=str(path), success=True, project=state)
            before = project_edits.saved_mix(server, path)
            state["channels"] = [dict(pan=50)]
            from .score_project.populated import check_empty_state
            with self.assertRaisesRegex(ValueError, "channels"):
                check_empty_state(before, project_edits.saved_mix(server, path))

    def test_failure_rows_preserve_first_cause_and_separate_cleanup(self):
        from .livekit.probe_1752 import outcomes
        from .score_rebuild.logic import failure
        try:
            raise RuntimeError("patch missing")
        except RuntimeError as error:
            reason = failure(error)
        rows = list(outcomes(("grid","coverage","cleanup"), set(),
                             {"grid": reason, "cleanup": "close failed"}))
        self.assertRegex(rows[0], r"patch missing .*test_score_populated.py:\d+")
        self.assertEqual(rows[1], "FAIL coverage not run, because grid failed")
        self.assertEqual(rows[2], "FAIL cleanup close failed")

    def test_live_revision_uses_owner_document_and_music_while_original_stays_sealed(self):
        from .score_project.populated import editing, writable
        from types import SimpleNamespace
        import shutil
        with TemporaryDirectory() as folder:
            root = Path(folder).resolve()
            source = root/"Original.logicx"
            data = Path("Alternatives/000/ProjectData")
            (source/data).parent.mkdir(parents=True)
            (source/data).write_bytes(b"music")
            log = []
            host = SimpleNamespace(created=False, own=None, path=None, root=root,
                                   music_reader=lambda path: (path/data).read_bytes().split(b":")[0],
                                   log=lambda name, row: log.append(row))
            host.doc = lambda w: host.path
            sealed = package.fingerprint(source)
            with editing(host, source, sealed) as copy:
                host.path, host.own = copy, "window"
                auto = copy/data.parent/"Autosave/.songData"
                auto.parent.mkdir()
                auto.write_bytes(b"rotation")
                replacement = copy/"saved"
                replacement.write_bytes(b"music:normalized")
                replacement.replace(copy/data)
                self.assertTrue(writable(host))
                (copy/"other.txt").write_text("new")
                for _ in range(2):
                    with self.assertRaisesRegex(ValueError, "other.txt"):
                        writable(host)
                (copy/"other.txt").unlink()
                self.assertTrue(any(row["file"].endswith(".songData") and row["class"] == "transient" for row in log))
                self.assertTrue(any(row.get("file") == "other.txt" and row["class"] == "unexplained" for row in log))
                host.doc = lambda w: source
                with self.assertRaisesRegex(ValueError, "copy_changed"):
                    writable(host)
                host.doc = lambda w: copy
                (copy/data).write_bytes(b"other music")
                with self.assertRaisesRegex(ValueError, "copy_changed"):
                    writable(host)
                (copy/data).write_bytes(b"music")
            self.assertEqual(package.fingerprint(source), sealed)
            host.path = host.own = None
            with self.assertRaisesRegex(ValueError, "copy_changed"):
                with editing(host, source, sealed) as copy:
                    host.path, host.own = copy, "window"
                    moved = copy.rename(root/"old.logicx")
                    shutil.copytree(moved, copy)
                    with self.assertRaisesRegex(ValueError, "copy_changed"):
                        writable(host)
            host.path = host.own = None
            with self.assertRaisesRegex(ValueError, "source_changed"):
                with editing(host, source, sealed):
                    (source/"WindowImage.jpg").write_bytes(b"unexpected")

    def test_saved_logic_packages_preserve_music_during_autosave_and_preview_rotation(self):
        from .score_project.populated import editing, writable
        from types import SimpleNamespace
        from unittest.mock import patch
        import sys
        cache = Path.home()/".hermes/cache/logic-cto/astra"
        sources = list((cache/"liveq/done/song-1755.out/run").rglob("Original.logicx"))
        sources.extend((cache/"session-cache").glob("Flat.stage/Flat.logicx"))
        if not sources:
            self.skipTest("requires a retained Logic package")
        with patch.object(sys, "path", [str(Path(__file__).parent/name) for name in
                                       ("livekit","song_rebuild")] + sys.path):
            from project_edits import effects
            from session_build import routes_on_disk
            from probe_1906 import sequences
        for source in sources:
            with self.subTest(package=source.name), TemporaryDirectory() as folder:
                sealed = package.fingerprint(source)
                root = Path(folder).resolve()
                def read(path):
                    return routes_on_disk(path, by_owner=True), sequences(path), effects(path, by_owner=True)
                host = SimpleNamespace(created=False, path=None, root=root, own=None,
                                       music_reader=read, doc=lambda w: host.path)
                with editing(host, source, sealed) as work:
                    host.own, host.path = "window", work
                    original = read(work)
                    alt = work/"Alternatives/000"
                    auto = alt/"Autosave/.songData"
                    auto.parent.mkdir(exist_ok=True)
                    auto.write_bytes(b"rotation")
                    (alt/"PreviewMovie.mp4").unlink(missing_ok=True)
                    (alt/"DisplayState.plist").write_bytes(b"new window")
                    self.assertTrue(writable(host))
                    auto.unlink()
                    self.assertTrue(writable(host))
                    self.assertEqual(read(work), original)
                self.assertEqual(package.fingerprint(source), sealed)

    def test_guarded_copy_is_live_only_inside_its_own_revision(self):
        from .score_project.populated import editing, writable
        from types import SimpleNamespace
        with TemporaryDirectory() as folder:
            root = Path(folder).resolve()
            source = root / "Source.logicx"
            data = Path("Alternatives/000/ProjectData")
            (source/data).parent.mkdir(parents=True)
            (source/data).write_bytes(b"populated")
            host = SimpleNamespace(created=False, path=None, root=root, own=None)
            with editing(host, source, package.fingerprint(source)) as work:
                self.assertNotEqual(work, source)
                host.path = work
                self.assertTrue(writable(host))
                host.path = source
                with self.assertRaisesRegex(package.Incomplete, "copy_changed"):
                    writable(host)
                host.path = work
                (work/data).write_bytes(b"replaced")
                with self.assertRaisesRegex(package.Incomplete, "copy_changed"):
                    writable(host)
            self.assertFalse(writable(host))

    def test_conductor_and_no_notes_edits_are_absolute_and_complete(self):
        from .score_project.populated import tempo_edits, delete_notes
        with TemporaryDirectory() as folder:
            score, raw, recover = fixture(Path(folder).resolve())
            aligned, plan = recover("copy", 1)
            doc = mido.MidiFile(file=io.BytesIO(aligned))
            doc.ticks_per_beat = 480
            for track in doc.tracks:
                for msg in track:
                    msg.time //= 2
            change = next(m for m in doc.tracks[0] if m.type == "set_tempo" and m.tempo == 600000)
            index = doc.tracks[0].index(change)
            doc.tracks[0][index+1].time += change.time
            doc.tracks[0].remove(change)
            def baseline():
                out = io.BytesIO()
                doc.save(file=out)
                return out.getvalue()
            self.assertEqual(tempo_edits(aligned, plan, baseline()),
                             [dict(field="tempo_add", tick=46080, value=100.)])
            with self.assertRaisesRegex(ValueError, "meter_changed"):
                next(m for m in doc.tracks[0] if m.type == "time_signature").numerator = 3
                tempo_edits(aligned, plan, baseline())
            self.assertEqual([e["region"] for e in delete_notes(aligned)], [l.region for l in score.lines])

    def test_logic_export_retains_markers_wheels_and_release_velocities(self):
        from .score_rebuild_roundtrip import aligned_export
        with TemporaryDirectory() as folder:
            score, _, recover = fixture(Path(folder).resolve())
            raw, plan = recover("copy", 4)
            doc = mido.MidiFile(file=io.BytesIO(raw))
            doc.ticks_per_beat = 480
            for lane in doc.tracks:
                for m in lane:
                    m.time //= 2
            titles = {l.region: l.name for l in score.lines}
            for lane in doc.tracks[1:]:
                lane.insert(1, mido.MetaMessage("instrument_name", name=titles[lane.name]))

            def compare():
                out = io.BytesIO()
                doc.save(file=out)
                return aligned_export(raw, plan, out.getvalue(), titles=titles)

            self.assertEqual(compare()["maxTicks"], 0)
            for part, kind, attr in [(0, "marker", "text"), (1, "note_off", "velocity"),
                                     (2, "pitchwheel", "pitch"), (3, "instrument_name", "name")]:
                msg = next(m for m in doc.tracks[part] if m.type == kind)
                before = getattr(msg, attr)
                setattr(msg, attr, "wrong" if isinstance(before, str) else before+1)
                with self.assertRaises(ValueError):
                    compare()
                setattr(msg, attr, before)

    def test_edit_success_without_independent_package_is_refused(self):
        from unittest.mock import Mock
        from .score_project.populated import edit_copy
        with TemporaryDirectory() as folder:
            root = Path(folder).resolve()
            source = root / "Copy.logicx"
            data = source / "Alternatives/000/ProjectData"
            data.parent.mkdir(parents=True)
            data.write_bytes(b"before")
            live = Mock()
            live.read_document_count.return_value = 0
            live.call.return_value = ({"success": True}, False)
            with self.assertRaises(package.Incomplete):
                edit_copy(live, source, root/"New.logicx", [dict(field="tempo", value=100)])
            live.read_document_count.return_value = 1
            with self.assertRaisesRegex(package.Incomplete, "unexpected_document"):
                edit_copy(live, source, root/"New.logicx", [dict(field="tempo", value=100)])
            self.assertEqual(live.call.call_count, 1)

    def test_restore_mutes_after_failed_part_and_after_wrong_path(self):
        from .score_project.populated import bounce_set
        from unittest.mock import Mock
        with TemporaryDirectory() as folder:
            s = Mock(root=Path(folder), titles={"A": "Solo", "B": "Keys"})
            original = {"A": False, "B": False}
            state = original.copy()
            s.mute_state.side_effect = lambda: state.copy()
            s.inspector_mutes.side_effect = s.mute_state
            s.set_mutes.side_effect = state.update
            spec = dict(tracks=[dict(id="A", mute=False), dict(id="B", mute=True)])
            s.inspector_mutes.side_effect = lambda: original.copy()
            with self.assertRaisesRegex(package.Incomplete, "mute_unconfirmed"):
                bounce_set(s, s.root, {"Solo": spec})
            s.bounce.assert_not_called()
            s.inspector_mutes.side_effect = s.mute_state
            for error in (KeyboardInterrupt, package.Incomplete):
                s.bounce.side_effect = KeyboardInterrupt if error is KeyboardInterrupt else None
                with self.assertRaises(error):
                    bounce_set(s, s.root, {"Solo": spec})
                self.assertEqual(state, original)
                s.restore_output.assert_called()

    def test_two_real_file_matrices_use_independent_empty_export_and_exact_clock(self):
        from .test_score_bounces import Host, revision, score_bytes
        from .score_project.populated import matrices
        from unittest.mock import Mock, patch
        from .score_bounces.plan import RenderError
        with TemporaryDirectory() as folder:
            root = Path(folder).resolve()
            plan = revision()
            s = Mock(root=root, titles=dict(main="bass", sub="bass", melody="lead"))
            host = Host()
            s.mute_state.side_effect = lambda: dict.fromkeys(s.titles, False) if "tracks" not in host.state else {
                t["id"]: t["mute"] for t in host.state["tracks"]}
            def mute(states):
                host.state = dict(score=plan["empty_score" if s.path == empty else "score"],
                                  tracks=[dict(id=k, part="lead" if k == "melody" else "bass", mute=v)
                                          for k, v in states.items()])
            s.inspector_mutes.side_effect = s.mute_state
            s.set_mutes.side_effect = mute
            s.bounce.side_effect = lambda name: host.bounce(s.root/(name+".wav"))
            primary, empty = root/"Full.logicx", root/"Empty.logicx"
            def opened(path):
                s.path = path
            s.reopen.side_effect = opened
            s.project.return_value = "window"
            s.doc.side_effect = lambda w: s.path
            s.mapping.return_value = s.titles
            s.export_bytes.side_effect = lambda label: score_bytes(s.path == empty)
            with patch("Scripts.score_project.populated.check_strips"):
                result = matrices(s, primary, empty, plan, {}, lambda: None, deterministic=True)
                self.assertTrue(result["repeat"]["identical"])
                self.assertEqual(s.bounce.call_count, 14)
                self.assertEqual(s.close.call_count, 4)
                s.export_bytes.side_effect = lambda label: score_bytes(s.path == empty, "controller")
                s.root = root/"Next"
                s.root.mkdir()
                with self.assertRaisesRegex(RenderError, "changed_score"):
                    matrices(s, primary, empty, plan, {}, lambda: None, deterministic=True)
                self.assertEqual(s.bounce.call_count, 14)

                s.root = root/"Swap"
                s.root.mkdir()
                s.export_bytes.side_effect = lambda label: score_bytes(s.path == empty)
                def substitute():
                    for path in (s.root/"first").glob("*.wav"):
                        other = path.with_suffix(".swap")
                        other.write_bytes(path.read_bytes())
                        other.replace(path)
                        break
                with self.assertRaisesRegex(RenderError, "changed_inventory"):
                    matrices(s, primary, empty, plan, {}, substitute, deterministic=True)

    def test_cleanup_must_preserve_native_markers_and_every_musical_event(self):
        from .score_project.populated import check_cleanup
        from .test_score_exchange import score, SECTIONS
        raw = score(ppq=480)
        clean = score(ppq=480, helpers=False)
        check_cleanup(raw, clean, SECTIONS[1:])
        # Logic 13.0 exports each helper as channel prefix, name, strip name, two controllers, end.
        doc = mido.MidiFile(file=io.BytesIO(raw))
        for lane in doc.tracks:
            if lane.name in [label for _, label in SECTIONS[1:]]:
                lane.insert(0, mido.MetaMessage("channel_prefix", channel=0, time=lane[0].time))
                lane[1].time = 0
                lane.insert(2, mido.MetaMessage("instrument_name", name="Studio Grand"))
        exported = io.BytesIO()
        doc.save(file=exported)
        check_cleanup(exported.getvalue(), clean, SECTIONS[1:])
        for issue in ("controller", "marker", "meter"):
            with self.assertRaises(ValueError):
                check_cleanup(raw, score(ppq=480, helpers=False, fault=issue), SECTIONS[1:])
        with self.assertRaises(ValueError):
            check_cleanup(score(ppq=480, fault="sounding"), clean, SECTIONS[1:])

    def test_clock_transfer_cannot_hide_a_changed_source_event_or_timecode(self):
        from .score_project.populated import tempo_edits
        from .score_rebuild_roundtrip import aligned_export
        with TemporaryDirectory() as folder:
            score, _, recover = fixture(Path(folder).resolve())
            raw, plan = recover("copy", 5)
            doc = mido.MidiFile(file=io.BytesIO(raw))
            doc.ticks_per_beat = 480
            for lane in doc.tracks:
                for m in lane:
                    m.time //= 2
            titles = {l.region: l.name for l in score.lines}
            for lane in doc.tracks[1:]:
                lane.insert(1, mido.MetaMessage("instrument_name", name=titles[lane.name]))
            doc.tracks[0].insert(0, mido.MetaMessage("smpte_offset", hours=2))
            buf = io.BytesIO()
            doc.save(file=buf)
            with self.assertRaises(ValueError):
                aligned_export(raw, plan, buf.getvalue(), titles=titles)
            doc.tracks[0].pop(0)
            change = next(m for m in doc.tracks[0] if m.type == "set_tempo" and m.tempo == 600000)
            index = doc.tracks[0].index(change)
            doc.tracks[0][index+1].time += change.time
            doc.tracks[0].remove(change)
            next(m for m in doc.tracks[1] if m.type == "note_on").note += 1
            buf = io.BytesIO()
            doc.save(file=buf)
            with self.assertRaises(ValueError):
                tempo_edits(raw, plan, buf.getvalue())

    def test_interrupted_native_write_leaves_no_partial_output(self):
        from .score_project.populated import bounce_set
        from unittest.mock import Mock
        with TemporaryDirectory() as folder:
            s = Mock(root=Path(folder), titles={"A": "Solo"})
            s.mute_state.return_value = {"A": False}
            s.inspector_mutes.side_effect = s.mute_state
            def interrupted(name):
                (s.root/(name+".wav")).write_bytes(b"RIFF")
                raise KeyboardInterrupt()
            s.bounce.side_effect = interrupted
            spec = dict(tracks=[dict(id="A", mute=False)], range=[0, 44100])
            with self.assertRaises(KeyboardInterrupt):
                bounce_set(s, s.root, {"Solo": spec})
            self.assertEqual(list(s.root.iterdir()), [])
            s.restore_output.assert_called_once()
