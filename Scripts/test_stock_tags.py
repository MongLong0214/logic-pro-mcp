"""Offline checks for source-tag attribution and paired audio embeddings."""

import sqlite3
import sys
import tempfile
import unittest
from pathlib import Path

import numpy as np

sys.path.insert(0, str(Path(__file__).resolve().parent))
from stock_tags import RATE, assign, identify, similarity, windows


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
