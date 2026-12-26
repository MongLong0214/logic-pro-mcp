"""Synthetic, private packages and independent binding observations."""
from contextlib import contextmanager
from hashlib import sha256
import os
from pathlib import Path
import shutil
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import patch

import numpy as np

from .score_project import package
from .score_project.package import revision, fingerprint, check_samples, Incomplete
from .score_project.binding import bind, verify_reopen
from .score_project.diagnostic import check_zones


class Project(unittest.TestCase):
    def setUp(self):
        tmp = TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.source = self.root/"Original.logicx"
        self.project = Path("Alternatives/000/ProjectData")
        (self.source/self.project).parent.mkdir(parents=True)
        (self.source/self.project).write_bytes(b"original")
        self.target = self.root/"versions"
        self.original = fingerprint(self.source)

    def test_edit_only_an_independent_copy(self):
        with revision(self.source,self.target,self.original) as owned:
            self.assertEqual(fingerprint(owned),self.original)
            (owned/self.project).write_bytes(b"new version")
        with revision(self.source,self.target,self.original) as other:
            self.assertNotEqual(owned,other)
            self.assertEqual(fingerprint(other),self.original)
        self.assertNotEqual(fingerprint(owned),self.original)
        self.assertEqual(fingerprint(self.source),self.original)

    def test_replaced_owned_package_even_with_identical_bytes(self):
        with self.assertRaisesRegex(Incomplete, "copy_changed"):
            with revision(self.source, self.target, self.original) as work:
                moved = work.rename(work.with_name("Moved.logicx"))
                shutil.copytree(moved, work)

    def test_no_nested_destination_alias_or_changed_original(self):
        for target in (self.source, self.source/"inside"):
            with self.assertRaises(Incomplete), revision(self.source,target,self.original):
                self.fail("nested write")
        alias = self.source/"alias"
        alias.symlink_to(self.source/self.project)
        with self.assertRaises(Incomplete):
            fingerprint(self.source)
        alias.unlink()
        with self.assertRaisesRegex(Incomplete, "source_changed"):
            with revision(self.source,self.target,fingerprint(self.source)):
                (self.source/self.project).write_bytes(b"concurrent")

    def test_packaged_samples_are_an_exact_allowlist(self):
        with revision(self.source,self.target,self.original) as owned:
            sub = owned/"Media"/"Samples"/"Voice"
            sub.mkdir(parents=True)
            sample = sub/"Zone.wav"
            sample.write_bytes(b"generated")
            expected = {"Voice/Zone.wav":sha256(b"generated").hexdigest()}
            check_samples(owned,expected)
            for name in ("unknown.wav","hidden.bin","track.aif"):
                extra = sub/name
                extra.write_bytes(b"RIFF"+bytes(4)+b"WAVE")
                with self.assertRaises(Incomplete):
                    check_samples(owned,expected)
                extra.unlink()
            sample.write_bytes(b"other")
            with self.assertRaises(Incomplete):
                check_samples(owned,expected)
            sample.unlink()
            with self.assertRaises(Incomplete):
                check_samples(owned,expected)

    @staticmethod
    def signal(stereo=True):
        samples = np.zeros((6*44100,2))
        for start,end,hz,k,r,channel in [(.25,.75,440,3,.32,0),(1,1.5,440,2,.7,1),(1.75,4.25,880,3,.32,0)]:
            a,b = round(start*44100),round(end*44100)
            phase = np.arange(b-a) * 2*np.pi * hz / 44100
            samples[a:b,channel] = .36*(np.sin(phase)+r*np.sin(k*phase))
        if not stereo:
            samples[:] = samples.sum(axis=1)[:,None]
        return samples

    def test_changed_label_never_qualifies_the_wrong_sound(self):
        for stereo in (False,True):
            verified = check_zones(self.signal(stereo),44100,stereo=stereo)
            self.assertEqual([row["hz"] for row in verified], [440,440,880])
        for fault in ("leak","missing sustain","shift","harmonic"):
            audio = self.signal()
            if fault == "leak":
                audio[:,1] += .1*audio[:,0]
            elif fault == "missing sustain":
                audio[3*44100:] = 0
            elif fault == "shift":
                audio = np.roll(audio,44100,axis=0)
            else:
                audio[:44100,0] += .08*np.sin(2*np.pi*1320*np.arange(44100)/44100)
            with self.subTest(fault=fault),self.assertRaises(Incomplete):
                check_zones(audio,44100,stereo=True)

    def test_duplicate_names_cannot_mask_a_failed_focus_or_changed_panel(self):
        wanted = dict(project="copy",epoch=2,header="right",region="phrase",strip="second")
        target = self.root/"Voice.exs"
        target.write_bytes(b"generated")
        class Adapter:
            def __init__(host):
                host.focus = dict(wanted)
                host.events = []
                host.panel = target
            def select(host, header):
                host.events.append("select")
                return True
            def read_focus(host):
                return dict(host.focus, inspector=host.focus["strip"], name="Keys")
            def load_sampler(host):
                host.events.append("sampler")
            def read_inserts(host):
                return dict(instrument="Sampler", active_effects=[])
            def choose_instrument(host,path):
                host.events.append("panel")
                return host.panel
            def accept(host):
                host.events.append("accept")
            def loaded(host):
                return dict(instrument="Sampler", name="Voice", file=target)
            def diagnostic(host):
                return self.signal(),44100
        host = Adapter()
        host.focus.update(header="left",strip="first")
        with self.assertRaises(Incomplete):
            bind(host,wanted,target,sha256(b"generated").hexdigest(),stereo=True)
        self.assertEqual(host.events,["select"])
        host = Adapter()
        host.panel = self.root/"Wrong.exs"
        with self.assertRaises(Incomplete):
            bind(host,wanted,target,sha256(b"generated").hexdigest(),stereo=True)
        self.assertNotIn("accept",host.events)
        self.assertEqual(len(bind(Adapter(),wanted,target,sha256(b"generated").hexdigest(),stereo=True)),3)

    def test_reopen_needs_both_native_and_exported_marker_evidence(self):
        expected = dict(project="owned", score="midi", instruments="voices", markers=[("A",0),("A",3840)],
                        controls="cc", clock="tempo", tracks=["one","two"])
        proof = dict(expected,complete=True, audio_regions=[], external_midi=[], frozen=[], hidden=[],
                     missing_media=[], staging_available=False, exported_markers=expected["markers"])
        verify_reopen(expected,proof)
        for name,value in [("markers",[]),("exported_markers",[]),("audio_regions",["clip"]),
                           ("staging_available",True),("missing_media",["zone"]),("controls","changed"),
                           ("project","other"),("hidden",["unseen"]),("tracks",["one"])]:
            with self.subTest(field=name),self.assertRaises(Incomplete):
                verify_reopen(expected,dict(proof,**{name:value}))

    def test_destination_cannot_enter_another_project_even_through_an_alias(self):
        other = self.root / "Other.LOGICX"
        (other / self.project).parent.mkdir(parents=True)
        (other / self.project).write_bytes(b"other")
        link = self.root / "shortcut"
        link.symlink_to(other, target_is_directory=True)
        before = sorted(other.rglob("*"))
        for target in [other, other / "Media", link / "New", self.root / "New.logicx"]:
            with self.subTest(destination=target.name):
                with self.assertRaisesRegex(Incomplete, "unsafe_destination"):
                    with revision(self.source, target, self.original):
                        pass
                self.assertEqual(sorted(other.rglob("*")), before)
        self.assertFalse((self.root / "New.logicx").exists())

    def test_other_project_cannot_be_selected_even_if_the_selector_would_return_success(self):
        from unittest.mock import Mock
        host = Mock()
        target = dict(project="owned", epoch=4, header="track", region="region", strip="sampler")
        host.read_focus.return_value = dict(target, project="other", inspector="sampler")
        path = self.root / "Generated.exs"
        path.write_bytes(b"fixture instrument")
        with self.assertRaisesRegex(Incomplete, "focus_changed"):
            bind(host, target, path, sha256(path.read_bytes()).hexdigest(), stereo=True)
        host.select.assert_not_called()
        host.load_sampler.assert_not_called()

    def test_binding_reads_the_last_state_and_treats_target_identity_as_immutable(self):
        from unittest.mock import Mock
        for action in ["retarget", "swapped", "insert", "stale", "changed"]:
            with self.subTest(action=action):
                target = dict(project="owned", epoch=4, header="track", region="region", strip="sampler")
                path = self.root / "Generated.exs"
                path.write_bytes(b"fixture instrument")
                host = Mock()
                host.read_focus.side_effect = lambda: dict(target, inspector=target["strip"])
                host.read_inserts.return_value = dict(instrument="Sampler", active_effects=[])
                host.choose_instrument.return_value = path
                host.loaded.return_value = dict(instrument="Sampler", name=path.stem, file=path)
                if action == "retarget":
                    host.select.side_effect = lambda _: target.update(strip="other")
                if action == "stale":
                    def loaded():
                        target.update(epoch=5)
                        return dict(instrument="Sampler", name=path.stem, file=path)
                    host.loaded.side_effect = loaded

                def render():
                    if action == "changed":
                        path.write_bytes(b"replaced")
                    elif action == "swapped":
                        host.loaded.return_value["name"] = "Other"
                    elif action == "insert":
                        host.read_inserts.return_value["active_effects"] = ["delay"]
                    return self.signal(), 44100

                host.diagnostic.side_effect = render
                with self.assertRaises(Incomplete):
                    bind(host, target, path, sha256(path.read_bytes()).hexdigest(), stereo=True)
                if action in ["stale", "retarget"]:
                    host.diagnostic.assert_not_called()

    def test_sustain_requires_continuous_audio_and_opposite_channel_isolation(self):
        for side in [0, 1]:
            x = self.signal()
            part = slice(round(2.15 * 44100), round(3.15 * 44100))
            x[part, side] = 0 if side == 0 else 0.12
            with self.subTest(channel=side), self.assertRaises(Incomplete):
                check_zones(x, 44100, stereo=True)

    def test_package_and_native_readback_must_describe_one_reopened_export(self):
        from .test_score_exchange import observation, score
        from .score_project.binding import verify_package
        take = observation(False, ppq=480)
        expected = dict(project="owned", score=sha256(take.midi).hexdigest(), controls="expression",
                        clock="meter", tracks=["one", "two"], instruments="kit", markers=take.native_markers)
        seen = dict(expected, complete=True, staging_available=False, exported_markers=take.native_markers,
                    missing_media=[], external_midi=[], audio_regions=[], frozen=[], hidden=[])
        with revision(self.source, self.target, self.original) as work:
            sample = work / "Media/Samples/Kit/hit.wav"
            sample.parent.mkdir(parents=True)
            sample.write_bytes(b"generated")
            allowed = {"Kit/hit.wav": sha256(sample.read_bytes()).hexdigest()}
            sealed = fingerprint(work)

            def check():
                return verify_package(work, sealed, allowed, expected, seen, score(helpers=False),
                                      score(), (3,), observation(), observation(False), take)

            with self.assertRaisesRegex(Incomplete, "project_identity"):
                check()
            seen["project"] = expected["project"] = str(work.resolve())
            self.assertEqual(check()["parts"], 2)
            seen["score"] = expected["score"] = "another export"
            with self.assertRaisesRegex(Incomplete, "score_changed"):
                check()
            seen["score"] = expected["score"] = sha256(take.midi).hexdigest()
            (work/self.project).write_bytes(b"other")
            with self.assertRaisesRegex(Incomplete, "package_changed"):
                check()

    def test_empty_reopen_expectations_never_prove_complete_playback(self):
        full = dict(project="owned", score="notes", controls="controls", clock="transport",
                    instruments="kit", tracks=["keys"], markers=[])
        for name in ["project", "score", "controls", "clock", "tracks", "instruments"]:
            changed = dict(full, **{name: [] if name == "tracks" else ""})
            mirror = dict(changed, complete=True, staging_available=False, exported_markers=[],
                          missing_media=[], external_midi=[], audio_regions=[], frozen=[], hidden=[])
            with self.subTest(field=name), self.assertRaises(Incomplete):
                verify_reopen(changed, mirror)

    def test_matching_harmonics_do_not_hide_another_voice_or_a_shortened_key(self):
        for problem in ("extra voice", "detuned", "short key", "broken sustain", "late crosstalk"):
            audio = self.signal()
            if problem == "extra voice":
                audio[:, 0] += .06 * np.sin(2 * np.pi * 550 * np.arange(len(audio)) / 44100)
            elif problem == "detuned":
                t = np.arange(22050) * 2 * np.pi * 441 / 44100
                audio[11025:33075, 0] = .36 * (np.sin(t) + .32 * np.sin(3 * t))
            elif problem == "short key":
                audio[round(.60 * 44100):44100, 0] = 0
            elif problem == "broken sustain":
                audio[90000:90500, 0] = 0
            else:
                audio[round(4.1 * 44100):round(4.2 * 44100), 1] = .2
            with self.subTest(problem=problem), self.assertRaises(Incomplete):
                check_zones(audio, 44100, stereo=True)

    def test_marker_time_and_track_identity_do_not_coerce_to_boolean(self):
        original = dict(project="owned", score="score", controls=[], clock="transport",
                        instruments="kit", tracks=[1], markers=[("M", 0)])
        full = dict(original, complete=True, exported_markers=original["markers"], staging_available=False,
                    audio_regions=[], frozen=[], hidden=[], missing_media=[], external_midi=[])
        self.assertTrue(verify_reopen(original, full))
        for key, value in (("tracks", [True]), ("markers", [("M", False)]),
                           ("exported_markers", [("M", False)])):
            with self.subTest(key=key), self.assertRaises(Incomplete):
                verify_reopen(original, dict(full, **{key: value}))

    def test_wrong_inspector_identity_stops_before_inserting_the_sampler(self):
        from unittest.mock import Mock
        target = dict(project="owned", epoch=1, header=3, region=8, strip=1)
        host = Mock()
        host.read_focus.return_value = dict(target, inspector=True)
        path = self.root / "Kit.exs"
        path.write_bytes(b"generated")
        with self.assertRaisesRegex(Incomplete, "focus_changed"):
            bind(host, target, path, sha256(b"generated").hexdigest(), stereo=True)
        host.load_sampler.assert_not_called()

    def test_replacing_the_directory_even_with_identical_contents_breaks_ownership(self):
        import shutil
        with self.assertRaisesRegex(Incomplete, "source_changed"):
            with revision(self.source, self.target, self.original):
                previous = self.source.rename(self.root / "Other.logicx")
                shutil.copytree(previous, self.source)
                self.assertEqual(self.original, fingerprint(self.source))

    def test_unavailable_assets_and_missing_packages_have_an_incomplete_observation(self):
        from .score_project.package import file_hash
        with self.assertRaises(Incomplete):
            file_hash(self.root / "Missing.exs")
        with self.assertRaises(Incomplete):
            with revision(self.root / "Unknown.logicx", self.target, self.original):
                self.fail("missing source entered")

    def test_unlisted_audio_outside_media_cannot_hide_in_an_arbitrary_extension(self):
        samples = self.source / "Media" / "Samples" / "Test"
        samples.mkdir(parents=True)
        sample = b"generated"
        (samples / "Key.wav").write_bytes(sample)
        expected = {"Test/Key.wav": sha256(sample).hexdigest()}
        check_samples(self.source, expected)
        for header in (b"RF64" + bytes(4) + b"WAVE", bytes(4) + b"ftypM4A ", b"BW64" + bytes(4) + b"WAVE"):
            (self.source / "Data").write_bytes(header)
            with self.subTest(header=header), self.assertRaisesRegex(Incomplete, "unexpected_audio"):
                check_samples(self.source, expected)

    def test_a_matching_placeholder_is_not_a_complete_track_or_instrument(self):
        expected = dict(project="copy", score="notes", tracks=["a"], clock="tempo",
                        controls=[], instruments=["piano"], markers=[])
        for part, empty in [("tracks", [None]), ("instruments", [" "]), ("score", [dict()])]:
            planned = dict(expected, **{part: empty})
            state = dict(planned, complete=True, staging_available=False, exported_markers=[],
                         audio_regions=[], external_midi=[], frozen=[], hidden=[], missing_media=[])
            with self.subTest(part=part), self.assertRaises(Incomplete):
                verify_reopen(planned, state)

    def test_nested_observation_gaps_are_incomplete_even_when_they_match(self):
        expected = dict(project="owned", tracks=[{"id": 2, "label": "Strings"}],
                        instruments={"voice": ["A"]}, score="events", clock="tempo",
                        controls=[], markers=[])
        for part, bad in [
            ("tracks", [{"id": None}]),
            ("instruments", {"voice": [{"file": " "}]}),
            ("clock", {"tempo": [float("inf")]}),
            ("score", {"track": [[]]}),
            ("markers", [(" ", 3840)]),
            ("project", {"": "owned"}),
        ]:
            plan = dict(expected, **{part: bad})
            readback = dict(plan, complete=True, exported_markers=plan["markers"],
                            staging_available=False, missing_media=[], audio_regions=[],
                            external_midi=[], frozen=[], hidden=[])
            with self.subTest(part=part), self.assertRaises(Incomplete):
                verify_reopen(plan, readback)

    def test_partial_diagnostic_and_wrong_rate_cannot_certify_an_instrument(self):
        self.assertEqual(len(check_zones(self.signal(), 44100.0, stereo=True)), 3)
        for audio, rate in [([[], [0]], 44100), (self.signal(), "44100"),
                            (self.signal(), np.array([44100, 44100]))]:
            with self.subTest(rate=rate), self.assertRaises(Incomplete):
                check_zones(audio, rate, stereo=True)

    def test_channel_evidence_covers_mono_and_the_complete_stereo_pulse(self):
        stereo = self.signal()
        stereo[round(.26 * 44100):round(.285 * 44100), 1] = .08
        wrong_pan = self.signal(False)
        wrong_pan[:, 1] *= .5
        inverted = self.signal(False)
        inverted[:, 0] *= -1
        for samples, split in [(stereo, True), (wrong_pan, False), (inverted, False)]:
            with self.subTest(split=split), self.assertRaises(Incomplete):
                check_zones(samples, 44100, stereo=split)

    def test_allowlist_rejects_malformed_and_ambiguous_voice_records(self):
        sub = self.source / "Media" / "Samples" / "Voice"
        sub.mkdir(parents=True)
        (sub / "Zone.wav").write_bytes(b"generated")
        digest = sha256(b"generated").hexdigest()
        for invalid in (["Voice/Zone.wav"], {None: digest}, {"Voice/Zone.wav": None},
                        {"Voice/Zone.wav": digest, "Voice/zone.wav": digest}):
            with self.subTest(value=invalid), self.assertRaises(Incomplete):
                check_samples(self.source, invalid)

    def test_non_directory_destination_is_a_named_incomplete_result(self):
        self.target.write_bytes(b"prior version")
        with self.assertRaises(Incomplete), revision(self.source, self.target, self.original):
            self.fail("invalid destination")
        self.assertEqual(self.target.read_bytes(), b"prior version")

    def test_an_empty_project_data_file_is_not_a_revision(self):
        (self.source / self.project).write_bytes(b"")
        with self.assertRaises(Incomplete):
            fingerprint(self.source)

    def test_distinct_headers_can_share_a_display_name_but_not_an_identifier(self):
        tracks = [{"id": 2, "label": "Keys"}, {"id": 7, "label": "Keys"}]
        expected = dict(project="owned", score="notes", tracks=tracks, clock="tempo",
                        instruments="kit", controls=[], markers=[])
        proof = dict(expected, complete=True, exported_markers=[], staging_available=False,
                     missing_media=[], audio_regions=[], external_midi=[], frozen=[], hidden=[])
        self.assertTrue(verify_reopen(expected, proof))
        for repeated in ([1, 1], [True, 2], [{"label": "Keys"}], [2, " "],
                         [tracks[0], {"id": 2, "label": "Bass"}]):
            with self.subTest(tracks=repeated), self.assertRaises(Incomplete):
                verify_reopen(dict(expected, tracks=repeated), dict(proof, tracks=repeated))

    def test_an_invalid_probe_cannot_select_or_mutate_the_host(self):
        from unittest.mock import Mock
        target = dict(project="owned", epoch=1, header=1, region=2, strip=3)
        path = self.root / "Kit.exs"
        for mode, content in ((None, b"fixture"), (1, b"fixture"), (False, b"")):
            path.write_bytes(content)
            host = Mock()
            host.read_focus.return_value = dict(target, inspector=3)
            with self.subTest(mode=mode), self.assertRaises(Incomplete):
                bind(host, target, path, sha256(content).hexdigest(), stereo=mode)
            host.select.assert_not_called()
            host.load_sampler.assert_not_called()

    def test_unplanned_sound_between_measured_notes_invalidates_the_probe(self):
        for stereo in (False, True):
            for at in (.1, .9, 1.6, 5.5):
                samples = self.signal(stereo)
                first = round(at * 44100)
                samples[first:first+64] = .04
                with self.subTest(at=at, stereo=stereo), self.assertRaises(Incomplete):
                    check_zones(samples, 44100, stereo=stereo)

    def test_hard_links_and_linked_directories_are_not_collected_assets(self):
        original = self.source / self.project
        other = self.root / "second-name"
        os.link(original, other)
        with self.assertRaisesRegex(Incomplete, "invalid_asset"):
            fingerprint(self.source)
        other.unlink()
        self.assertEqual(fingerprint(self.source), self.original)

        # A directory link would reach valid regular files. A check on the
        # leaf file alone cannot reject this detour.
        elsewhere = self.root / "outside"
        elsewhere.mkdir()
        (elsewhere / "ordinary").write_bytes(b"fixture")
        (self.source / "linked").symlink_to(elsewhere, target_is_directory=True)
        with self.assertRaisesRegex(Incomplete, "invalid_asset"):
            fingerprint(self.source)

    def test_copy_refuses_source_descendants_and_an_aliased_output_directory(self):
        outside = self.root / "empty"
        outside.mkdir()
        alias = self.root / "output"
        alias.symlink_to(outside, target_is_directory=True)
        for destination in (self.source, self.source / "inside", alias):
            with self.subTest(name=destination.name), self.assertRaisesRegex(Incomplete, "unsafe_destination"):
                with revision(self.source, destination, self.original):
                    self.fail("an unsafe destination became editable")
            self.assertEqual(fingerprint(self.source), self.original)
            self.assertFalse((self.source / "inside").exists())
            self.assertEqual(list(outside.iterdir()), [])

    def test_damaged_copy_is_rejected_before_the_first_edit(self):
        copy = shutil.copytree

        def damage(source, dest, *args, **options):
            result = copy(source, dest, *args, **options)
            if Path(dest).suffix == ".logicx":
                (Path(dest) / self.project).write_bytes(b"incomplete copy")
            return result

        with patch.object(shutil, "copytree", side_effect=damage):
            with self.assertRaisesRegex(Incomplete, "copy_changed"):
                with revision(self.source, self.target, self.original):
                    self.fail("a damaged copy was offered to the editor")
        self.assertEqual(fingerprint(self.source), self.original)

    def test_scanned_folder_cannot_be_replaced_by_an_equivalent_tree(self):
        read = package._read_hash
        seen = self.source / self.project

        def replace(path, headers):
            result = read(path, headers)
            self.assertEqual(path, seen)
            path.parent.rename(self.root / "moved")
            path.parent.mkdir()
            path.write_bytes(b"original")
            return result

        with patch.object(package, "_read_hash", side_effect=replace):
            with self.assertRaisesRegex(Incomplete, "package_changed"):
                fingerprint(self.source)
        self.assertEqual(fingerprint(self.source), self.original)

    def test_hash_detects_a_change_after_obtaining_the_handle(self):
        path = self.source / self.project
        original = os.fdopen

        @contextmanager
        def modifying_handle(*args, **kwargs):
            with original(*args, **kwargs) as stream:
                yield stream
                with path.open("ab") as writer:
                    writer.write(b"new data")

        with patch.object(os, "fdopen", modifying_handle):
            with self.assertRaisesRegex(Incomplete, "asset_changed"):
                package.file_hash(path)
        self.assertEqual(path.read_bytes(), b"originalnew data")

    def test_voice_paths_are_unambiguous_before_any_file_lookup(self):
        digest = sha256(b"sample").hexdigest()
        for left, right in [("Piano/A.wav", "PIANO/a.wav"),
                            ("T\u00f6ne/A.wav", "To\u0308ne/A.wav")]:
            with self.subTest(right=right), self.assertRaisesRegex(Incomplete, "ambiguous_sample"):
                check_samples(self.source, {left: digest, right: digest})
        for name in ("/Voice/A.wav", "../A.wav", "A.wav", "Voice/A.aif",
                     "Voice//A.wav", "Voice/./A.wav", "Voice/folder/A.wav"):
            with self.subTest(name=name), self.assertRaisesRegex(Incomplete, "invalid_allowlist"):
                check_samples(self.source, {name: digest})

    def test_opaque_bytes_cannot_bypass_the_audio_path_check(self):
        sample = self.source / "Media/Samples/Voice/A.wav"
        sample.parent.mkdir(parents=True)
        sample.write_bytes(b"accepted sample")
        expected = {"Voice/A.wav": sha256(sample.read_bytes()).hexdigest()}
        check_samples(self.source, expected)
        for name in ("Media/stray.dat", "hidden.WAV", "other.flac", "preview.mp4"):
            extra = self.source / name
            extra.write_bytes(b"no recognizable header")
            with self.subTest(name=name), self.assertRaisesRegex(Incomplete, "unexpected_audio"):
                check_samples(self.source, expected)
            extra.unlink()

    def test_focus_rejects_a_numerically_equal_epoch_and_a_loaded_path_mismatch(self):
        from unittest.mock import Mock
        target = dict(project="work", epoch=1, header=3, region=4, strip=5)
        path = self.root / "Patch.exs"
        other = self.root / "alternative" / path.name
        other.parent.mkdir()
        for item in (path, other):
            item.write_bytes(b"instrument")
        for problem in ("epoch", "header", "file"):
            host = Mock()
            state = dict(target, inspector=target["strip"])
            host.read_focus.return_value = state
            host.read_inserts.return_value = dict(instrument="Sampler", active_effects=[])
            host.choose_instrument.return_value = path
            host.loaded.return_value = dict(instrument="Sampler", name=path.stem, file=path)
            host.diagnostic.return_value = self.signal(), 44100
            if problem == "epoch":
                state["epoch"] = True
            if problem == "header":
                state["header"] += 1
            if problem == "file":
                host.loaded.return_value["file"] = other
            reason = "load_unverified" if problem == "file" else "focus_changed"
            with self.subTest(problem=problem), self.assertRaisesRegex(Incomplete, reason):
                bind(host, target, path, sha256(path.read_bytes()).hexdigest(), stereo=True)
            host.diagnostic.assert_not_called()
            if problem == "epoch":
                host.select.assert_not_called()
            if problem == "header":
                host.load_sampler.assert_not_called()

    def test_reopened_copy_must_explicitly_report_completion(self):
        expected = dict(project="work", score="notes", controls=[], clock="tempo",
                        tracks=["first"], instruments="keys", markers=[])
        state = dict(expected, exported_markers=[], staging_available=False, missing_media=[],
                     audio_regions=[], external_midi=[], frozen=[], hidden=[])
        self.assertTrue(verify_reopen(expected, dict(state, complete=True)))
        for value in (None, False, 1, "true"):
            with self.subTest(complete=value), self.assertRaisesRegex(Incomplete, "incomplete_observation"):
                verify_reopen(expected, dict(state, complete=value))
        with self.assertRaisesRegex(Incomplete, "incomplete_observation"):
            verify_reopen(expected, state)

    @staticmethod
    def first_pulse(samples, channel, hz, ratio):
        lo, hi = 11025, 33075
        phase = np.arange(hi-lo) * (2*np.pi*hz/44100)
        samples[lo:hi, channel] = .12 * (np.sin(phase) + ratio*np.sin(3*phase))

    def test_ratio_and_fundamental_each_have_to_match_on_an_isolated_pulse(self):
        # All frequencies are exact bins in the 200 ms analysis. No other
        # partial or sound in the gaps can account for these rejections.
        for hz, ratio in [(440, .2999), (440, .3401), (435, .32), (445, .32)]:
            samples = self.signal()
            self.first_pulse(samples, 0, hz, ratio)
            with self.subTest(hz=hz, ratio=ratio), self.assertRaisesRegex(Incomplete, "wrong_instrument"):
                check_zones(samples, 44100, stereo=True)
        for ratio in (.3001, .3399):
            samples = self.signal()
            self.first_pulse(samples, 0, 440, ratio)
            self.assertAlmostEqual(check_zones(samples, 44100, stereo=True)[0]["ratio"], ratio, places=6)

    def test_both_mono_channels_must_qualify_inside_the_leakage_tolerance(self):
        samples = self.signal(False)
        # The two pure harmonic ratios straddle the limit. Their sample
        # difference is under 5e-8, so a leakage test alone accepts them.
        self.first_pulse(samples, 0, 440, .3399998)
        self.first_pulse(samples, 1, 440, .3400002)
        self.assertLess(np.max(np.abs(samples[:, 0] - samples[:, 1])), 5e-8)
        valid = np.repeat(samples[:, :1], 2, axis=1)
        self.assertEqual(len(check_zones(valid, 44100, stereo=False)), 3)
        for mono in (samples, samples[:, ::-1]):
            with self.assertRaisesRegex(Incomplete, "wrong_instrument"):
                check_zones(mono, 44100, stereo=False)

    def test_probe_format_is_checked_independently_of_pitch_and_gap_silence(self):
        samples = self.signal()
        end = round(4.25 * 44100)
        self.assertEqual(len(check_zones(samples[:end], 44100, stereo=True)), 3)
        for data, rate in [(samples[:end-1], 44100), (samples, 44100.01)]:
            with self.subTest(rate=rate), self.assertRaisesRegex(Incomplete, "invalid_diagnostic"):
                check_zones(data, rate, stereo=True)
        # A release margin is outside all gap and spectrum checks.
        for value in (-1., 1., np.inf, np.nan):
            invalid = samples.copy()
            invalid[round(.76*44100), 0] = value
            with self.subTest(value=value), self.assertRaisesRegex(Incomplete, "invalid_diagnostic"):
                check_zones(invalid, 44100, stereo=True)
