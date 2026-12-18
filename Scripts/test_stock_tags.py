"""Offline checks for source-tag attribution and paired audio embeddings."""

import json
import sqlite3
import sys
import tempfile
import unittest
from pathlib import Path

import numpy as np

sys.path.insert(0, str(Path(__file__).resolve().parent))
from stock_tags import RATE, assign, identify, similarity, windows


def model_fixture(out):
    models = []
    for name in ('melspec.mlmodelc', 'CLAPAudioModel.mlmodelc'):
        folder = out / name
        (folder / 'weights').mkdir(parents=True)
        (folder / 'weights/data.bin').write_bytes(b'original')
        models.append(dict(name=name, path=str(folder)))
    return models


class TagTests(unittest.TestCase):
    def test_source_only_multi_family_and_untagged_fallback(self):
        with tempfile.TemporaryDirectory() as tmp:
            db = Path(tmp) / 'index.db'
            conn = sqlite3.connect(db)
            conn.executescript("""
            CREATE TABLE ZITEM(Z_PK,ZFILEPATH);
            CREATE TABLE Z_3TAGGINGS(Z_3ITEMS,Z_6TAGGINGS);
            CREATE TABLE ZTAGGING(Z_PK,ZTAG);
            CREATE TABLE ZTAG(Z_PK,ZCATEGORY,ZLABEL);
            CREATE TABLE ZCATEGORY(Z_PK,ZIDENTIFIER);
            INSERT INTO ZITEM VALUES (1,'ADDI_CNT/First.patch');
            INSERT INTO Z_3TAGGINGS VALUES (1,1),(1,2);
            INSERT INTO ZTAGGING VALUES (1,1),(2,2);
            INSERT INTO ZTAG VALUES (1,1,'Bass'),(2,2,'Guitar');
            INSERT INTO ZCATEGORY VALUES (1,'Source'),(2,'Genres');
            """)
            conn.close()
            original = db.read_bytes()
            manifest = {
                'content_index': {'path': str(db)},
                'roots': {'lib': tmp},
                'assets': [
                    {
                        'cls': 'patch',
                        'root': 'lib',
                        'path': str(Path(tmp) / 'First.patch'),
                        'tags': {'Source': ['Synth']},
                    }
                ],
            }
            rows = [{'id': 'lib/First.patch', 'piece': False, 'program': 'a'}]
            items = [
                {'hash': 'a', 'family': 'other', 'piece': False},
                {'hash': 'b', 'family': 'keyboard', 'piece': False},
                {'hash': 'c', 'family': 'drums', 'piece': True},
            ]
            result = assign(manifest, rows, items)
            self.assertEqual(result['families'], {'bass': [0], 'synth': [0], 'keyboard': [1]})
            self.assertEqual(result['fallback'], [1])
            self.assertEqual(original, db.read_bytes())

    def test_joint_winners_fail_identification(self):
        vectors = np.array([[[1.0, 0]], [[1.0, 0]], [[0.0, 1]]])
        self.assertEqual(identify(vectors, vectors), [2, 2, 1])
        self.assertEqual(similarity(vectors, vectors)[0, 2], 0.0)

    def test_preserve_tail_and_pad_only_final_window(self):
        x = windows([np.ones(10 * RATE), np.ones(RATE)])
        self.assertEqual(x.shape, (2, 160000))
        self.assertGreater(float(x[1, 8000]), 0.9)
        self.assertTrue((x[1, 16000:] == 0).all())
        with self.assertRaises(ValueError):
            windows([np.array([np.nan])])


class RankingResumeTests(unittest.TestCase):
    def setUp(self):
        from unittest.mock import patch
        from rank_stock import write

        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.out = out = Path(tmp.name)
        write(out / 'inventory', dict(ml_models=model_fixture(out)))
        write(out / 'catalog.json', dict(patches=[dict(hash='program')]))
        write(out / 'routes.json', [])
        write(out / 'panel.json', [dict(role='bass', frames=1, events=[])])
        for take in ('first', 'second'):
            (out / take).mkdir()
            self.capture(take, b'aaaa')
        (out / 'encoder').write_bytes(b'encoder')
        (out / 'Bass.wav').write_bytes(b'stem')
        args = ['stock_tags', str(out / 'inventory'), str(out), '--encoder', str(out / 'encoder'),
                '--stems', str(out)]
        self.families = {'bass': [0]}
        assignments = dict(families=self.families, routes=[], fallback=[])
        for mock in (patch.object(sys, 'argv', args), patch('stock_tags.assign', return_value=assignments)):
            mock.start()
            self.addCleanup(mock.stop)

    def capture(self, take, pcm):
        from rank_stock import sha
        (self.out / take / '0.pcm').write_bytes(pcm)
        (self.out / take / '0.json').write_text(json.dumps(dict(status='ok', sha=sha(pcm))))

    def test_missing_family_records_empty_result(self):
        from stock_tags import main, read
        self.families.clear()
        main()
        self.assertEqual(read(self.out / 'bass-tagged.json')['rows'], [])

    def test_orphaned_ranking_cannot_acquire_new_input_hashes(self):
        from stock_tags import main, sha
        (self.out / 'bass-tagged.json').write_text(json.dumps(dict(stem=sha(b'stem'))))
        with self.assertRaisesRegex(ValueError, 'missing encoder'):
            main()
        self.assertFalse((self.out / 'encoder.json').exists())

    def test_changed_model_or_valid_capture_cannot_reuse_ranking(self):
        from unittest.mock import patch
        from stock_tags import main, sha
        result = dict(rows=[], stem=sha(b'stem'))
        with patch('stock_tags.compare', return_value=result) as compare:
            main()
            main()
            self.assertEqual(compare.call_count, 1)
            for change in ('weights', 'take'):
                with self.subTest(change=change):
                    weights = self.out / 'CLAPAudioModel.mlmodelc/weights/data.bin'
                    if change == 'weights':
                        weights.write_bytes(b'modified')
                    else:
                        self.capture('second', b'bbbb')
                    try:
                        with self.assertRaisesRegex(ValueError, 'changed input'):
                            main()
                    finally:
                        weights.write_bytes(b'original')
                        self.capture('second', b'aaaa')


class CalibrationTests(unittest.TestCase):
    def test_tagged_bank_uses_aliases_but_excludes_failed_and_silent_takes(self):
        from stock_calibrate import tagged_bank

        families = {'bass': [2, 5, 6, 8]}
        clips = {2: np.ones(20), 5: np.zeros(20), 8: np.ones(20)}
        bank = tagged_bank(families, 'bass', [1, 2, 5, 8], lambda i, take: clips[i])
        self.assertEqual(bank, [2, 8])
        self.assertEqual(tagged_bank(families, 'other', [1, 2], None), [])
        with self.assertRaises(ValueError):
            tagged_bank({'bass': [2, 2]}, 'bass', [2], lambda i, take: clips[i])

    def test_encoder_uses_the_exact_saved_unknowns_and_counts_ties(self):
        from unittest.mock import patch
        from stock_calibrate import bundled_scores, rank

        with tempfile.TemporaryDirectory() as tmp:
            folder = Path(tmp)
            for name, sample in [('bank-2', [1, 0]), ('bank-8', [0, 1]),
                                 ('dry-2', [1, 0]), ('wet-2', [1, 1]), ('changed-2', [0, 1])]:
                np.save(folder / (name + '.npy'), np.array(sample, dtype=float))
            trials = ['dry-2', 'wet-2', 'changed-2']
            with patch('stock_tags.vectors', side_effect=lambda command, clips: np.array(clips)):
                scores = bundled_scores(folder, [2, 8], trials, ['encoder'])
            self.assertEqual([rank(scores[t], 2, 'clap') for t in trials], [1, 2, 2])

    def test_tagged_restart_rejects_changed_family_or_take(self):
        from types import SimpleNamespace
        from stock_calibrate import sha, tagged_inputs

        with tempfile.TemporaryDirectory() as tmp:
            out = Path(tmp)
            args = SimpleNamespace(out=out, library=out/'capture', renderer=out/'render',
                                   encoder=out/'encoder', tag_inventory=out/'tags', fx=out/'fx')
            for path in (args.library, args.renderer, args.encoder, args.fx, out/'panel.json'):
                path.write_bytes(b'fixture')
            args.tag_inventory.write_text(json.dumps(dict(ml_models=model_fixture(out))))
            (out/'catalog.json').write_text(json.dumps(dict(inventory=sha(b'fixture'), renderer=sha(b'fixture'))))
            for take in ('first', 'second'):
                (out/take).mkdir()
                (out/take/'0.json').write_text('{"sha":"initial"}')
            families = out/'families.json'
            families.write_text('{"families":{"bass":[0]}}')
            panel = SimpleNamespace(valid=[0])
            root = out/'identity-tagged'
            self.assertEqual(tagged_inputs(args, panel, root)[0], {'bass': [0]})
            for path in (families, out/'second/0.json', out/'melspec.mlmodelc/weights/data.bin'):
                original = path.read_bytes()
                path.write_text('{"sha":"changed"}')
                with self.assertRaisesRegex(ValueError, 'changed input'):
                    tagged_inputs(args, panel, root)
                path.write_bytes(original)

            (root / 'inputs.json').unlink()
            (root / 'bass').mkdir()
            (root / 'bass/dry-0.npy').write_bytes(b'old query')
            with self.assertRaisesRegex(ValueError, 'missing calibration'):
                tagged_inputs(args, panel, root)
            self.assertFalse((root / 'inputs.json').exists())
