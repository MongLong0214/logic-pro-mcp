"""Small, synthetic WAVE files. No project or recording is needed."""
import hashlib
import json
from pathlib import Path
import struct
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

if __package__:
    from . import score_inputs as inputs
else:
    import score_inputs as inputs


def chunk(name, data):
    return name + struct.pack("<I", len(data)) + data + bytes(len(data) % 2)


def audio(frames=101, rate=48000, size=3, channels=2, floating=False, peak=1, extra=b""):
    width = size * channels
    fmt = struct.pack("<HHIIHH", 3 if floating else 1, channels, rate, rate*width, width, size*8)
    value = struct.pack("<f" if size == 4 else "<d", peak) if floating else peak.to_bytes(size, "little")
    samples = bytes(width*(frames-1)) + value + bytes(width-size)
    return chunk(b"RIFF", b"WAVE" + chunk(b"fmt ", fmt) + extra + chunk(b"data", samples))


class Inputs(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.root = Path(folder.name)
        self.mix = self.root / "mix.wav"
        self.bass = self.root / "bass.wav"
        self.mix.write_bytes(audio(size=2))
        self.bass.write_bytes(audio(peak=11))

    def check(self, reason, **args):
        with self.assertRaisesRegex(inputs.InvalidInput, "^" + reason + "$"):
            inputs.validate(self.root, **args)

    def test_roles_clocks_and_digests_are_reproducible_without_changes(self):
        (self.root/"backing_vocals.WAV").write_bytes(audio(size=4, floating=True, peak=.25))
        (self.root/"lead.wav").write_bytes(audio(size=4, peak=12))
        before = {f.name: f.read_bytes() for f in self.root.iterdir()}
        options = dict(exclude_vocals=["lead.wav"])
        report = inputs.validate(self.root, **options)
        self.assertEqual((report["rate"], report["frames"], report["channels"]), (48000, 101, 2))
        self.assertEqual(report["reference_class"], "matched_stem_sum")
        self.assertEqual([part["file"] for part in report["parts"]], ["bass.wav"])
        self.assertEqual({v["file"] for v in report["excluded"]}, {"lead.wav", "backing_vocals.WAV"})
        self.assertEqual(report["mix"]["encoding"], "PCM16")
        self.assertEqual(report["parts"][0]["encoding"], "PCM24")
        self.assertEqual(report["parts"][0]["sha256"], hashlib.sha256(before["bass.wav"]).hexdigest())
        self.assertEqual(before, {f.name: f.read_bytes() for f in self.root.iterdir()})
        self.assertEqual(report, inputs.validate(self.root, expected=report["digest"], **options))
        self.check("input_changed", expected=report["digest"])
        self.bass.write_bytes(audio(peak=22))
        self.check("input_changed", expected=report["digest"], **options)

    def test_declared_instrumental_mix_and_readable_wave_formats(self):
        for size, floating in [(2,False),(3,False),(4,False),(4,True),(8,True)]:
            with self.subTest(size=size, floating=floating):
                self.bass.write_bytes(audio(size=size, floating=floating, peak=.3 if floating else 42,
                                            extra=chunk(b"JUNK", b"abc")))
                report = inputs.validate(self.root, instrumental_mix=True)
                self.assertEqual(report["reference_class"], "matched_original")
                self.assertEqual(report["frames"], 101)
                self.assertEqual(report["parts"][0]["encoding"], ("FLOAT" if floating else "PCM")+str(size*8))

    def test_reject_clock_truncation_silence_and_nonfinite_samples(self):
        for data, reason in [(audio(frames=102), "clock_mismatch"), (audio(rate=44100), "clock_mismatch"),
                             (audio(channels=1), "unsupported_format"), (audio(peak=0), "silent_input"),
                             (audio(size=1), "unsupported_format"), (audio()[:-2], "invalid_wav"),
                             (audio(size=4,floating=True,peak=float("nan")), "invalid_sample"),
                             (audio(size=8,floating=True,peak=float("inf")), "invalid_sample"),
                             (audio(extra=chunk(b"data",bytes(6))), "invalid_wav"),
                             (b"file", "invalid_wav")]:
            with self.subTest(reason=reason):
                self.bass.write_bytes(data)
                self.check(reason)

    def test_vocals_do_not_count_and_role_conflicts_are_invalid(self):
        self.check("invalid_role", exclude_vocals=["mix.wav"])
        self.check("invalid_role", exclude_vocals=["unknown.wav"])
        self.check("invalid_role", exclude_vocals=["bass.wav","bass.wav"])
        self.check("missing_instrument", exclude_vocals=["bass.wav"])
        self.bass.rename(self.root/"vocals.wav")
        self.check("missing_instrument")
        self.bass.write_bytes(audio(peak=12))
        self.mix.unlink()
        self.check("missing_mix")

    def test_duplicated_pcm_and_aliases_are_rejected(self):
        other = self.root/"other.wav"
        other.write_bytes(audio(peak=11, extra=chunk(b"JUNK",b"metadata")))
        self.check("duplicate_input")
        other.unlink()
        other.symlink_to(self.bass)
        self.check("invalid_file")

    def test_mutation_during_read_cannot_become_a_frozen_baseline(self):
        inspect = inputs.inspect_wav
        def change(path, **options):
            result = inspect(path, **options)
            if path == self.mix:
                self.bass.write_bytes(audio(peak=49))
            return result
        with patch.object(inputs, "inspect_wav", side_effect=change):
            self.check("input_changed")

    def test_a_second_full_mix_or_its_samples_cannot_be_an_instrument(self):
        self.bass.write_bytes(audio(size=2, extra=chunk(b"JUNK", b"other header")))
        self.check("duplicate_input")
        self.bass.write_bytes(audio(peak=23))
        (self.root/"full_mix.wav").write_bytes(audio(peak=12))
        self.check("invalid_role")
        self.check("invalid_role", mix="full_mix.wav")

    def test_extensible_pcm_and_corrupt_channel_layout(self):
        extension = struct.pack("<HHII", 22, 24, 3, 1) + bytes.fromhex("00001000800000aa00389b71")
        fmt = struct.pack("<HHIIHH", 65534, 2, 48000, 288000, 6, 24)
        def write(extra):
            raw = b"WAVE" + chunk(b"fmt ", fmt + extra) + chunk(b"data", bytes(605) + b"X")
            self.bass.write_bytes(chunk(b"RIFF",raw))
        write(extension)
        self.assertEqual(inputs.validate(self.root)["parts"][0]["encoding"], "PCM24")
        write(extension[:4] + struct.pack("<I", 12) + extension[8:])
        self.check("unsupported_format")

    def test_excluded_vocals_still_need_the_same_clock(self):
        (self.root/"01 Lead Vocals.wav").write_bytes(audio(frames=100))
        self.check("clock_mismatch")

    def test_folder_replacement_and_restoration_cannot_mix_versions(self):
        inspect = inputs.inspect_wav
        with tempfile.TemporaryDirectory(dir=self.root.parent) as staging:
            alternate, saved = Path(staging)/"B", Path(staging)/"A"
            alternate.mkdir()
            (alternate/self.mix.name).write_bytes(audio(peak=35))
            (alternate/self.bass.name).write_bytes(audio(peak=51))
            def swap(path, **options):
                if path.name != self.bass.name:
                    return inspect(path, **options)
                self.root.rename(saved)
                alternate.rename(self.root)
                try:
                    return inspect(path, **options)
                finally:
                    self.root.rename(alternate)
                    saved.rename(self.root)
            with patch.object(inputs,"inspect_wav",side_effect=swap):
                self.check("input_changed")

    def test_reencoded_timing_mix_is_never_an_instrument(self):
        self.mix.write_bytes(audio(size=4, floating=True, peak=.5))
        for size, floating, value in [(8,True,.5),(2,False,1<<14),(3,False,1<<22),(4,False,1<<30)]:
            with self.subTest(size=size):
                self.bass.write_bytes(audio(size=size, floating=floating, peak=value))
                self.check("duplicate_input")
        self.bass.write_bytes(audio(size=8, floating=True, peak=.5 + 2**-40))
        self.assertEqual(len(inputs.validate(self.root)["parts"]), 1)

    def test_one_file_cannot_have_two_roles_even_for_an_instrumental_master(self):
        import os
        self.bass.unlink()
        os.link(self.mix, self.bass)
        self.check("duplicate_input", instrumental_mix=True)

    def test_recheck_never_follows_a_growing_file(self):
        original = self.mix.stat().st_size
        opened = inputs._open
        reads = []
        visits = 0

        def grow(directory, name):
            nonlocal visits
            stream = opened(directory, name)
            if name == self.mix.name:
                visits += 1
                if visits == 2:
                    read = stream.read

                    def append_then_read(size):
                        with self.mix.open("ab") as writer:
                            writer.write(bytes(32768))
                        data = read(size)
                        reads.append(len(data))
                        self.assertLessEqual(sum(reads), original)
                        return data

                    stream.read = append_then_read
            return stream

        with patch.object(inputs, "_open", side_effect=grow):
            self.check("input_changed")
        self.assertEqual(reads, [original])

    def test_finder_metadata_creation_does_not_change_the_inputs(self):
        report = inputs.validate(self.root)
        inspect = inputs.inspect_wav

        def finder(path, **options):
            result = inspect(path, **options)
            if path == self.mix:
                (self.root / ".DS_Store").write_bytes(b"metadata")
            return result

        with patch.object(inputs, "inspect_wav", side_effect=finder):
            self.assertEqual(inputs.validate(self.root, expected=report["digest"]), report)

    def test_cli_exposes_counts_and_a_digest_without_filenames(self):
        def call():
            return subprocess.run([sys.executable, "-B", "-m", "Scripts.score_inputs", str(self.root)],
                                  capture_output=True, text=True)
        process = call()
        self.assertEqual(process.returncode, 0)
        result = json.loads(process.stdout)
        self.assertEqual(result["digest"], inputs.validate(self.root)["digest"])
        self.assertEqual(result["instruments"], 1)
        self.assertNotIn(self.bass.name, process.stdout)
        self.bass.write_bytes(b"truncated")
        process = call()
        self.assertNotEqual(process.returncode, 0)
        self.assertEqual(json.loads(process.stdout)["reason"], "invalid_wav")
        self.assertNotIn(str(self.root), process.stdout + process.stderr)


if __name__ == "__main__":
    unittest.main()
