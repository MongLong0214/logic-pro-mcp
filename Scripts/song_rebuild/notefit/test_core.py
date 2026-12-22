"""python -m unittest notefit.test_core (PYTHONPATH as run.py)."""
import unittest
class T(unittest.TestCase):
    def test_fx_stem_is_scored_for_effects(self):
        import tempfile
        from pathlib import Path
        from dv11 import stem_path
        with tempfile.TemporaryDirectory() as d:
            d=Path(d);(d/'FX.wav').write_bytes(b'');(d/'Bass.wav').write_bytes(b'')
            self.assertEqual(stem_path(d,'effects'),d/'FX.wav');self.assertEqual(stem_path(d,'bass'),d/'Bass.wav')
            (d/'Effects.wav').write_bytes(b'');self.assertEqual(stem_path(d,'effects'),d/'Effects.wav')
    def test_unchanged_part_is_the_native_render(self):
        from notefit.core import unchanged
        rows=[(0,480,40,80),(480,960,42,90)]
        self.assertTrue(unchanged(rows,list(reversed(rows)),0.))
        self.assertFalse(unchanged(rows,[(0,481,40,80),rows[1]],0.))   # length changed
        self.assertFalse(unchanged(rows,rows,.144))                    # release changed
if __name__=='__main__':unittest.main()
