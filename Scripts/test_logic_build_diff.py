import unittest
from pathlib import Path
from tempfile import TemporaryDirectory
from unittest.mock import patch
import locale_compare

import logic_build_diff as diff
from livekit.recipe_runner import uses_logic13_behavior


def node(role, label='', identifier=None, children=()):
    return dict(Role=role, Title=label, Identifier=identifier, c=list(children))


def snapshot(*items):
    return dict(lang='en-US', menus=node('AXMenuBar', children=items),
                window=node('AXWindow', 'private.logicx - Tracks'))


class LogicBuildDiffTests(unittest.TestCase):
    def test_version(self):
        for version in ('13.0', '13.0.1', '13.1', '14.0'):
            self.assertTrue(uses_logic13_behavior(version))
        for version in ('12.3', None, 'unknown', '13.x', '13..1'):
            self.assertFalse(uses_logic13_behavior(version))

    def test_changed_menu(self):
        old = snapshot(node('AXMenuItem', 'Colors', 'globalMenuItemCall:'),
                       node('AXMenuItem', 'Lost', 'old'))
        new = snapshot(node('AXMenuItem', 'Added', 'new'),
                       node('AXMenuItem', 'Color palette', 'globalMenuItemCall:'))
        diff.redact(old)
        diff.redact(new)
        rows = diff.report(old, new)
        self.assertNotIn('private', str(rows))
        self.assertEqual({r['status'] for r in rows}, {'same', 'changed', 'gone', 'added'})
        self.assertTrue({'moved', 'renamed'} <= set(rows[1]['changes']))
        with patch.object(locale_compare, 'oracle', side_effect=self.oracle):
            controls = diff.control_report(old, new, rows)
        self.assertEqual(controls['colorsWindowMenuItem']['status'], 'changed')
        self.assertEqual(controls['trackColorWindow']['status'], 'unobserved')
        new['lang'] = 'ko-KR'
        with self.assertRaises(ValueError):
            diff.report(old, new)

    def test_new_evidence_preserves_both_hosts(self):
        from Scripts import ui_flows
        data = diff.json.loads(ui_flows.FILE.read_text())
        host = dict(ui_flows.LOGIC, version=ui_flows.LOGIC["version"] + ".1",
                    build=ui_flows.LOGIC["build"] + ".111.1")
        self.assertNotEqual(host, ui_flows.LOGIC)
        sample = dict(logic=host, locale='ko-KR', date='2026-12-27T12:00:00+00:00',
                      control='track_focus', path='AXPress', verified=True, observed=1, before=0, expected=1)
        ui_flows.apply_evidence(data, [sample], host=host)
        self.assertEqual(data['logic'], ui_flows.census_host(ui_flows.LOGIC))
        self.assertEqual(data['evidence_host'], host)
        with self.assertRaises(ValueError):
            ui_flows.apply_evidence(data, [dict(sample, logic=dict(host, build='other'))], host=host)

    def oracle(self, queries):
        self.assertEqual(queries['markerListWindowTitle']['mode'], 'suffix')
        return {key: set(query['texts']) & {'Colors', 'Song - Marker List'}
                if key in ('colorsWindowMenuItem', 'markerListWindowTitle') else set()
                for key, query in queries.items()}

    def test_marker_removed_and_menu_disabled(self):
        old, new = (snapshot(dict(node('AXMenuItem', 'Colors'), Enabled=enabled)) for enabled in (True, False))
        old['marker'] = node('AXWindow', 'Song - Marker List')
        rows = diff.report(old, new)
        with patch.object(locale_compare, 'oracle', side_effect=self.oracle):
            controls = diff.control_report(old, new, rows)
        self.assertEqual(controls['markerListWindowTitle']['status'], 'gone')
        self.assertEqual(controls['colorsWindowMenuItem']['status'], 'changed')

    def test_previous_success_needs_evidence_for_this_build(self):
        from livekit.probe_1921 import pending
        rows = {'cycle': diff.ui.flows()['cycle']}
        current = dict(locale='ko-KR', logic=dict(version='13.1', build='7900'), controls={'cycle': []})
        prior = dict(current, outcomes={'cycle': {'AXPress': True}})
        self.assertIn('AXPress', pending(prior, current, rows)['cycle'])
        prior['evidence'] = [dict(control='cycle', path='AXPress', verified=True, date='2026-12-26',
                                  logic=current['logic'], locale='ko-KR')]
        self.assertNotIn('AXPress', pending(prior, current, rows)['cycle'])
        self.assertIn('AXPress', pending(prior, dict(current, logic=dict(build='7901')), rows)['cycle'])

    def test_comparison_artifacts_keep_dump_glob_clean(self):
        with TemporaryDirectory() as root:
            base = Path(root) / 'base.json'
            dest = Path(root) / 'new' / 'en-US.json'
            dest.parent.mkdir()
            base.write_text(diff.json.dumps(snapshot()))
            dest.write_text(diff.json.dumps(dict(snapshot(), logic=dict(version='13.1', build='7900'))))
            with patch.object(locale_compare, 'oracle', side_effect=self.oracle), patch('builtins.print'), \
                    patch.object(diff, 'tables', return_value=({}, {})):
                diff.compare_files(base, dest, Path(root))
            self.assertEqual(list(dest.parent.glob('*.json')), [dest])
            self.assertTrue((dest.parent / 'comparisons/en-US.diff.json').exists())
            self.assertTrue((dest.parent / 'comparisons/en-US.tables.json').exists())

    def test_tables(self):
        old, new = {'T': {'x': '1', 'y': '2'}}, {'T': {'x': '2', 'z': '1'}}
        self.assertEqual([r['status'] for r in diff.table_changes(old, new, True)],
                         ['changed', 'removed', 'added'])
        self.assertEqual(len(list(diff.table_changes(old, new, False))), 2)


if __name__ == '__main__':
    unittest.main()
