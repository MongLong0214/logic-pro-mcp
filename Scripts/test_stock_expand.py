"""Structural controls for the offline channel-strip decoder."""

import struct
import unittest

from Scripts.stock_expand import classify, embedded


def block(kind, data=b''):
    return struct.pack('<4I4s64s', 257 | kind << 24, len(data), 0, 0, b'TBOS', b'zone') + data


class StripTests(unittest.TestCase):
    def test_extracts_complete_dry_program_without_strip_effects(self):
        patch = block(64) + block(65, b'a' * 148) + block(67, b'b' * 600)
        data = b'\x00Sampler\x00MELCPMAS1MASKeyboard.exs\x00' + patch + b'Channel EQ'
        self.assertEqual(classify(data), ('Sampler', patch, 'Keyboard.exs'))

    def test_truncation_or_missing_zone_cannot_load(self):
        self.assertIsNone(embedded(block(0) + block(3)))
        self.assertIsNone(embedded((block(0) + block(1) + block(3, b'123'))[:-1]))

    def test_synth_label_is_not_a_sampler_reference(self):
        for name in ('Alchemy', 'Retro Synth', 'ES2', 'Q-Sampler'):
            self.assertEqual(classify(b'\0' + name.encode() + b'\0'), (name, None, None))


class ReferenceTests(unittest.TestCase):
    def test_each_render_uses_a_disposable_program_even_on_timeout(self):
        import subprocess
        import sys
        import tempfile
        from pathlib import Path
        from unittest.mock import patch

        sys.path.insert(0, str(Path(__file__).resolve().parent))
        from rank_stock import launch

        with tempfile.TemporaryDirectory() as tmp:
            folder = Path(tmp)
            original = folder / 'Factory Instrument.exs'
            original.write_bytes(b'factory')
            plan = folder / 'panel.json'
            plan.write_text('[]')
            attempts = []

            def rewrite(argv, **kwargs):
                program = Path(argv[1])
                self.assertEqual(program.name, original.name)
                self.assertEqual(program.read_bytes(), b'factory')
                attempts.append(program)
                program.write_bytes(b'updated references')
                if len(attempts) == 1:
                    raise subprocess.TimeoutExpired(argv, 35)
                return subprocess.CompletedProcess(argv, 0, struct.pack('<f', 0.5))

            with patch('rank_stock.subprocess.run', rewrite):
                self.assertEqual(launch('renderer', str(original), plan, 1)[:2], (None, 'timeout'))
                self.assertEqual(original.read_bytes(), b'factory')
                self.assertFalse(attempts[0].exists())
                self.assertEqual(launch('renderer', original, plan, 1)[:2], (struct.pack('<f', 0.5), 'ok'))
                self.assertEqual(original.read_bytes(), b'factory')
                self.assertFalse(attempts[1].exists())

    def test_short_aliases_preserve_zones_and_refuse_unindexed_samples(self):
        import sys
        import tempfile
        from pathlib import Path

        sys.path.insert(0, str(Path(__file__).resolve().parent))
        from Scripts.stock_expand import field, short_program
        from stock_bulk import SampleIndex

        with tempfile.TemporaryDirectory() as tmp:
            folder = Path(tmp).resolve()
            root = folder / 'factory'
            root.mkdir()
            index = SampleIndex({'roots': {'lib': str(root)}})
            source = root / ('Long sample name ' * 3 + '.aif')
            source.write_bytes(b'original')
            zones = block(0) + block(1, b'x' * 148)
            sample = bytes(80) + field(str(root), 256) + field(source.name, 256)
            data = zones + block(3, sample) * 2
            out = short_program(data, index, folder)
            raw = out.read_bytes()
            self.assertEqual(raw[: len(zones)], zones)
            for pos in [len(zones), len(zones) + 676]:
                name = raw[pos + 20 : pos + 84].rstrip(b'\0').decode()
                self.assertLess(len(name), 32)
                self.assertEqual(raw[pos + 420 : pos + 676], field(name, 256))
                self.assertTrue((folder / name).samefile(source))
                self.assertEqual(raw[pos + 84 : pos + 164], data[pos + 84 : pos + 164])
            self.assertEqual(source.read_bytes(), b'original')
            outside = folder / 'outside.aif'
            outside.write_bytes(b'outside')
            source.unlink()
            source.symlink_to(outside)
            self.assertIsNone(short_program(data, index, folder))

    def test_capture_resume_and_validation_use_the_same_short_references(self):
        import sys
        import tempfile
        from pathlib import Path
        from types import SimpleNamespace
        from unittest.mock import patch

        sys.path.insert(0, str(Path(__file__).resolve().parent))
        from Scripts.stock_expand import field
        from stock_bulk import SampleIndex, capture, read, sha
        from stock_trials import render

        with tempfile.TemporaryDirectory() as tmp:
            out = Path(tmp).resolve()
            root = out / 'factory'
            root.mkdir()
            sample = root / 'sample.aif'
            sample.write_bytes(b'sample')
            data = block(3, bytes(80) + field(str(root), 256) + field(sample.name, 256))
            instrument = root / 'Instrument.exs'
            instrument.write_bytes(data)
            item = dict(path=str(instrument), hash=sha(data), pcm=True, piece=False)
            args = SimpleNamespace(out=out, renderer='renderer', workers=1)
            trials = [dict(role='bass', frames=1)]
            index = SampleIndex({'roots': {'lib': str(root)}})
            names = []

            def launch(renderer, path, plan, size):
                name = path.read_bytes()[20:84].rstrip(b'\0').decode()
                names.append(name)
                if name == 'zone':
                    return None, 'load_or_render_1', 1
                self.assertTrue((path.parent / name).samefile(sample))
                return struct.pack('<f', 0.5), 'ok', 2

            with patch('stock_bulk.launch', launch), patch('stock_trials.launch', launch), patch(
                'stock_bulk.shutil.disk_usage', return_value=SimpleNamespace(free=10**10)
            ):
                capture(args, [item], index, trials)
                self.assertEqual(read(out / 'first/0.json')['seconds'], 3)
                for ext in ('json', 'pcm'):
                    (out / f'second/0.{ext}').unlink()
                capture(args, [item], index, trials)
                self.assertTrue(read(out / 'second/0.json')['shortNames'])
                self.assertEqual(render(args, item, trials, index)[0].tolist(), [0.5])
            self.assertEqual(names, ['zone', 's0.aif', 's0.aif', 's0.aif', 'zone', 's0.aif'])
            self.assertEqual(instrument.read_bytes(), data)

    def test_preserves_zone_bytes_and_rejects_frame_change(self):
        import tempfile
        import wave
        from pathlib import Path

        from Scripts.stock_expand import pcm_reference, sample_records

        zones = block(0) + block(1, b'X' * 148)
        sample = bytearray(600)
        struct.pack_into('<4I', sample, 4, 512, 44100, 16, 1)
        raw = bytearray(zones + block(3, sample))
        self.assertEqual(sample_records(raw), [len(zones)])
        self.assertEqual(sample_records(raw[:-1]), [])
        with tempfile.TemporaryDirectory() as tmp:
            wav = Path(tmp) / 'probe.wav'
            with wave.open(str(wav), 'wb') as f:
                f.setparams((1, 2, 44100, 512, 'NONE', ''))
                f.writeframes(bytes(1024))
            pcm_reference(raw, len(zones), wav)
            self.assertEqual(raw[: len(zones)], zones)
            self.assertEqual(raw[len(zones) + 112 : len(zones) + 116], b'EVAW')
            self.assertEqual(struct.unpack_from('<I', raw, len(zones) + 84)[0], 44)
            import soundfile as sf

            with sf.SoundFile(wav, 'w', 44100, 1, format='WAVEX', subtype='PCM_16') as stream:
                stream.buffer_write(bytes(1024), dtype='int16')
            pcm_reference(raw, len(zones), wav)
            offset = struct.unpack_from('<I', raw, len(zones) + 84)[0]
            self.assertEqual(wav.read_bytes()[offset - 8 : offset - 4], b'data')
            struct.pack_into('<I', raw, len(zones) + 88, 513)
            with self.assertRaises(ValueError):
                pcm_reference(raw, len(zones), wav)


class ManifestTests(unittest.TestCase):
    def test_skip_user_paths_and_share_a_referenced_program(self):
        import sys
        import tempfile
        from pathlib import Path

        sys.path.insert(0, str(Path(__file__).resolve().parent))
        from stock_bulk import candidates, counts, sample_index

        with tempfile.TemporaryDirectory() as tmp:
            out = Path(tmp)
            root = out / 'factory'
            root.mkdir()
            exs = root / 'Bass.exs'
            exs.write_bytes(block(0) + block(1) + block(3))
            strip = root / 'Bass.cst'
            strip.write_bytes(b'MELCPMAS1MASBass.exs\0')
            outside = out / 'Other.exs'
            outside.write_bytes(b'outside')
            manifest = {
                'roots': {'lib': str(root), 'user': tmp},
                'assets': [
                    {'root': r, 'cls': k, 'path': str(p)}
                    for r, k, p in [
                        ('lib', 'exs', exs),
                        ('lib', 'cst', strip),
                        ('user', 'exs', outside),
                        ('lib', 'exs', outside),
                    ]
                ],
            }
            bank, ledger = candidates(manifest, out)
            self.assertEqual(len(bank), 1)
            self.assertEqual(len(ledger), 2)
            self.assertEqual(ledger[1]['program'], bank[0]['hash'])
            self.assertEqual(counts(bank, ledger)['bass']['dryPrograms'], 1)
            alias = root / 'outside.wav'
            alias.symlink_to(outside)
            self.assertEqual(list(sample_index(manifest).references(alias)), [])

    def test_ambiguous_basename_stays_unresolved(self):
        import sys
        import tempfile
        from pathlib import Path

        sys.path.insert(0, str(Path(__file__).resolve().parent))
        from stock_bulk import candidates

        with tempfile.TemporaryDirectory() as tmp:
            out = Path(tmp)
            assets = []
            for name in ('One', 'Two'):
                path = out / name / 'Bass.exs'
                path.parent.mkdir()
                path.write_bytes(name.encode())
                assets.append({'root': 'lib', 'cls': 'exs', 'path': str(path)})
            fx = out / 'Bass.cst'
            fx.write_bytes(b'MELCPMAS1MASBass.exs\0')
            assets.append({'root': 'lib', 'cls': 'cst', 'path': str(fx)})
            bank, ledger = candidates({'roots': {'lib': tmp}, 'assets': assets}, out)
            self.assertEqual(len(bank), 2)
            self.assertEqual(ledger[-1]['reason'], 'ambiguous or missing program')
            self.assertNotIn('program', ledger[-1])
