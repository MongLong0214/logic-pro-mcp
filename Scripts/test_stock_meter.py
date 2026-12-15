import unittest

import numpy as np

from Scripts import stock_meter as m


class StockMeterTests(unittest.TestCase):
    def setUp(self):
        t = np.arange(m.RATE) / m.RATE
        self.x = np.sin(2*np.pi*440*t)*np.exp(-3*t)
        self.y = np.sin(2*np.pi*880*t)*np.exp(-3*t)

    def test_scale_and_silence(self):
        a = m.describe(self.x, [0, 12000])
        b = m.describe(.07*self.x, [0, 12000])
        for distance in m.compare(a, b):
            self.assertLess(distance, 1e-6)
        self.assertGreater(m.compare(a, m.describe(self.y, [0, 12000]))[0], .01)
        self.assertGreater(m.compare(a, m.describe(self.x[::-1], [0, 12000]))[0], .01)
        self.assertEqual(m.compare(a, m.describe(self.x*0, [0, 12000])), (1., 1.))

    def test_missing_attack_is_penalized(self):
        x = self.x.copy()
        x[:10000] = 0.
        self.assertGreater(m.compare(m.describe(self.x, [0, 12000]), m.describe(x, [0, 12000]))[0], .4)

    def test_uncertainty(self):
        self.assertTrue(m.uncertainty([0, .5, 0, .5], [.3]*4)['tie'])
        d = m.uncertainty([.1]*4, [.3]*4)
        self.assertFalse(d['tie'])
        self.assertEqual(d, m.uncertainty([.1]*4, [.3]*4))
