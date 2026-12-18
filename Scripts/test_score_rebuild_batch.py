"""Exercise restart boundaries without launching Logic."""
from pathlib import Path
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import patch

from Scripts.score_rebuild import schedule as batch


class BatchTests(unittest.TestCase):
    def setUp(self):
        temp = TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name).resolve()

    def test_mix_checks_only_active_solos_through_the_last_frame(self):
        import numpy as np
        import soundfile as sf
        from types import SimpleNamespace as Obj

        lines = [Obj(name=name, muted=name == "Guide") for name in ("Bass", "Keys", "Guide")]
        bass = np.zeros((65537, 2))
        bass[0, 0] = .25
        keys = np.zeros_like(bass)
        keys[-1, 1] = .125
        guide = -keys / 2
        for line, pcm in zip(lines, (bass, keys, guide)):
            sf.write(self.root / (line.name + ".wav"), pcm, 44100, subtype="PCM_24")
        for label, pcm, expected in [
                ("rounding", bass + keys + 2 ** -23, []),
                ("missing", bass, ["nonadditive_output"]),
                ("leaked", bass + keys + guide, ["nonadditive_output"])]:
            with self.subTest(label=label):
                sf.write(self.root / "Mix.wav", pcm, 44100, subtype="PCM_24")
                report = dict(failures=[])
                batch.audit_mix(self.root, lines, report)
                self.assertEqual(report["failures"], expected)
                self.assertEqual(report["mixPeak"], pcm.max())
                self.assertEqual(report["mixResidualPeak"], np.abs(pcm - bass - keys).max())

    def test_float_pre_master_mix_may_exceed_full_scale_but_must_stay_additive(self):
        import numpy as np
        import soundfile as sf
        from types import SimpleNamespace as Obj
        from .score_rebuild.storage import Refuse

        lines = [Obj(name=name, muted=False) for name in ("Bass", "Keys")]
        bass = np.full((64, 2), .75)
        for line in lines:
            sf.write(self.root / (line.name + ".wav"), bass, 44100, subtype="FLOAT")
        sf.write(self.root / "Mix.wav", bass * 2, 44100, subtype="FLOAT")
        report = dict(failures=[])
        batch.audit_mix(self.root, lines, report, headroom=False)
        self.assertEqual((report["failures"], report["mixPeak"]), ([], 1.5))
        report = dict(failures=[])
        batch.audit_mix(self.root, lines, report)
        self.assertEqual(report["failures"], ["mix_headroom"])
        sf.write(self.root / "Keys.wav", bass, 44100, subtype="PCM_24")
        with self.assertRaisesRegex(Refuse, "inconsistent_render_clock"):
            batch.audit_mix(self.root, lines, dict(failures=[]), headroom=False)

    def test_bounce_depths_name_the_logic_popup_values_and_file_formats(self):
        from .score_rebuild import logic
        self.assertEqual(logic.DEPTHS, {"24비트": ("PCM_24", 6), "32비트 부동소수": ("FLOAT", 8)})

    def test_mix_rejects_solo_clock_mismatch(self):
        import numpy as np
        import soundfile as sf
        from types import SimpleNamespace as Obj
        from .score_rebuild.storage import Refuse

        sf.write(self.root / "Mix.wav", np.zeros((32, 2)), 44100, subtype="PCM_24")
        for frames, rate in ((31, 44100), (33, 44100), (32, 48000)):
            sf.write(self.root / "Keys.wav", np.zeros((frames, 2)), rate, subtype="PCM_24")
            with self.assertRaisesRegex(Refuse, "inconsistent_render_clock"):
                batch.audit_mix(self.root, [Obj(name="Keys", muted=False)], dict(failures=[]))

    def test_resume_rejects_foreign_clock_and_part_even_with_valid_checksums(self):
        from types import SimpleNamespace as Obj
        from .score_rebuild import transcribe, storage
        for label in ("clock", "part"):
            root = self.root / label
            source = Obj(digest="song", mix=Obj(seconds=1),
                         parts=[Obj(clip=Obj(sha="pcm", seconds=1), midi=[], role="bass")])
            base = dict(revision="v", input="song")
            pulse = dict(tempi=[800000], meter=4, sections=[])
            storage.put_json(root / "clock.json", dict(source=base if label == "part" else {},
                                                       clock=pulse, check=storage.key(pulse)))
            take = dict(notes=[], decision={}, elapsed=0)
            storage.put_json(root / "source-000.json", dict(source={}, take=take, check=storage.key(take)))
            reason = "clock_receipt_changed" if label == "clock" else "performance_receipt_changed"
            with self.subTest(label=label), self.assertRaisesRegex(storage.Refuse, reason):
                transcribe.write(source, root, "v")

    def test_foreign_velocity_receipt_with_valid_checksum(self):
        from types import SimpleNamespace as Obj
        from .score_rebuild import runner, storage
        song = Obj(parts=[Obj(clip=Obj(sha="pcm"))])
        from .score_rebuild.arrange import Line, Score, Clock
        line = Line(0, "bass", "bass", "Bass", "Verse", "Rhythm", 0, ((0, 240, 40, 80),), ())
        score = Score(Clock.make([800000]), (line,), ())
        bank = {"root": 40}
        changes = {line.name: dict(bank=storage.key(bank), velocities=[80])}
        storage.put_json(self.root / "Draft/velocity-000.json",
                         dict(source="other", changes=changes, checksum=storage.key(changes)))
        with patch.object(runner.instruments, "load", return_value=([], bank)) as load, \
             patch.object(runner, "layout", return_value=({(40, 80): 0},)):
            with self.assertRaisesRegex(storage.Refuse, "^bad_dynamics$"):
                runner.dynamics(song, score, self.root, lambda *_: None)
            load.assert_not_called()

    def test_all_created_levels_private(self):
        import os
        from .score_rebuild import storage
        before = os.umask(0o022)
        try:
            p = storage.private_dir(self.root / "run" / "song" / "attempt")
        finally:
            os.umask(before)
        for folder in (p, p.parent, p.parent.parent):
            self.assertEqual(folder.stat().st_mode & 0o777, 0o700)

    def test_setting_recovery_keeps_original_after_interrupted_write(self):
        from .score_rebuild import storage
        for name, old, selected in (("policy", "ask", "keep"), ("collection", 0, 1),
                                     ("output", {"format": "A", "rate": "B"}, {"format": "X", "rate": "Y"})):
            self.assertEqual(storage.Preferences(self.root).remember(name, old, selected), old)
            recovered = storage.Preferences(self.root)
            current = {"format": "X", "rate": "B"} if name == "output" else selected
            self.assertEqual(recovered.remember(name, current, selected), old)
            with self.assertRaises(storage.Refuse):
                recovered.clear(name, selected)
            recovered.clear(name, old)
            self.assertFalse((self.root / "Preferences" / (name + ".json")).exists())

    def test_recovery_refuses_a_third_party_setting(self):
        from .score_rebuild import storage
        journal = storage.Preferences(self.root)
        journal.remember("policy", "first", "second")
        with self.assertRaisesRegex(storage.Refuse, "settings_changed_externally"):
            storage.Preferences(self.root).remember("policy", "third", "second")

    def test_nonempty_inventory_is_refused_on_either_read(self):
        from unittest.mock import MagicMock
        from .score_rebuild import logic
        for sequence in (([1], []), ([], [1])):
            ax = MagicMock()
            ax.elements.side_effect = [dict(status=0, elements=row) for row in sequence]
            with self.assertRaisesRegex(RuntimeError, "pre-existing window"):
                logic.clear_host(ax)

    def test_window_arriving_after_preflight_prevents_activation(self):
        from unittest.mock import MagicMock
        from .score_rebuild import logic
        with patch.object(logic.UI, "windows", return_value=[object()]), \
             patch.object(logic.UI, "activate") as activate, \
             self.assertRaisesRegex(RuntimeError, "new window before activation"):
            logic.UI(MagicMock(), MagicMock())
        activate.assert_not_called()

    def test_input_method_and_automation_refusal(self):
        from unittest.mock import MagicMock
        from .score_rebuild import logic, storage
        import subprocess
        ui = MagicMock()
        ui.v.return_value = "open-panel"
        with patch.object(logic, "keyboard_id", return_value="Hangul"), patch.object(logic, "automate") as run:
            with self.assertRaisesRegex(RuntimeError, "ABC input"):
                logic.UI.key(ui, object(), True)
            run.assert_not_called()
        for error in (subprocess.TimeoutExpired("osascript", 8),
                      subprocess.CalledProcessError(1, "osascript", stderr=b"(-1743)"),
                      subprocess.CalledProcessError(1, "osascript", stderr=b"Not authorized to send Apple events")):
            with patch.object(logic, "keyboard_id", return_value="com.apple.keylayout.ABC"), \
                 patch.object(logic.subprocess, "run", side_effect=error) as run, \
                 self.assertRaisesRegex(storage.Refuse, "system_events_unavailable"):
                logic.preflight(1)
            self.assertEqual(run.call_args.kwargs["timeout"], 8)

    def test_automation_failures_keep_their_reason(self):
        import subprocess
        from .score_rebuild import logic, storage
        for reason in ("process lost", "panel lost", "focus lost"):
            error = subprocess.CalledProcessError(1, "osascript", stderr=reason.encode())
            with self.subTest(reason=reason), patch.object(logic.subprocess, "run", side_effect=error):
                with self.assertRaisesRegex(storage.Refuse, "^" + reason + "$"):
                    logic.automate("")
        for error in (OSError(), subprocess.CalledProcessError(1, "osascript", stderr=b"(-17430)")):
            with patch.object(logic.subprocess, "run", side_effect=error), self.assertRaises(type(error)) as raised:
                logic.automate("")
            self.assertIs(raised.exception, error)

    def test_retry_preserves_first_attempt_and_reuses_receipt(self):
        kind = "arrangement"
        old = batch.private_dir(self.root / "Host" / kind / "1")
        project = old / "Open.logicx"
        project.mkdir()
        def complete(folder, target, attempt):
            batch.put_json(folder / "Host" / target / attempt / "host.json",
                           dict(completed=True, reopenedWithBankDetached=True))
        with patch.object(batch.unattended, "launch", side_effect=complete) as launch:
            result = batch._host(self.root, kind)
            self.assertNotEqual(result[0], old)
            self.assertTrue(project.is_dir())
            self.assertEqual(result, batch._host(self.root, kind))
            launch.assert_called_once()

    def test_reject_alias_and_ambiguous_resume(self):
        parent = batch.private_dir(self.root / "Host" / "edits")
        link = parent / "1"
        link.symlink_to(self.root)
        with self.assertRaisesRegex(batch.Refuse, "unsafe_host_attempt"):
            batch._host(self.root, "edits")
        link.unlink()
        for name in ("1", "2"):
            batch.put_json(batch.private_dir(parent / name) / "host.json", {})
        with self.assertRaisesRegex(batch.Refuse, "ambiguous_host"):
            batch._host(self.root, "edits")

    def test_lease_released_on_failure(self):
        with self.assertRaisesRegex(batch.Refuse, "job_already_running"):
            with batch.lease(self.root), batch.lease(self.root):
                self.fail()
        with batch.lease(self.root):
            pass

    def test_bad_manifest_row_does_not_stop_batch(self):
        manifest = self.root / "batch.json"
        batch.put_json(manifest, [None, dict(mix="absent.wav", stems="parts")])
        records = batch.run(batch.entries(manifest), self.root / "runs", True)
        self.assertEqual(len(records), 2)
        self.assertEqual(records[0]["reason"], "invalid_manifest_row")
        self.assertNotEqual(records[1]["reason"], records[0]["reason"])
        for row in records:
            self.assertEqual(row["status"], "failed")
            self.assertGreater(row["processHighWaterBytes"], 0)

    def test_incomplete_exports_report_all_uncovered_parts_and_continue(self):
        import mido
        import numpy as np
        import soundfile as sf

        stems = self.root / "Stems"
        stems.mkdir()
        mix = self.root / "Mix.wav"
        for name, level in [("Mix", .2), ("Bass", .1), ("Drums", .1), ("Guitar", .004),
                            ("Strings", .0002), ("Vocals", .1)]:
            sf.write(mix if name == "Mix" else stems / (name + ".wav"),
                     np.full(8000, level), 8000, subtype="FLOAT")
        empty = self.root / "Empty"
        empty.mkdir()
        part = self.root / "Bass.mid"
        doc = mido.MidiFile()
        lane = doc.add_track("Bass")
        lane.append(mido.Message("note_on", note=40))
        lane.append(mido.Message("note_off", note=40, time=120))
        doc.save(part)
        out = self.root / "Runs"
        rows = batch.run([(mix, stems, part), (mix, stems, empty)], out, True)
        book, = (out / "Attempts").iterdir()
        self.assertEqual(batch.read_json(book / "results.json"), rows)
        self.assertEqual(len(rows), 2)
        for i, expected in enumerate((["Drums", "Guitar"], ["Bass", "Drums", "Guitar"]), 1):
            record = batch.read_json(book / ("%04d.json" % i))
            self.assertEqual(record, rows[i - 1])
            self.assertEqual(record["status"], "failed")
            self.assertEqual(record["reason"], "missing_midi_part")
            self.assertEqual(record["missingMidi"], expected)
            self.assertEqual(record["belowThresholdWithoutMidi"], ["Strings"])

    def test_note_free_parts_use_stem_levels_but_broken_files_still_fail(self):
        import mido
        import numpy as np
        import soundfile as sf
        from .score_rebuild import inventory, refine, storage

        stems = self.root / "Stems"
        parts = self.root / "Parts"
        stems.mkdir()
        parts.mkdir()
        for name, level in [("Mix", .2), ("Bass", .1), ("FX", .01), ("Strings", .0002)]:
            sf.write((self.root if name == "Mix" else stems) / (name + ".wav"),
                     np.full(8000, level), 8000, subtype="FLOAT")
        source = inventory.collect(self.root / "Mix.wav", stems)
        doc = mido.MidiFile()
        doc.save(parts / "FX.mid")
        lane = doc.add_track("Strings")
        doc.save(parts / "Strings.mid")
        with self.assertRaisesRegex(storage.Refuse, "^missing_midi_part$") as failure:
            refine.bind(source, parts)
        self.assertEqual(failure.exception.missing, ["Bass", "FX"])
        self.assertEqual(failure.exception.skipped, ["Strings"])

        lane.append(mido.Message("note_on", note=40))
        lane.append(mido.Message("note_off", note=40, time=120))
        for name in ("Bass", "FX"):
            lane.name = name
            doc.save(parts / (name + ".mid"))
        bound = refine.bind(source, parts)
        self.assertEqual(bound.skipped, ("Strings",))
        inventory.verify(bound)
        (parts / "Strings.mid").write_bytes(b"MThd")
        with self.assertRaisesRegex(storage.Refuse, "input_changed"):
            inventory.verify(bound)
        with self.assertRaisesRegex(storage.Refuse, "invalid_midi"):
            refine.bind(source, parts)

    def test_rebalance_uses_only_measured_active_tracks(self):
        from types import SimpleNamespace as Obj
        from .score_rebuild import unattended
        score = Obj(lines=[Obj(region=k, muted=k == "Guide") for k in ("Keys", "Kit", "Bass", "Guide")])
        rows = [dict(region=k.region, muted=k.muted, levelErrorDb=d)
                for k, d in zip(score.lines, (-2.321, 1.6, .5, 40))]
        report = dict(failures=["track_level_mismatch"], lines=rows)
        self.assertEqual(batch.corrections(report), {"Keys": 2.32, "Kit": -1.6})
        self.assertEqual(unattended.project_mutes(score, "balanced"),
                         unattended.project_mutes(score, "arrangement"))
        report["failures"].append("silent_note")
        self.assertEqual(batch.corrections(report), {})
        report["failures"].pop()
        rows[0]["levelErrorDb"] = -20
        self.assertEqual(batch.corrections(report), {})

    def test_reopened_levels_include_muted_guides_and_match_actual_trim(self):
        from types import SimpleNamespace as Obj
        from .score_rebuild import unattended
        score = Obj(lines=[Obj(region="Kit"), Obj(region="Guide")])
        saved = {"Kit": [189, "+3.2 dB"], "Guide": [173, "0.0 dB"]}
        targets = {"Kit": 3.1}
        unattended.verify_levels(score, targets, saved, saved.copy())
        for changed in ({"Kit": saved["Kit"]}, dict(saved, Kit=[188, "+3.2 dB"]),
                        dict(saved, Kit=[189, "+3.1 dB"]), dict(saved, Guide=[171, "-0.2 dB"])):
            with self.subTest(changed=changed), self.assertRaises(batch.Refuse):
                unattended.verify_levels(score, targets, saved, changed)
        for bad in (dict(saved, Guide=[171, "-0.2 dB"]), dict(saved, Kit=[173, "0.0 dB"])):
            with self.assertRaises(batch.Refuse):
                unattended.verify_levels(score, targets, bad, bad.copy())

    def test_fader_uses_observed_db_and_stops_on_stale_readback(self):
        from .score_rebuild import unattended, storage
        for target in (-5.23, 3.14, .6):
            writes = []
            def move(raw):
                writes.append(raw)
                return raw, "%.1f dB" % ((raw - 173) * .2)
            value = unattended.seek_level(target, move, 0, 190)
            self.assertLessEqual(abs(float(value[1].split()[0]) - target), .15)
            self.assertLessEqual(len(writes), 8)
        with self.assertRaises(storage.Refuse):
            unattended.seek_level(2., lambda raw: (173., "0.0 dB"), 0, 190)
        with self.assertRaises(storage.Refuse):
            unattended.seek_level(2., lambda raw: (raw, "-2.0 dB"), 0, 190)

    def test_second_bounce_is_authoritative_even_when_still_out_of_tolerance(self):
        from types import SimpleNamespace as Obj
        from .score_rebuild import storage
        initial = dict(failures=["track_level_mismatch"],
                       lines=[dict(region="Kit", muted=False, levelErrorDb=-3.1)])
        final = dict(failures=["track_level_mismatch"],
                     lines=[dict(region="Kit", muted=False, levelErrorDb=-.8)])
        with patch.object(batch, "arrangement", side_effect=[("first", initial), ("second", final)]) as run:
            path, report = batch.level_pass(Obj(supplied=True), self.root, None, None, {})
        self.assertEqual([call.args[-2:] for call in run.call_args_list],
                         [("arrangement", {}), ("balanced", {"Kit": 3.1})])
        self.assertEqual(storage.read_json(self.root / "initial-audit.json"), initial)
        self.assertEqual(path, "second")
        self.assertEqual(report["failures"], ["track_level_mismatch"])
        self.assertEqual(report["correctionDb"], {"Kit": 3.1})

    def test_exact_fifteen_hundredths_is_reachable_on_discrete_fader(self):
        from .score_rebuild import unattended
        def move(raw):
            return raw, "%.1f dB" % ((raw - 173) * .25)
        self.assertEqual(unattended.seek_level(-11.65, move, 0, 205), (127, "-11.5 dB"))
