import contextlib
import io
import json
import unittest
from unittest.mock import patch

import locale_compare as compare


class LocaleComparisonTests(unittest.TestCase):
    def test_strict_export_keeps_outer_spaces_significant(self):
        from livekit import logic_live_ax, recipe_runner
        key = 'allMIDITracksAsMIDIFileMenuItem'
        row = compare.locale_labels.load_json()['labels'][key]
        tree = compare.flatten(json.loads((compare.ROOT/'Fixtures/Locale/de-DE.json').read_text()))
        text, = [n['Title'] for n in tree.values() if (n.get('Title') or '').count('MIDI') == 2]
        for candidate, expected in [(text, True), (' '+text, False)]:
            self.assertEqual(recipe_runner.label_matches(candidate, row), expected)
            self.assertEqual(logic_live_ax.matches(candidate, key), expected)

    def test_only_the_measured_change_is_allowed(self):
        def layout(width, count):
            buttons = [dict(Role='AXButton', c=[]) for _ in range(count)]
            bar = dict(Role='AXToolbar', Description='Control Bar', w=width, c=buttons)
            return compare.flatten(dict(window=dict(Role='AXWindow', w=width, c=[bar]),
                                        menus=dict(Role='AXMenuBar', c=[])))
        wide, narrow = layout(1200, 3), layout(800, 2)
        folds = compare.folding(wide, narrow)
        self.assertEqual(compare.structure(wide, narrow, folds), ([], {'window/0'}))
        self.assertTrue(compare.structure(wide, narrow, {})[0])
        self.assertTrue(compare.structure(wide, layout(800, 1), folds)[0])
        narrow['window/0']['Identifier'] = 'changed'
        self.assertTrue(compare.structure(wide, narrow, folds)[0])
        with self.assertRaises(ValueError):
            compare.folding(narrow, wide)

    def test_duplicate_and_missing_sheet_buttons(self):
        # Inject the accepted strings to isolate candidate selection from the Swift batch.
        def capture(lang):
            return json.loads((compare.ROOT / 'Fixtures/Locale' / (lang+'.json')).read_text())
        english, german = capture('en-US'), capture('de-DE')
        accepted = {'Create', 'Erzeugen'}
        def oracle(queries):
            return {key: accepted if key == 'createButton' else set() for key in queries}
        def problems():
            with patch.object(compare, 'oracle', oracle), contextlib.redirect_stdout(io.StringIO()):
                return [e for e in compare.compare([english, german]) if 'createButton' in e]
        self.assertEqual(problems(), [])
        buttons = german['new_tracks']['c'][0]['c']
        buttons[1]['Title'] = 'Erzeugen'
        self.assertTrue(problems())
        buttons[1]['Title'] = buttons[0]['Title'] = 'unknown'
        self.assertTrue(problems())

    @unittest.skipUnless(any((compare.ROOT/'.build/debug').glob('*.xctest')),
                         'build LocaleReplayTests first')
    def test_historical_labels_on_compiled_product(self):
        files = sorted((compare.ROOT/'Fixtures/Locale').glob('*.json'))
        self.assertEqual(len(files), 10)
        with contextlib.redirect_stdout(io.StringIO()):
            issues = compare.compare([json.loads(p.read_text()) for p in files], history=True)
        for key in ('newTrackSheetDescription', 'createButton', 'cancelButton',
                    'playheadPositionGroupLabel', 'sliderVolumeHint', 'sliderPanHint', 'mixerEQButton'):
            self.assertNotIn('stay live: '+key, issues)
        self.assertFalse(any('allMIDITracksAsMIDIFileMenuItem' in e for e in issues))


if __name__ == '__main__':
    unittest.main()
