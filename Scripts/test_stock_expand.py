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
