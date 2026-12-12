"""Synthetic host fixtures. No network, tokens, purchases or GUI are used."""
from io import BytesIO
import json
from pathlib import Path
import stat
import tempfile
import unittest
from unittest.mock import patch
from uuid import uuid4
import zipfile

import mido
import numpy as np
import soundfile as sf

from .suno_capture import Provider, suno_capture
from .suno_capture.media import (Unavailable, copy_to_cache, identity, inspect_wav, midi_observation,
                                 unpack_lanes)
from .suno_capture.observations import observe
from .suno_capture.provider import PARTS
from .suno_capture.reference import aligned, compare, freeze, mix_options, reject_voice_copy, studio_mix
from .suno_capture.studio import export
from .suno_capture.verify import verify


def waveform(key=60, rate=48000, frames=48000):
    t = np.arange(frames) / rate
    carrier = np.sin(t * 2 * np.pi * 440 * 2**((key - 69)/12))
    amp = np.maximum(0, np.sin(t * 6 * np.pi))**2
    return np.stack((amp * carrier, -amp * carrier), axis=1) * .15


def wave(samples, rate=48000):
    output = BytesIO()
    sf.write(output, samples, rate, format="WAV", subtype="FLOAT")
    return output.getvalue()


def midi():
    song = mido.MidiFile(ticks_per_beat=480)
    song.add_track().extend([mido.Message("note_on", note=60, velocity=90),
                             mido.Message("note_on", note=60, velocity=0, time=240)])
    stream = BytesIO()
    song.save(file=stream)
    return stream.getvalue()


def archive(entries):
    output = BytesIO()
    with zipfile.ZipFile(output, mode="w", allowZip64=True) as bundle:
        for name, data in entries:
            with bundle.open(name, "w", force_zip64=True) as entry:
                entry.write(data)
    return output.getvalue()


class Browser:
    def __init__(self, root):
        self.song = str(uuid4())
        self.data = dict(name="fixture", names=["Notes", "Vocal Cuts", "Empty"],
                         tempo=120, meter=[4, 4], position="1.1.1", seconds=0)
        self.zipped = root / "export.zip"
        self.zipped.write_bytes(archive([
            ("0 Notes.wav", wave(waveform())), ("1 Vocal Cuts.wav", wave(waveform(72))),
            ("2 Empty.wav", wave(waveform()*0))]))
        self.actions = []

    def snapshot(self):
        return json.loads(json.dumps(self.data))

    def click(self, role, label):
        self.actions.append((role, label))

    def links(self, name):
        return ["https://suno.com/song/" + self.song] if len(self.actions) >= 2 else []

    def export_link(self, version, started):
        if version == identity(self.data) and started == 1000 and ("menuitem", "Full Song") in self.actions:
            return "https://suno.com/song/" + self.song

    def multitrack_key(self, version, started):
        if version == identity(self.data) and started == 1000 and ("menuitem", "Multitrack") in self.actions:
            return "download"

    def downloads(self):
        if len(self.actions) < 4:
            return []
        return [dict(key="download", started=1000, complete=True, path=self.zipped)]


class Capture(unittest.TestCase):
    def setUp(self):
        private = tempfile.TemporaryDirectory()
        self.addCleanup(private.cleanup)
        self.root = Path(private.name)
        self.clock = 1000
        self.calls = []
        self.urls = {}
        self.behavior = {}
        self.provider = Provider(self.root, self.call, lambda url: BytesIO(self.urls[url]),
                                 sleep=self.sleep, now=lambda: self.clock)
        self.browser = Browser(self.root)
        self.source = dict(browser=self.browser, version=identity(self.browser.snapshot()),
                           roles=["midi", "tonal", "tonal"])

    def sleep(self, delay):
        self.clock += delay

    def call(self, name, args):
        self.calls.append((name, args))
        self.assertNotIn("confirm", args)
        if name in self.behavior:
            return self.behavior[name](args)
        if name == "account_usage":
            return dict(features=["audio.download", "audio.midi", "generate.stems"],
                        suno_account=dict(credits_remaining=100, download_credits_remaining=0))
        if name == "audio_retrieve":
            return dict(id=args["id"], status="complete", metadata=dict(type="generate", duration=1))
        if name == "library_list":
            if ("menuitem", "Full Song") in self.browser.actions:
                return dict(items=[dict(id=self.browser.song, created_at="1970-01-01T00:16:40Z")])
            return {"items": []}
        if name == "audio_analysis":
            return dict(status="complete", beats=[{"time_s": 0}], sections=None, bpm=119.9)
        if name == "audio_download":
            self.assertEqual(args["format"], "wav")
            url = "https://example.org/private?temporary"
            self.urls[url] = wave(waveform() + waveform(72))
            return dict(status="ok", format="wav", url=url, expires_at=2000)
        raise AssertionError(name)

    def asset(self, samples, rate=48000):
        return inspect_wav(copy_to_cache(BytesIO(wave(samples, rate)), self.root, 2**21, ".wav"))

    def test_missing_guitars_prevent_the_second_split(self):
        for dropped in ("status", "download"):
            with self.subTest(dropped=dropped):
                self.calls.clear()
                provider = Provider(self.root / dropped, self.call, lambda url: BytesIO(self.urls[url]),
                                    sleep=self.sleep, now=lambda: self.clock)
                self.behavior["audio_retrieve"] = lambda a: dict(
                    status="complete", id=a["id"], metadata=dict(duration=1, model="test"))
                self.behavior["audio_stems_create"] = lambda a: dict(id=a["mode"])

                def retrieve(args):
                    mode = args["group_id"]
                    return dict(id=mode, source_audio_id="mix", mode=mode, status="partial", stems=[
                        dict(name=part, take=take, audio_id=f"{part}-{take}-{mode}",
                             status="failed" if part == "guitar" and dropped == "status" else "complete")
                        for part in PARTS[mode] for take in (1, 2)])

                def download(args):
                    if dropped == "download" and args["id"].startswith("guitar-"):
                        return {"status": "invalid_asset"}
                    url = "https://example.org/test"
                    self.urls[url] = wave(waveform())
                    return dict(status="ok", format="wav", url=url)

                self.behavior.update(audio_stems_retrieve=retrieve, audio_download=download)
                result = suno_capture(provider, "missing", clip_id="mix")
                self.assertEqual(result.get("reason"), "reference_unresolved")
                self.assertEqual([a["mode"] for name, a in self.calls if name == "audio_stems_create"],
                                 ["twelve"])

    def test_lost_creation_or_damaged_ledger_never_creates_again(self):
        clip, digest = self.split_inputs()
        def lost(args):
            raise TimeoutError()
        self.behavior["audio_stems_create"] = lost
        with self.assertRaisesRegex(Unavailable, "response_lost"):
            self.provider.split(clip, digest, "two")
        ledger, = self.root.glob("stems-*.json")
        original = ledger.read_bytes()
        for contents in (original, b"{}", b"{", b'{"source":"mix"}', None):
            with self.subTest(contents=contents is None):
                if contents is None:
                    ledger.unlink()
                else:
                    ledger.write_bytes(contents)
                with self.assertRaisesRegex(Unavailable, "creation_unresolved|invalid_ledger"):
                    self.provider.split(clip, digest, "two")
        self.assertEqual(sum(n == "audio_stems_create" for n, _ in self.calls), 1)

    def test_damaged_studio_and_asset_ledgers_do_not_repeat_actions(self):
        self.behavior["audio_download"] = lambda args: {"reason": "requires_credit"}
        with self.assertRaises(Unavailable):
            self.provider.wav("asset")
        next(self.root.glob("audio_download-*.json")).write_text("{}")
        with self.assertRaisesRegex(Unavailable, "invalid_ledger"):
            self.provider.wav("asset")
        self.assertEqual(sum(n == "audio_download" for n, _ in self.calls), 1)
        export(self.provider, self.browser, "job", self.source["version"], self.source["roles"])
        next(self.root.glob("studio-*.json")).write_text("{}")
        with self.assertRaisesRegex(Unavailable, "invalid_ledger"):
            export(self.provider, self.browser, "job", self.source["version"], self.source["roles"])
        self.assertEqual(len(self.browser.actions), 4)

    def split_inputs(self):
        self.behavior["audio_retrieve"] = lambda args: dict(
            id=args["id"], status="complete", metadata=dict(type="generate", duration=1,
                model="test" if args["id"] in {"mix", "alias"} else None))
        return self.provider.clip("mix"), self.provider.wav("mix")["sha256"]

    def test_split_rechecks_authority_and_the_exact_verified_recording(self):
        clip = dict(id="mix", seconds=1, mix=True, stem=False)
        self.behavior["audio_stems_create"] = lambda args: {"status": "requires_credit"}
        with self.assertRaisesRegex(Unavailable, "split_unavailable"):
            self.provider.split(clip, "forged", "two")
        clip, digest = self.split_inputs()
        with self.assertRaisesRegex(Unavailable, "version_mismatch"):
            self.provider.split(clip, "forged", "two")
        (self.root / (digest + ".wav")).write_bytes(wave(waveform(80)))
        with self.assertRaisesRegex(Unavailable, "artifact_changed"):
            self.provider.split(clip, digest, "two")
        self.assertFalse(any(n == "audio_stems_create" for n, _ in self.calls))

    def test_split_binds_retagged_pcm_and_rejects_unverified_groups(self):
        raw = wave(waveform())
        tagged = raw[:4] + (len(raw)+4).to_bytes(4, "little") + raw[8:] + b"JUNK\x04\0\0\0meta"
        def download(args):
            url = "https://example.org/" + args["id"]
            self.urls[url] = raw if args["id"] == "mix" else tagged
            return dict(status="ok", format="wav", url=url)
        self.behavior["audio_download"] = download
        self.behavior["audio_stems_create"] = lambda args: {"id": "mismatched"}
        self.behavior["audio_stems_retrieve"] = lambda args: {"source_audio_id": "other"}
        clip, digest = self.split_inputs()
        with self.assertRaisesRegex(Unavailable, "version_mismatch"):
            self.provider.split(clip, digest, "twelve")
        other = self.provider.clip("alias")
        with self.assertRaisesRegex(Unavailable, "duplicate_source"):
            self.provider.split(other, self.provider.wav("alias")["sha256"], "twelve")
        del self.behavior["audio_retrieve"]
        self.assertFalse(self.provider.clip("mix")["mix"])
        self.assertEqual(sum(n == "audio_stems_create" for n, _ in self.calls), 1)

    def test_zero_balance_allows_only_verified_free_members_with_feature(self):
        part, = self.stem_ledger(self.asset(waveform()), ["bass-1"])
        features = ["audio.midi"]
        self.behavior["account_usage"] = lambda args: dict(features=features,
                                                           suno_account=dict(credits_remaining=0))
        url = "https://example.org/free"
        self.urls[url] = midi()
        self.behavior["audio_midi"] = lambda args: dict(status="ok", url=url, instruments=[dict(note_count=1)])
        with self.assertRaisesRegex(Unavailable, "quota_exhausted"):
            self.provider.midi(part)
        with self.provider.transaction("stems", dict(id="mix", mode="twelve")) as (state, commit):
            state["origin"] = "generate.stems"
            commit()
        features.clear()
        with self.assertRaisesRegex(Unavailable, "no_permission"):
            self.provider.midi(part)
        features.append("audio.midi")
        self.assertEqual(self.provider.midi(part)["counts"], [1])
        self.assertEqual([a for n, a in self.calls if n == "audio_midi"], [{"id": "bass-1"}])
        receipt = json.loads(next(self.root.glob("audio_midi-*.json")).read_bytes())
        self.assertEqual(receipt["maximum_cost"], 0)

    def test_identical_display_metadata_in_another_tab_is_not_a_cache_key(self):
        self.assertEqual(suno_capture(self.provider, "tab", **self.source)["status"], "ok")
        other = Browser(self.root)
        other.zipped.write_bytes(archive([("0 Notes.wav", wave(waveform(74))),
                                         ("1 Vocal Cuts.wav", wave(waveform(72))),
                                         ("2 Empty.wav", wave(waveform()*0))]))
        self.assertEqual(self.browser.snapshot(), other.snapshot())
        result = suno_capture(self.provider, "tab", **dict(self.source, browser=other))
        self.assertEqual(result.get("reason"), "version_mismatch")
        self.assertEqual(other.actions, [])
        with self.assertRaisesRegex(Unavailable, "version_mismatch"):
            export(self.provider, other, "tab", self.source["version"], self.source["roles"])

    def test_stable_project_revision_survives_reconnection(self):
        self.browser.data.update(project_id="arrangement", revision="one")
        self.source["version"] = identity(self.browser.snapshot())
        original = suno_capture(self.provider, "stable", **self.source)
        self.assertEqual(original["status"], "ok")
        other = Browser(self.root)
        other.data.update(project_id="arrangement", revision="one")
        self.assertEqual(suno_capture(self.provider, "stable", **dict(self.source, browser=other)), original)
        other.data["revision"] = "two"
        self.assertEqual(suno_capture(self.provider, "stable", **dict(self.source, browser=other))["status"],
                         "unavailable")
        self.assertFalse(other.actions)

    def test_expired_export_cannot_adopt_a_late_notice(self):
        click = self.browser.click
        def lost(role, label):
            click(role, label)
            if label == "Full Song":
                raise TimeoutError()
        self.browser.click = lost
        args = (self.provider, self.browser, "late", self.source["version"], self.source["roles"])
        with self.assertRaises(TimeoutError):
            export(*args)
        self.clock += 901
        self.browser.song = str(uuid4())
        with self.assertRaisesRegex(Unavailable, "export_unresolved"):
            export(*args)
        self.assertFalse(any(n == "audio_retrieve" for n, _ in self.calls))
        self.assertEqual(len(self.browser.actions), 2)

    def test_unrelated_concurrent_or_paginated_songs_cannot_resolve_an_export(self):
        for case in ("different", "second_page", "no_receipt", "old"):
            with self.subTest(case=case):
                self.calls.clear()
                self.clock = 1000
                self.browser = Browser(self.root)
                unrelated = str(uuid4())
                def page(args):
                    if not self.browser.actions:
                        return dict(items=[])
                    song = unrelated if case == "different" or args.get("cursor") else self.browser.song
                    when = "1970-01-01T00:16:39Z" if case == "old" else "1970-01-01T00:16:40Z"
                    cursor = "next" if case == "second_page" and not args.get("cursor") else None
                    return dict(items=[dict(id=song, created_at=when)], next_cursor=cursor)
                self.behavior["library_list"] = page
                if case == "no_receipt":
                    self.browser.export_link = lambda *args: None
                with self.assertRaisesRegex(Unavailable, "version_mismatch|export_unresolved"):
                    export(self.provider, self.browser, case, self.source["version"], self.source["roles"])
                self.assertFalse(any(n == "audio_retrieve" for n, _ in self.calls))
                self.assertEqual(len(self.browser.actions), 2)

    def test_vocal_name_never_resolves_a_mixed_lane(self):
        for role in ("mixed", "unknown", "", None):
            with self.subTest(role=role):
                source = dict(self.source, roles=["midi", role, "tonal"])
                result = suno_capture(self.provider, "role-" + str(role), **source)
                self.assertEqual(result.get("reason"), "reference_unresolved")
        self.assertFalse(self.browser.actions)
        self.assertFalse(self.calls)

    def test_both_separations_must_match_the_actual_source_clock(self):
        bass, voice = waveform(47), waveform(77)
        empty = self.asset(bass * 0)
        for silent in (False, True):
            with self.subTest(silent=silent):
                full = empty if silent else self.asset(bass + voice)
                def row(part, group, data):
                    return dict(id=group + part, take=1, part=part, role="tonal", media=data,
                                source_sha=full["sha256"], group=group, epoch="same")
                banks = {p: self.asset(np.roll(x, 4320, axis=0))
                         for p, x in [("bass", bass), ("vocals", voice)]}
                entries = [row(p, "twelve", banks.get(p, empty)) for p in PARTS["twelve"]]
                pair = [row("vocals", "two", banks["vocals"]), row("instrumental", "two", banks["bass"])]
                with self.assertRaisesRegex(Unavailable, "reference_unresolved|version_mismatch"):
                    mix_options(self.root, full, "same", entries, pair, [0, 48000])

    def test_no_attacks_do_not_make_an_active_third_silent(self):
        t = np.arange(144000) / 48000
        def held(hz):
            x = np.sin(2 * np.pi * hz * t) * .01
            x[4800:4850] += .45
            return self.asset(np.stack([x, x], axis=1))
        reference = held(325)
        other = held(980)
        report = compare(self.root, reference, other, [0, len(t)])
        self.assertEqual(report["thirds"], [1.0, None, None])
        self.assertFalse(aligned(report))
        self.assertFalse(aligned(dict(thirds=[1.0, None, None], leakage=0)))
        quiet = np.zeros((len(t), 2))
        quiet[4800:4850] = .45
        silent = compare(self.root, self.asset(quiet), self.asset(.99 * quiet), [0, len(t)])
        self.assertTrue(aligned(silent))
        self.assertEqual(silent["activity"], [[True, True], [False, False], [False, False]])
        self.assertFalse(aligned(compare(self.root, reference, self.asset(quiet), [0, len(t)])))

    def test_distributed_vocal_copy_and_fallback_master_are_rejected(self):
        x = waveform(60)[:, 0]
        voice = np.stack([x, x], axis=1)
        left = self.asset(voice * [1, 0])
        right = self.asset(voice * [0, 1])
        vocal, full = self.asset(voice), self.asset(2 * voice)
        def part(label, recording):
            return dict(id=label, part=label, take=1, media=recording, role="tonal",
                        epoch="one", source_sha=full["sha256"], group="group")
        observed = [part("guitar", left), part("bass", right)]
        witness = dict(part("vocals", vocal), role="voice")
        reject_voice_copy(self.root, [witness], observed)
        with self.subTest(source="studio"), self.assertRaisesRegex(Unavailable, "reference_unresolved"):
            studio_mix(self.root, full, observed + [witness], "one", [0, len(x)])
        empty = self.asset(voice * 0)
        rows = [part(name, empty) for name in PARTS["twelve"] if name not in ("guitar", "bass", "vocals")]
        with self.subTest(source="split"), self.assertRaisesRegex(Unavailable, "reference_unresolved"):
            mix_options(self.root, full, "one", rows + observed + [witness],
                        [part("instrumental", self.asset(.99 * voice))], [0, len(x)])

    def test_malformed_track_framing_fails_capture_and_replay(self):
        self.prepare_finished_mix()
        original = suno_capture(self.provider, "framing", clip_id="mix")["manifest"]
        receipt = self.root / ("reference-" + identity("framing") + ".json")
        song = midi()
        def replace_track(track):
            return song[:18] + len(track).to_bytes(4, "big") + track
        voice = song[22:-4]
        for data in [replace_track(voice), replace_track(song[22:] + b"\x00\xb0\x07\x01"),
                     replace_track(song[22:] + b"\x00\xff\x2f\x00"), song + b"trailing"]:
            path = copy_to_cache(BytesIO(data), self.root, 2**21, ".mid")
            with self.subTest(acquire=path.stem[:8]), self.assertRaisesRegex(Unavailable, "invalid_midi"):
                midi_observation(path, [1])
            plan = {k: v for k, v in original.items() if k != "digest"}
            part = next(p for p in plan["parts"] if "midi" in p)
            part["midi"] = dict(file=path.name, sha256=path.stem, ppq=480, counts=[1])
            receipt.write_text(json.dumps(dict(plan=plan, digest=identity(plan))))
            with self.subTest(replay=path.stem[:8]), self.assertRaises(Unavailable):
                verify(receipt)

    def test_frozen_selection_survives_changed_optional_analysis_on_resume(self):
        self.behavior["audio_analysis"] = lambda a: {"status": "unavailable"}
        with patch("Scripts.suno_capture.observe", side_effect=Unavailable("interrupted")):
            result = suno_capture(self.provider, "interrupted", **self.source)
        self.assertEqual(result.get("reason"), "interrupted")
        count = len(self.calls)
        del self.behavior["audio_analysis"]
        restart = Provider(self.root, self.call, self.provider.download, sleep=self.sleep, now=lambda: self.clock)
        result = suno_capture(restart, "interrupted", **self.source)
        self.assertEqual(result["status"], "ok", result.get("reason"))
        self.assertEqual(result["manifest"]["analysis"], {})
        self.assertEqual(count, len(self.calls))
        self.assertEqual(len(self.browser.actions), 4)
        selection = json.loads(next(self.root.glob("selection-*.json")).read_bytes())
        self.assertEqual(selection["key"], identity(selection["plan"]))
        self.assertNotIn("observation", selection["plan"]["parts"][0])

    def test_receipt_cannot_reclassify_or_swap_artifacts_by_rehashing(self):
        self.prepare_finished_mix()
        job = "integrity"
        self.assertEqual(suno_capture(self.provider, job, clip_id="mix")["status"], "ok")
        path = self.root / ("reference-" + identity(job) + ".json")
        original = path.read_bytes()
        for change in ("class", "observations", "midi", "level", "text"):
            plan = json.loads(original)["plan"]
            first, second = [p for p in plan["parts"] if not p["media"]["silent"]]
            if change == "class":
                plan["reference_class"] = "matched_original"
            elif change == "observations":
                first["observation"], second["observation"] = second["observation"], first["observation"]
            elif change == "midi":
                second.pop("midi_failure")
                second["midi"] = first["midi"]
            else:
                plan["over_unity"] = "untrusted" if change == "text" else True
            path.write_text(json.dumps(dict(plan=plan, digest=identity(plan))))
            with self.subTest(change=change, mode="verify"), self.assertRaises(Unavailable):
                verify(path)
            with self.subTest(change=change, mode="resume"):
                self.assertEqual(suno_capture(self.provider, job, clip_id="mix")["status"], "unavailable")
        path.write_bytes(original)
        self.assertEqual(verify(path)["provider_notes"], 1)

    def test_changed_artifact_during_observation_blocks_publication(self):
        def tamper(root, part, **options):
            result = observe(root, part, **options)
            (root / part["media"]["file"]).write_bytes(b"changed")
            return result
        with patch("Scripts.suno_capture.observe", side_effect=tamper):
            result = suno_capture(self.provider, "changed", **self.source)
        self.assertEqual(result["status"], "unavailable")
        self.assertFalse(list(self.root.glob("reference-*.json")))

    def test_frozen_selection_cannot_be_rehashed_to_match_a_changed_receipt(self):
        result = suno_capture(self.provider, "class", **self.source)
        self.assertEqual(result["manifest"]["reference_class"], "matched_stem_sum")
        path = next(self.root.glob("reference-*.json"))
        selection = next(self.root.glob("selection-*.json"))
        for record, name in [(path, "digest"), (selection, "key")]:
            value = json.loads(record.read_bytes())
            value["plan"]["reference_class"] = "matched_original"
            value[name] = identity(value["plan"])
            record.write_text(json.dumps(value))
        with self.assertRaises(Unavailable):
            verify(path)
        self.assertEqual(suno_capture(self.provider, "class", **self.source)["status"], "unavailable")

    def test_malformed_nested_provider_fields_return_named_failures(self):
        self.behavior["audio_retrieve"] = lambda a: dict(
            id=a["id"], status="complete", metadata=dict(type=42, duration=1))
        with self.subTest(field="metadata"):
            result = suno_capture(self.provider, "invalid", clip_id="wrong")
            self.assertEqual(result, dict(status="unavailable", reason="invalid_response"))
        self.prepare_finished_mix()
        url = "https://example.org/invalid"
        self.urls[url] = midi()
        self.behavior["audio_midi"] = lambda a: dict(status="ok", url=url, instruments=[None])
        with self.subTest(field="instruments"):
            result = suno_capture(self.provider, "missing", clip_id="mix")
            self.assertEqual(result["status"], "ok")
            for part in result["manifest"]["parts"]:
                if not part["media"]["silent"]:
                    self.assertEqual(part["midi_failure"], "invalid_response")
                    self.assertIn("observation", part)

    def test_silent_or_unusable_inventory_stops_before_two(self):
        for case in ("silent", "clipped", "duplicate", "vocal"):
            with self.subTest(case=case):
                self.calls.clear()
                self.prepare_finished_mix()
                original = self.behavior["audio_download"]
                def damaged(args):
                    result = original(args)
                    if args["id"].startswith(("guitar-", "bass-")):
                        sample = {"silent": waveform()*0, "clipped": waveform()*10,
                                  "duplicate": waveform(51),
                                  "vocal": waveform(76) * int(args["id"].startswith("bass-"))}[case]
                        self.urls[result["url"]] = wave(sample)
                    return result
                self.behavior["audio_download"] = damaged
                host = Provider(self.root / case, self.call, lambda url: BytesIO(self.urls[url]),
                                now=lambda: self.clock, sleep=self.sleep)
                result = suno_capture(host, "test", clip_id="mix")
                self.assertEqual(result["status"], "unavailable")
                self.assertEqual([a["mode"] for n,a in self.calls if n == "audio_stems_create"], ["twelve"])

    def test_damaged_history_cannot_erase_a_member(self):
        child, = self.stem_ledger(self.asset(waveform()), ["child"])
        self.behavior["audio_retrieve"] = lambda a: dict(id=a["id"], status="complete",
                                                         metadata=dict(model="test", duration=1))
        self.behavior["audio_stems_create"] = lambda a: {"status": "failed"}
        raw = next(self.root.glob("stems-*.json"))
        clean = json.loads(raw.read_bytes())
        self.assertTrue(self.provider.clip(child["id"])["stem"])
        for case in ("erased", "changed", "deleted"):
            with self.subTest(case=case):
                if case == "deleted":
                    raw.unlink()
                else:
                    state = dict(clean, status="unknown")
                    if case == "erased":
                        state.pop("status")
                    raw.write_text(json.dumps(state))
                with self.assertRaisesRegex(Unavailable, "invalid_ledger|split_unavailable"):
                    clip = self.provider.clip(child["id"])
                    self.provider.split(clip, child["media"]["sha256"], "two")
        self.assertFalse(any(name == "audio_stems_create" for name, _ in self.calls))

    def test_key_reuse_and_group_polling_are_distinct(self):
        clip, digest = self.split_inputs()
        keys = []
        def create(args):
            keys.append(args["idempotency_key"])
            if len(keys) == 1:
                raise TimeoutError()
            return dict(id="found")
        self.behavior.update(audio_stems_create=create, audio_stems_retrieve=lambda a: dict(
            source_audio_id="mix", id="found", mode="two", status="partial",
            stems=[dict(name="instrumental", take=1, audio_id="stem", status="complete")]))
        with self.assertRaisesRegex(Unavailable, "response_lost"):
            self.provider.split(clip, digest, "two")
        with self.assertRaisesRegex(Unavailable, "creation_unresolved"):
            self.provider.split(clip, digest, "two")
        self.assertEqual(len(keys), 1)
        recover = self.provider.recover_split
        self.clock += 40
        self.assertEqual(recover(clip, digest, "two")[0]["id"], "stem")
        self.assertEqual(recover(clip, digest, "two")[0]["id"], "stem")
        self.assertEqual(keys, [keys[0], keys[0]])
        with self.assertRaisesRegex(Unavailable, "creation_unresolved"):
            recover(clip, digest, "twelve")
        self.assertEqual(len(keys), 2)

    def test_missing_result_capability_is_rejected_before_export(self):
        class EarlierTab(Browser):
            export_link = None
        tab = EarlierTab(self.root)
        result = suno_capture(self.provider, "incompatible", **dict(self.source, browser=tab))
        self.assertEqual(result.get("reason"), "browser_capability_unavailable")
        self.assertFalse(tab.actions)
        self.assertFalse(self.calls)

    def test_equal_browser_instances_do_not_share_a_tab_identity(self):
        class EqualBrowser(Browser):
            def __hash__(self):
                return hash(self.data["name"])
            def __eq__(self, other):
                return isinstance(other, EqualBrowser) and self.data == other.data
        self.browser = EqualBrowser(self.root)
        args = dict(self.source, browser=self.browser)
        result = suno_capture(self.provider, "equal", **args)
        self.assertEqual(result["status"], "ok")
        tab = EqualBrowser(self.root)
        self.assertEqual(tab, self.browser)
        self.assertIsNot(tab, self.browser)
        self.assertEqual(suno_capture(self.provider, "equal", **dict(args, browser=tab)).get("reason"),
                         "version_mismatch")
        self.assertEqual(tab.actions, [])

    def test_unrelated_timely_archive_is_rejected_without_a_full_wav(self):
        self.behavior["audio_download"] = lambda a: dict(reason="requires_credit")
        self.browser.multitrack_key = lambda version, started: "the requested export"
        self.browser.zipped.write_bytes(archive([("0 Notes.wav", wave(waveform(78))),
                                               ("1 Vocal Cuts.wav", wave(waveform(65))),
                                               ("2 Empty.wav", wave(waveform()*0))]))
        result = suno_capture(self.provider, "unrelated", **self.source)
        self.assertEqual(result.get("reason"), "version_mismatch")
        self.assertFalse(list(self.root.glob("reference-*.json")))
        self.browser.multitrack_key = lambda version, started: "download"
        self.assertEqual(suno_capture(self.provider, "unrelated", **self.source)["status"], "unavailable")
        self.assertEqual(len(self.browser.actions), 4)

    def test_valid_notes_do_not_justify_malformed_conductor_metadata(self):
        base = midi()
        def add(meta):
            track = b"\x00\xff" + meta + base[22:]
            return copy_to_cache(BytesIO(base[:18]+len(track).to_bytes(4,"big")+track),
                                 self.root, 2**20, ".mid")
        for valid in (b"\x51\x03\x07\xa1\x20", b"\x58\x04\x04\x02\x18\x08"):
            self.assertEqual(midi_observation(add(valid), [1])["counts"], [1])
        for meta in (b"\x51\x04\x07\xa1\x20\x00", b"\x51\x03\x00\x00\x00",
                     b"\x58\x04\x00\x02\x18\x08", b"\x58\x04\x04\x08\x18\x08",
                     b"\x58\x05\x04\x02\x18\x08\x00"):
            with self.subTest(event=meta.hex()), self.assertRaisesRegex(Unavailable, "invalid_midi"):
                midi_observation(add(meta), [1])

    def test_short_final_power_window_at_noninteger_hop_rate(self):
        samples = np.zeros((44100, 2))
        samples[-1, 0] = .0009
        media = self.asset(samples, rate=44100)
        self.assertFalse(media["silent"])
        observed = observe(self.root, dict(media=media, role="noise"))
        self.assertTrue(any(a <= 44099 < b for a, b in observed["spans"]))
        self.assertTrue(any(0 <= 44099 - at < 221 for at in observed["attacks"]))
        samples[-1, 0] = .0005
        self.assertTrue(self.asset(samples, rate=44100)["silent"])

    def test_excluded_vocal_sum_cannot_be_a_target_or_instrument(self):
        x = waveform(60)[:,0]
        pair = np.stack([x,x], axis=1)
        full = self.asset(2*pair)
        def entry(part, data, role):
            return dict(part=part, media=self.asset(data), role=role, take=1, group="test",
                        epoch="one", source_sha=full["sha256"], id=part)
        voices = [entry("vocals", pair*[1,0], "voice"), entry("backing_vocals", pair*[0,1], "voice")]
        target = entry("bass", pair, "tonal")
        independent = entry("bass", pair * [1, -1], "tonal")
        with self.subTest(source="studio"), self.assertRaises(Unavailable):
            studio_mix(self.root, full, voices+[target], "one", [0,len(x)])
        empty = [entry(p,pair*0,"tonal") for p in PARTS["twelve"]
                 if p not in {"bass","vocals","backing_vocals"}]
        with self.subTest(source="separation"), self.assertRaises(Unavailable):
            mix_options(self.root, full, "one", voices+empty+[target],
                        [entry("instrumental", .99*pair, "tonal")], [0,len(x)])
        # A different, non-vocal observation must not authorize a vocal target.
        with self.subTest(source="target only"), self.assertRaises(Unavailable):
            studio_mix(self.root, None, voices+[independent], "one", [0,len(x)], original=target["media"])
        with self.subTest(source="paired master only"), self.assertRaises(Unavailable):
            mix_options(self.root, full, "one", voices+empty+[independent],
                        [entry("instrumental", .99*pair, "tonal")], [0,len(x)])

    def test_synchronous_derivatives_must_not_move_the_source_clock(self):
        x = np.zeros((3 * 48000, 2))
        for start in range(0, len(x), 48000):
            x[start+4800] = x[start+9120] = .4
        source, silent = self.asset(x), self.asset(x * 0)
        for shift in (4320, -4320, 0):
            with self.subTest(shift=shift):
                y = np.roll(x, shift, axis=0)
                report = compare(self.root, source, self.asset(.97 * y), [0, len(x)])
                self.assertEqual(report["thirds"], [.5 if shift else 1.] * 3)
                def row(part, group, data):
                    return dict(id=group + part, take=1, part=part, role="tonal", media=data,
                                source_sha=source["sha256"], group=group, epoch="same")
                banks = dict(bass=self.asset(y * [1, 0]), vocals=self.asset(y * [0, 1]))
                entries = [row(p, "twelve", banks.get(p, silent)) for p in PARTS["twelve"]]
                pair = [row("vocals", "two", banks["vocals"]), row("instrumental", "two", banks["bass"])]
                if shift:
                    with self.subTest(check="choice"), self.assertRaises(Unavailable):
                        mix_options(self.root, source, "same", entries, pair, [0, len(x)])
                    self.assertFalse(aligned(report))
                    self.assertEqual(report["offsets"], [{"offset_frames": shift, "f1": 1.}] * 3)
                else:
                    self.assertTrue(aligned(report))
                    self.assertTrue(mix_options(self.root, source, "same", entries, pair, [0, len(x)]))


    def test_offline_replay_uses_the_same_checkpoints_as_capture(self):
        self.prepare_finished_mix()
        job = "guarded"
        self.assertEqual(suno_capture(self.provider, job, clip_id="mix")["status"], "ok")
        call_count = len(self.calls)
        path = self.root / ("reference-" + identity(job) + ".json")
        intent = self.root / ("intent-" + identity(job) + ".json")
        saved, previous = path.read_bytes(), intent.read_bytes()
        receipt = json.loads(saved)
        part = next(p for p in receipt["plan"]["parts"] if "midi" in p)
        part.pop("midi")
        part["midi_failure"] = "failed"
        receipt["digest"] = identity(receipt["plan"])
        path.write_text(json.dumps(receipt))
        intent.write_text(json.dumps(dict(json.loads(previous), complete=receipt["digest"])))
        with self.subTest(change="rewritten decision"), self.assertRaises(Unavailable):
            verify(path)
        self.assertEqual(suno_capture(self.provider, job, clip_id="mix")["status"], "unavailable")
        path.write_bytes(saved)
        intent.write_bytes(previous)
        for op in ("selection", "intent", "audio_download", "stems", "audio_midi", "observation", "reference"):
            if op in {"audio_midi", "audio_download"}:
                args = dict(id=part["id"])
                if op == "audio_download":
                    args["format"] = "wav"
                record = self.root / (op + "-" + identity(args) + ".json")
            else:
                record = next(self.root.glob(op + "-*.json"))
            marker = record.with_suffix(".checkpoint")
            old = marker.read_bytes() if marker.exists() else None
            marker.write_text(json.dumps({"target": record.name, "digest": "wrong"}))
            with self.subTest(operation=op), self.assertRaises(Unavailable):
                verify(path)
            if old is None:
                marker.unlink()
            else:
                marker.write_bytes(old)
        self.assertEqual(verify(path)["provider_notes"], 1)
        self.assertEqual(len(self.calls), call_count)


    def test_interrupted_publication_preserves_the_chosen_missing_midi(self):
        from .suno_capture.media import write_json
        self.prepare_finished_mix()
        # A lost reply may give a different result next time.
        transcribe = self.behavior["audio_midi"]
        def lost(args):
            if args["id"].startswith("bass"):
                raise TimeoutError()
            return transcribe(args)
        self.behavior["audio_midi"] = lost
        def interrupt(path, data):
            if path.name.startswith("reference-"):
                raise OSError("interrupted before the receipt")
            write_json(path, data)
        with patch("Scripts.suno_capture.provider.write_json", side_effect=interrupt):
            result = suno_capture(self.provider, "publication", clip_id="mix")
        self.assertEqual(result["status"], "unavailable")
        intent = json.loads(next(self.root.glob("intent-*.json")).read_bytes())
        self.assertIn("complete", intent)
        self.assertFalse(list(self.root.glob("reference-*.json")))
        count = len(self.calls)
        self.behavior["audio_midi"] = transcribe
        restarted = suno_capture(self.provider, "publication", clip_id="mix")
        self.assertEqual(restarted["status"], "ok", restarted.get("reason"))
        self.assertEqual(restarted["manifest"]["digest"], intent["complete"])
        part = next(p for p in restarted["manifest"]["parts"] if p["part"] == "bass")
        self.assertEqual(part["midi_failure"], "response_lost")
        self.assertEqual(verify(next(self.root.glob("reference-*.json")))["provider_notes"], 0)
        self.assertEqual(len(self.calls), count)


    def test_interrupted_checkpoint_finishes_only_the_exact_saved_operation(self):
        from .suno_capture.media import write_json
        self.behavior["audio_download"] = lambda args: {"reason": "requires_credit"}
        def interrupt(path, data):
            if path.suffix == ".json" and ("refusal" in data or "archive" in data):
                raise OSError("interrupted after checkpoint")
            write_json(path, data)
        provider = Provider(self.root, self.fail, self.fail, now=lambda: self.clock)
        with patch("Scripts.suno_capture.provider.write_json", side_effect=interrupt):
            with self.assertRaises(OSError):
                self.provider.wav("asset")
            with self.assertRaises(OSError):
                export(self.provider, self.browser, "restart", self.source["version"], self.source["roles"])
        with self.subTest(operation="refused"), self.assertRaisesRegex(Unavailable, "requires_credit"):
            provider.wav("asset")
        with self.subTest(operation="downloaded"):
            export(self.provider, self.browser, "restart", self.source["version"], self.source["roles"])
            self.assertEqual(len(self.browser.actions), 4)
        self.assertEqual(sum(n == "audio_download" for n, _ in self.calls), 1)
        # A damaged primary after the commit is not an interruption.
        next(self.root.glob("audio_download-*.json")).write_text("{}")
        with self.assertRaisesRegex(Unavailable, "invalid_ledger"):
            provider.wav("asset")


    def test_studio_rendered_midi_voice_cut_silence_and_cache(self):
        self.source["instruments"] = {"lane-0": {"instrument": "keys", "harmonics": [1, .1]}}
        result = suno_capture(self.provider, "job", **self.source)
        self.assertEqual(result["status"], "ok", result.get("reason"))
        manifest = result["manifest"]
        self.assertEqual(manifest["reference_class"], "matched_stem_sum")
        part, inactive = manifest["parts"]
        self.assertEqual(part["role"], "midi")
        self.assertNotIn("id", part)
        self.assertTrue(inactive["media"]["silent"])
        self.assertNotIn("observation", inactive)
        self.assertEqual(manifest["mix"]["pcm_sha256"], part["media"]["pcm_sha256"])
        summary = verify(next(self.root.glob("reference-*.json")))
        self.assertEqual(summary["active"], 1)
        self.assertEqual(summary["rendered_midi_lanes"], 1)
        self.assertEqual(manifest["grid"]["tempo"], 120)
        self.assertEqual(manifest["analysis"]["bpm"], 119.9)
        self.assertEqual(manifest["analysis"]["beats"], [])
        local = next(self.root.glob("observation-*.json"))
        self.assertIn(60, [n[2] for n in json.loads(local.read_bytes())["notes"]])
        self.assertFalse(any(name == "audio_midi" for name, _ in self.calls))
        self.assertEqual(result, suno_capture(self.provider, "job", **self.source))
        self.assertEqual(len(self.browser.actions), 4)
        for f in self.root.glob("*.json"):
            self.assertNotIn(b"https:", f.read_bytes())
        self.assertEqual(suno_capture(self.provider, "job", **self.source, instrumental=True)["reason"],
                         "reference_changed")

    def test_changed_arrangement_is_not_exported_again(self):
        click = self.browser.click

        def move(role, label):
            click(role, label)
            if label == "Full Song":
                self.browser.data["names"].reverse()

        self.browser.click = move
        result = suno_capture(self.provider, "changed", **self.source)
        self.assertEqual(result["reason"], "version_mismatch")
        self.browser.data["names"].reverse()
        result = suno_capture(self.provider, "changed", **self.source)
        self.assertEqual(result.get("reason"), "version_mismatch")
        self.assertEqual(len(self.browser.actions), 2)
        self.assertFalse(list(self.root.glob("reference-*.json")))

    def test_lost_browser_response_resumes_by_notification(self):
        click = self.browser.click

        def lost(role, label):
            click(role, label)
            if label == "Full Song":
                raise TimeoutError

        self.browser.click = lost
        args = (self.provider, self.browser, "lost", self.source["version"], self.source["roles"])
        with self.assertRaises(TimeoutError):
            export(*args)
        clip, parts, _, _ = export(*args)
        self.assertEqual(clip["id"], self.browser.song)
        self.assertEqual([p["role"] for p in parts], ["midi", "voice", "tonal"])
        self.assertEqual(len(self.browser.actions), 4)

    def test_refusal_never_authorizes_a_second_request(self):
        self.behavior["audio_download"] = lambda args: {"status": "requires_credit"}
        for _ in range(2):
            with self.assertRaisesRegex(Unavailable, "requires_credit"):
                self.provider.wav("main")
        self.assertEqual(sum(name == "audio_download" for name, _ in self.calls), 1)

    def test_expired_url_and_processing(self):
        url = "https://example.org/current"
        self.urls[url] = wave(waveform())
        replies = iter([dict(status="processing"), dict(status="ok", format="wav",
                        url="https://example.org/stale", expires_at=999),
                        dict(status="ok", format="wav", url=url, expires_at=5000)])
        self.behavior["audio_download"] = lambda args: next(replies)
        self.assertEqual(self.provider.wav("main")["frames"], 48000)
        self.assertEqual(self.clock, 1001)

    def test_zip_crc_paths_links_size_and_clock(self):
        file = self.root / "archive.zip"
        audio = wave(waveform())
        other = wave(waveform(), 44100)
        link = zipfile.ZipInfo("0 A.wav")
        link.external_attr = (stat.S_IFLNK | 0o700) << 16
        for entry in ("../0 A.wav", "0 A.wav/../x", link):
            file.write_bytes(archive([(entry, audio)]))
            with self.assertRaises(Unavailable):
                unpack_lanes(file, self.root, ["A"])
        file.write_bytes(archive([("0 A.wav", audio), ("1 B.wav", other)]))
        with self.assertRaisesRegex(Unavailable, "version_mismatch"):
            unpack_lanes(file, self.root, ["A", "B"])
        data = bytearray(archive([("0 A.wav", audio)]))
        data[data.index(b"RIFF")+105] ^= 1
        file.write_bytes(data)
        with self.assertRaisesRegex(Unavailable, "invalid_archive"):
            unpack_lanes(file, self.root, ["A"])
        with self.assertRaises(Unavailable):
            unpack_lanes(file, self.root, ["A"], limit=100)

    def test_midi_track_counts_and_velocity_zero(self):
        path = self.root / "score.mid"
        path.write_bytes(midi())
        self.assertEqual(midi_observation(path, [1])["ppq"], 480)
        with self.assertRaisesRegex(Unavailable, "midi_mismatch"):
            midi_observation(path, [2])
        path.write_bytes(b"MThd")
        with self.assertRaises(Unavailable):
            midi_observation(path, [1])

    def test_expired_ambiguous_split_cannot_charge_again(self):
        clip, digest = self.split_inputs()

        def lost(args):
            self.assertTrue(list(self.root.glob("stems-*.json")))
            raise TimeoutError("private request")

        self.behavior["audio_stems_create"] = lost
        with self.assertRaisesRegex(Unavailable, "response_lost"):
            self.provider.split(clip, digest, "two")
        self.clock += 86401
        with self.assertRaisesRegex(Unavailable, "creation_unresolved"):
            self.provider.recover_split(clip, digest, "two")
        with self.assertRaisesRegex(Unavailable, "creation_unresolved"):
            self.provider.split(clip, digest, "two")
        self.assertEqual(sum(name == "audio_stems_create" for name, _ in self.calls), 1)

    def test_recover_recorded_group_by_lookup_even_if_primary_state_is_lost(self):
        clip, digest = self.split_inputs()
        requests, polls = [], []

        def create(args):
            intent = json.loads(next(self.root.glob("stems-*.json")).read_bytes())
            self.assertEqual(intent["key"], args["idempotency_key"])
            requests.append(args["idempotency_key"])
            return dict(id="group")

        def retrieve(args):
            self.assertEqual(args, {"id": "mix", "group_id": "group"})
            polls.append(args)
            if len(polls) == 1:
                raise TimeoutError()
            if len(polls) == 2:
                return dict(status="pending")
            return dict(id="group", source_audio_id="mix", mode="two", status="partial",
                        stems=[dict(name=p, take=t, audio_id=f"{p}-{t}",
                                    status="failed" if (p, t) == ("vocals", 2) else "complete")
                               for p in PARTS["two"] for t in (1, 2)])

        self.behavior.update(audio_stems_create=create, audio_stems_retrieve=retrieve)
        with self.assertRaisesRegex(Unavailable, "response_lost"):
            self.provider.split(clip, digest, "two")
        next(self.root.glob("stems-*.json")).write_text("{}")
        entries = self.provider.split(clip, digest, "two")
        self.assertEqual(len(entries), 3)
        self.assertEqual(entries, self.provider.split(clip, digest, "two"))
        self.assertEqual((len(requests), len(set(requests)), len(polls)), (1, 1, 3))
        child = self.provider.clip("instrumental-1")
        self.assertTrue(child["stem"])
        with self.assertRaisesRegex(Unavailable, "split_unavailable"):
            self.provider.split(child, "other", "two")
        for unknown in (self.provider.clip("unidentified"), dict(clip, seconds=961)):
            with self.assertRaisesRegex(Unavailable, "split_unavailable"):
                self.provider.split(unknown, "epoch", "twelve")

    def stem_ledger(self, media, names):
        rows = [dict(id=name, mode="twelve", part="bass", source="mix", take=i,
                     source_sha="epoch", group="group") for i, name in enumerate(names, 1)]
        with self.provider.transaction("stems", dict(id="mix", mode="twelve")) as (state, commit):
            state.update(source="mix", source_sha="epoch", mode="twelve", status="partial",
                         group="group", entries=rows)
            commit()
        for row in rows:
            with self.provider.transaction("audio_download", dict(id=row["id"], format="wav")) as (state, commit):
                state.update(source=row["id"], asset=media)
                commit()
        return [dict(row, media=media) for row in rows]

    def test_unbound_or_relabelled_input_cannot_start_midi(self):
        part, = self.stem_ledger(self.asset(waveform()), ["bass-1"])
        for changed in (dict(id="unrelated"), dict(take=2), dict(group="b"), dict(part="guitar"),
                        dict(source_sha="another"), dict(media=self.asset(waveform(62)))):
            with self.assertRaisesRegex(Unavailable, "ineligible_midi"):
                self.provider.midi(dict(part, **changed))
        self.assertEqual(self.calls, [])

    def test_one_usable_id_polls_once_and_reuses_the_same_file(self):
        url = "https://example.org/observation"
        self.urls[url] = midi()
        usable, = self.stem_ledger(self.asset(waveform()), ["bass-1"])
        results = iter([dict(status="processing"), dict(status="ok", url=url,
                        instruments=[dict(note_count=1)])])
        self.behavior["audio_midi"] = lambda args: next(results)
        first = self.provider.midi(usable)
        self.assertEqual(first["counts"], [1])
        self.assertEqual(first, self.provider.midi(usable))
        self.assertEqual([args for name, args in self.calls if name == "audio_midi"],
                         [{"id": "bass-1"}] * 2)
        for wrong in (dict(usable, part="vocals"), dict(usable, mode="two"),
                      dict(usable, media={"silent": True})):
            with self.assertRaisesRegex(Unavailable, "ineligible_midi"):
                self.provider.midi(wrong)

    def test_partial_takes_are_never_layered_and_class_is_frozen(self):
        empty = self.asset(waveform()*0)
        bass = self.asset(waveform(48))
        guitar = self.asset(waveform(64))
        voice = self.asset(waveform(76))
        master = self.asset(waveform(48) + waveform(64))
        full = self.asset(waveform(48) + waveform(64) + waveform(76))

        def part(name, take, media):
            return dict(id=f"{name}-{take}", take=take, part=name, role="tonal", media=media,
                        epoch="e", source_sha=full["sha256"], group="group")

        banks = {"bass": bass, "guitar": guitar, "vocals": voice}
        entries = [part(name, t, banks.get(name, empty)) for name in PARTS["twelve"]
                   for t in (1, 2) if (name, t) not in (("guitar", 1), ("bass", 2))]
        pair = [part("instrumental", 1, master)]
        result = mix_options(self.root, full, "e", entries, pair, [0, 48000])
        self.assertEqual(result["reference_class"], "matched_separation")
        active = [p for p in result["parts"] if not p["media"]["silent"]]
        self.assertEqual({(x["part"], x["take"]) for x in active}, {("bass", 1), ("guitar", 2)})
        self.assertEqual(len(active), 2)
        with self.assertRaisesRegex(Unavailable, "duplicate_source"):
            mix_options(self.root, full, "e", entries + [entries[0]], pair, [0, 48000])
        with self.assertRaisesRegex(Unavailable, "version_mismatch"):
            mix_options(self.root, full, "old", entries, pair, [0, 48000])
        with self.assertRaisesRegex(Unavailable, "reference_unresolved"):
            mix_options(self.root, full, "e", [e for e in entries if e["part"] != "guitar"],
                        pair, [0, 48000])
        with self.assertRaisesRegex(Unavailable, "artifact_changed"):
            freeze(self.provider, "locked", dict(result, reference_class="matched_original"))

    def test_voice_copy_and_truncated_audio_are_not_valid_parts(self):
        vocal = self.asset(waveform())
        inverted = self.asset(-waveform()*.2)
        with self.assertRaisesRegex(Unavailable, "reference_unresolved"):
            reject_voice_copy(self.root, [{"media": vocal}], [{"media": inverted}])
        damaged = self.root / "damaged.wav"
        damaged.write_bytes(wave(waveform())[:-8])
        with self.assertRaisesRegex(Unavailable, "invalid_wav"):
            inspect_wav(damaged)

    def test_midi_alias_cannot_request_another_transcription(self):
        source = self.asset(waveform(45))
        row, alias = self.stem_ledger(source, ["a", "alias"])
        self.behavior["audio_midi"] = lambda args: {"status": "failed"}
        for _ in range(2):
            with self.assertRaisesRegex(Unavailable, "failed"):
                self.provider.midi(row)
        with self.assertRaisesRegex(Unavailable, "duplicate_source"):
            self.provider.midi(alias)
        self.assertEqual(sum(name == "audio_midi" for name, _ in self.calls), 1)

    def test_changed_export_audio_fails_even_if_the_snapshot_is_constant(self):
        def wrong(args):
            url = "https://example.org/shifted"
            self.urls[url] = wave(np.roll(waveform(), 4320, axis=0))
            return dict(status="ok", format="wav", url=url)
        self.behavior["audio_download"] = wrong
        result = suno_capture(self.provider, "wrong", **self.source)
        self.assertEqual(result["reason"], "version_mismatch")
        self.assertFalse(list(self.root.glob("reference-*.json")))

    def test_silent_replacement_and_lost_wav_do_not_imply_a_master(self):
        self.behavior["audio_download"] = lambda args: {"status": "requires_credit"}
        self.behavior["audio_retrieve"] = lambda args: dict(
            id=args["id"], status="complete", metadata=dict(type="generate", model="test", duration=1))
        missing = suno_capture(self.provider, "mix", clip_id="mix")
        self.assertEqual(missing["reason"], "requires_credit")
        self.assertFalse(any(n == "audio_stems_create" for n, _ in self.calls))
        lane_sum = suno_capture(self.provider, "studio", **self.source)
        self.assertEqual(lane_sum["manifest"]["reference_class"], "matched_stem_sum")
        self.assertIsNone(lane_sum["manifest"]["full"])

    def test_quiet_late_activity_survives_and_invalid_samples_fail(self):
        samples = np.zeros((96000, 2))
        samples[-2, 1] = .0015
        self.assertFalse(self.asset(samples)["silent"])
        for position in (0, -2):
            with self.subTest(position=position):
                spike = np.zeros_like(samples)
                spike[position, 1] = .0015
                event = observe(self.root, dict(media=self.asset(spike), role="noise"))
                frame = position % len(spike)
                self.assertTrue(any(a <= frame < b for a, b in event["spans"]))
                self.assertTrue(any(abs(t - frame) < 240 for t in event["attacks"]))
        voice = waveform(70, frames=len(samples))
        self.browser.zipped.write_bytes(archive([("0 Notes.wav", wave(samples)),
                                               ("1 Vocal Cuts.wav", wave(voice)),
                                               ("2 Empty.wav", wave(samples * 0))]))
        self.behavior["audio_retrieve"] = lambda a: dict(id=a["id"], status="complete", metadata=dict(duration=2))
        url = "https://example.org/boundary"
        self.urls[url] = wave(samples + voice)
        self.behavior["audio_download"] = lambda args: dict(status="ok", format="wav", url=url)
        result = suno_capture(self.provider, "late-attack", **self.source)
        self.assertEqual(result.get("status"), "ok", result.get("reason"))
        self.assertIn("observation", result["manifest"]["parts"][0])
        samples[0, 0] = np.nan
        with self.assertRaisesRegex(Unavailable, "nonfinite_audio"):
            self.asset(samples)

    def test_corrupt_observation_invalidates_cached_manifest(self):
        result = suno_capture(self.provider, "job", **self.source)
        self.assertEqual(result["status"], "ok")
        next(self.root.glob("observation-*.json")).write_text("{}")
        self.assertEqual(suno_capture(self.provider, "job", **self.source)["reason"], "artifact_changed")
        self.assertEqual(len(self.browser.actions), 4)

    def test_unclipped_float_sum_retains_over_unity_samples(self):
        from .suno_capture.reference import studio_mix
        strong = waveform() * 5
        parts = [{"part": str(i), "media": self.asset(audio), "epoch": "v", "role": role}
                 for i, (audio, role) in enumerate([(strong, "tonal"), (strong * .8, "tonal"),
                                                    (waveform(74), "voice")])]
        plan = studio_mix(self.root, None, parts, "v", [0, 48000])
        self.assertEqual(plan["reference_class"], "matched_stem_sum")
        self.assertTrue(plan["audit"]["over_unity"])
        actual, rate = sf.read(self.root / plan["mix"]["file"])
        self.assertEqual(rate, 48000)
        np.testing.assert_allclose(actual, strong * 1.8, atol=2e-7)

    def test_master_duration_hint_cannot_replace_the_wav_clock(self):
        full = self.asset(waveform())
        with self.assertRaisesRegex(Unavailable, "version_mismatch"):
            mix_options(self.root, full, "e", [
                dict(id="a", source_sha=full["sha256"], epoch="e", part="guitar", take=1,
                     group="g", media=self.asset(waveform(frames=49920)))], [], [0, 48000], full)

    def prepare_finished_mix(self):
        # One missing part on each take. Only one whole version of each
        # instrument can reach transcription, including on a cold restart.
        bass, guitar, vocal = (waveform(key) for key in (48, 60, 76))
        banks = dict(bass=bass, guitar=guitar, vocals=vocal,
                     instrumental=bass + guitar, mix=bass + guitar + vocal)
        self.behavior["audio_retrieve"] = lambda args: dict(
            status="complete", id=args["id"], metadata=dict(type="generate", duration=1, model="test"))
        self.behavior["audio_stems_create"] = lambda args: dict(id="group-" + args["mode"])

        def split(args):
            mode = args["group_id"].split("-")[1]
            rows = []
            for t in (1, 2):
                for name in PARTS[mode]:
                    missing = (name, t) in (("bass", 2), ("guitar", 1))
                    rows.append(dict(name=name, take=t, audio_id=f"{name}-{t}-{mode}",
                                     status="error" if missing else "complete"))
            return dict(id=args["group_id"], source_audio_id="mix", mode=mode, stems=rows,
                        status="partial" if mode == "twelve" else "complete")

        def download(args):
            name = args["id"].split("-")[0]
            url = "https://example.org/assets/" + args["id"]
            self.urls[url] = wave(banks.get(name, bass * 0))
            return dict(status="ok", format="wav", url=url)

        def transcribe(args):
            if args["id"] == "guitar-2-twelve":
                return dict(status="failed")
            url = "https://example.org/observation"
            self.urls[url] = midi()
            return dict(status="ok", url=url, instruments=[dict(note_count=1)])

        self.behavior.update(audio_stems_retrieve=split, audio_download=download, audio_midi=transcribe)

    def test_finished_mix_preserves_identity_through_missing_transcription(self):
        self.prepare_finished_mix()
        result = suno_capture(self.provider, "job", clip_id="mix")
        self.assertEqual(result["status"], "ok", result.get("reason"))
        plan = result["manifest"]
        self.assertEqual(plan["reference_class"], "matched_separation")
        self.assertEqual(plan["lineage"]["id"], "instrumental-1-two")
        self.assertEqual({p["id"] for p in plan["parts"] if p.get("midi_failure") == "failed"},
                         {"guitar-2-twelve"})
        self.assertEqual([a["id"] for n, a in self.calls if n == "audio_midi"],
                         ["bass-1-twelve", "guitar-2-twelve"])
        self.assertEqual(sum(n == "audio_stems_create" for n, _ in self.calls), 2)
        report = verify(self.root / ("reference-" + identity("job") + ".json"))
        self.assertEqual((report["local_observations"], report["provider_notes"]), (2, 1))
        restart = Provider(self.root, self.fail, self.fail)
        self.assertEqual(result, suno_capture(restart, "job", clip_id="mix"))

    def test_reject_bad_or_unbound_request_before_spending(self):
        for args in (dict(clip_id="mix", browser=self.browser),
                     dict(clip_id="mix", roles=["drums"]),
                     dict(clip_id="mix", version="studio"),
                     dict(clip_id="mix", instruments={"vocals": {"harmonics": [1]}}),
                     dict(clip_id="mix", instruments={"bass": {"instrument": "bass", "harmonics": [-1]}})):
            result = suno_capture(self.provider, "bad", **args)
            self.assertEqual(result["status"], "unavailable")
            self.assertEqual(self.calls, [])


    def test_reuse_checks_the_cached_archive_and_pending_source(self):
        result = suno_capture(self.provider, "studio", **self.source)
        archive_hash = result["manifest"]["archive"]
        (self.root / (archive_hash + ".zip")).write_bytes(b"changed")
        self.assertEqual(suno_capture(self.provider, "studio", **self.source).get("reason"),
                         "artifact_changed")
        self.behavior["audio_retrieve"] = lambda args: {"status": "quota_exhausted"}
        self.assertEqual(suno_capture(self.provider, "clip", clip_id="first")["reason"],
                         "quota_exhausted")
        count = len(self.calls)
        self.assertEqual(suno_capture(self.provider, "clip", clip_id="other")["reason"],
                         "reference_changed")
        self.assertEqual(count, len(self.calls))


    def test_identical_pcm_in_changed_container_cannot_charge_twice(self):
        raw = wave(waveform())
        tagged = raw[:4] + (len(raw)+4).to_bytes(4, "little") + raw[8:] + b"JUNK\x04\0\0\0meta"
        files = [inspect_wav(copy_to_cache(BytesIO(data), self.root, 2**21, ".wav"))
                 for data in (raw, tagged)]
        self.assertEqual(files[0]["pcm_sha256"], files[1]["pcm_sha256"])
        self.assertNotEqual(files[0]["sha256"], files[1]["sha256"])
        first, second = self.stem_ledger(files[0], ["first", "second"])
        second["media"] = files[1]
        with self.provider.transaction("audio_download", dict(id="second", format="wav")) as (state, commit):
            state["asset"] = files[1]
            commit()
        self.behavior["audio_midi"] = lambda args: {"status": "failed"}
        with self.assertRaisesRegex(Unavailable, "failed"):
            self.provider.midi(first)
        with self.assertRaisesRegex(Unavailable, "duplicate_source"):
            self.provider.midi(second)
        self.assertEqual(sum(name == "audio_midi" for name, _ in self.calls), 1)
