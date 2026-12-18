import unittest
import numpy as np
from Scripts.stock_distance import RATE, paired, residual, decision


class StockDistanceTests(unittest.TestCase):
    def test_alignment_and_level(self):
        x = np.random.default_rng(0).normal(0, .1, RATE*2)
        x[:500] = x[-500:] = 0
        y = np.roll(x, 111)*.5
        z = paired(x, y)
        self.assertEqual(z['lag'], 111)
        self.assertAlmostEqual(z['gain'], 6.0206, places=3)
        self.assertLess(z['d0'], 1.e-6)
        self.assertEqual(z['bands'], 24)

    def test_substitution_and_dropout(self):
        t = np.arange(2*RATE)/RATE
        x = .2*np.sin(440*2*np.pi*t)
        y = .2*np.sin(660*2*np.pi*t)
        self.assertGreater(paired(x, y)['d0'], 1)
        self.assertFalse(paired(x, y)['pass'])
        self.assertFalse(paired(x, x*0)['pass'])
        self.assertLess(residual(x, x), -90)
        self.assertTrue(paired(x, x)['pass'])

    def test_selection(self):
        self.assertIsNone(decision({'d0': (.94, 1)}, 20))
        self.assertIsNone(decision({'d0': (1, 1)}, 19))
        self.assertEqual(decision({'d0': (.95, .8), 'mfcc': (1, .7)}, 20), 'd0')
