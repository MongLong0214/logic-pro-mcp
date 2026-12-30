import unittest
from unittest.mock import patch

import common


class Limits(unittest.TestCase):
    def score(self, median=2, tail=13, count=87, gain=.15, low=.10, first=97, first_tail=7, edge=10):
        def rows(m, t, n, d):
            return {'part': [dict(mean=x, d0=d) for x in [m]*60+[7]*(n-60)+[t]*(100-n)]}
        base = rows(2, first_tail, 90, 100)
        for row in base['part'][first:]:
            row['mean'] = 11
        cand = rows(median, tail, count, 100*(1-gain))
        if count >= 87:
            cand['part'][86]['mean'] = edge
        with patch('common.np.percentile', side_effect=self.percentiles(low)):
            return common.aggregate(base, cand, {'part':list(range(100))}, {'part':[False]*100}, 100)

    @staticmethod
    def percentiles(low):
        real = common.np.percentile
        return lambda a, p: [low, .3] if p[0] == 2.5 else real(a, p)

    def test_edges(self):
        q = self.score()
        self.assertTrue(q['passes'])
        self.assertEqual(q['limits']['share'], .87)
        for key, inside, outside in [('median',1.99,2.01), ('tail',12.99,13.01),
                                     ('edge',9.99,10.01), ('count',88,86), ('gain',.151,.149), ('low',.101,.099)]:
            with self.subTest(key=key):
                self.assertTrue(self.score(**{key:inside})['passes'])
                self.assertFalse(self.score(**{key:outside})['passes'])

    def test_close_first_waives_only_gain_and_lower_bound(self):
        for n, tail, ok in [(98,7,True), (99,6.99,True), (97,7,False), (98,7.01,False)]:
            q = self.score(gain=0, low=0, first=n, first_tail=tail)
            self.assertEqual(q['passes'], ok)
        self.assertFalse(self.score(first=98, median=2.01)['passes'])
        self.assertFalse(self.score(first=98, gain=-.1)['passes'])


class Choice(unittest.TestCase):
    def test_strict_search_only(self):
        import stage_notes
        for before, after, taken in [(3,2,'fitted'), (2,2,'first'), (1,2,'first')]:
            # Access outside search would fail, even during level matching.
            def measured(ref, sound, bars, indices, mix):
                self.assertEqual((ref, bars, list(indices), mix), (['ref'], ['bar'], [0], ['mix']))
                return [dict(d0=sound)], 0
            with patch.object(common, 'rows', measured):
                q = common.search_choice([5], {5:'bar'}, {5:'ref'}, {5:'mix'}, before, after)
            self.assertEqual(q, dict(search=[5], firstD0=before, fittedD0=after, taken=taken))
            for role in ['percussion', 'bass']:
                part = dict(line=dict(role=role, rows=[[1,2,60,30]]), rows=[[1,3,60,31]], program=['new'])
                stage_notes.select(part, q)
                self.assertEqual('program' in part, taken == 'fitted')
                self.assertEqual(part['rows'] is part['line']['rows'], taken == 'first')
        self.assertEqual(common.search_choice([], None, None, None, None, None),
                         dict(search=[], firstD0=0., fittedD0=0., taken='first'))

    def test_seventeenth_voice_stops_quietest(self):
        from types import SimpleNamespace
        from notefit import sampler
        rows = [(i, 100, 40+i, 48 if i == 5 else 90) for i in range(17)]
        stops = sampler.voice_stops(SimpleNamespace(sample=int), rows, [SimpleNamespace(loop=True)],
                                    common.np.zeros((1,128,128)), [100]*17, 5)
        self.assertEqual(stops, [105]*5+[16]+[105]*11)
