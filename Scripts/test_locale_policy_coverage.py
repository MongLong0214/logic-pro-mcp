import importlib.util
import json
import pathlib
import unittest

spec = importlib.util.spec_from_file_location(
    "locale_coverage", pathlib.Path(__file__).with_name("check-locale-policy-coverage.py"))
guard = importlib.util.module_from_spec(spec)
spec.loader.exec_module(guard)


class PolicyCoverage(unittest.TestCase):
    def test_save_commit_titles_match_each_recorded_panel(self):
        root = pathlib.Path(guard.REPO) / "docs"
        policy = json.loads((root / "locale/ui-labels.json").read_text())
        label = policy["labels"]["saveConfirmationButton"]
        self.assertEqual(label["match"], "exact")
        titles = {label["canonical"], *label["variants"]}
        for locale in policy["supported_locales"]:
            with self.subTest(locale=locale):
                evidence = root / "observations/evidence" / f"2026-12-12-{locale}-navigation.census.jsonl"
                rows = [json.loads(line) for line in evidence.read_text().splitlines()]
                self.assertEqual(rows[0]["host"]["locale"], locale)
                panel, = [r for r in rows if r.get("identifier") == "save-panel"
                          and r["surface"] == "project.lifecycle" and r["role"] == "AXWindow"]
                buttons = [r for r in rows if r.get("role") == "AXButton"
                           and r["path"].startswith(panel["path"] + "/")]
                commit, = [r for r in buttons if r.get("identifier") == "OKButton"]
                self.assertEqual([b for b in buttons if b.get("title") in titles], [commit])
                self.assertEqual(label["coverage"][locale], "measured")

    def test_arrange_content_resolves_without_generic_fallback(self):
        root = pathlib.Path(guard.REPO) / "docs"
        policy = json.loads((root / "locale/ui-labels.json").read_text())
        explicit = policy["labels"]["trackContentExplicit"]
        descriptions = {s.casefold() for s in [explicit["canonical"], *explicit["variants"]]}
        for locale in policy["supported_locales"]:
            with self.subTest(locale=locale):
                evidence = root / "observations/evidence" / f"2026-12-12-{locale}-navigation-free.census.jsonl"
                rows = [json.loads(line) for line in evidence.read_text().splitlines()]
                self.assertEqual(rows[0]["host"]["locale"], locale)
                matches = [r for r in rows if r.get("role") == "AXGroup"
                           and r["surface"] == "arrange.window"
                           and r.get("description", "").casefold() in descriptions]
                self.assertEqual(len(matches), 1)
                self.assertIn("/AXScrollArea/AXGroup[", matches[0]["path"])

    def test_swift_multiline_and_block_comments(self):
        for source in (
            'let value = """\n  Mute\n  """',
            'let value = #"""\n  設定\n  """#',
            '/* note */ let value = "Mute"',
            'let title =\n  "pan"',
            'AXLocalePolicy.moveMenuItem /* reason */ .matches(title)',
            'menuItem(under: /* unknown */ nil, matching: AXLocalePolicy.moveMenuItem)',
            'menuItem(under: (nil), matching: AXLocalePolicy.moveMenuItem)',
        ):
            with self.subTest(source=source):
                self.assertTrue(guard.source_problems(source, {"Mute", "pan"}))
        self.assertEqual(guard.source_problems('/*\n "Mute"\n */', {"Mute"}), [])

    def test_protocol_snapshot_is_one_string(self):
        listing = 'let listingJSON = #"""\n{"name": "Mixer"}\n"""#\n'
        self.assertEqual(guard.source_problems(listing, {"Mixer"}), [])
        self.assertEqual(len(guard.source_problems(listing + 'let title = "Mixer"', {"Mixer"})), 1)

    def test_literal_bypasses(self):
        for text in ('"Mute"', '"設定"', '"Édition"', '"some\u00a0label"', '"\\u{C124}정"'):
            with self.subTest(text=text):
                self.assertTrue(guard.source_problems('let text = ' + text, {"Mute"}))

    def test_short_and_lowercase_titles_are_checked_at_ui_lookups(self):
        for source in ('findButton(title: "OK")', 'if menuTitle == "pan" {', 'let title = "read"'):
            with self.subTest(source=source):
                self.assertTrue(guard.source_problems(source, {"OK", "pan", "read"}))
        self.assertEqual(guard.source_problems('params["pan"]', {"pan"}), [])

    def test_scoped_lookups_and_comments(self):
        source = '''// "Mute"
            let url = "https://example.invalid/"
            menuItem(labelPath: [AXLocalePolicy.navigateMenuBar, AXLocalePolicy.goToMenuItem])
            findDescendant(of: group, role: kAXMenuItemRole, matching: AXLocalePolicy.moveMenuItem)
        '''
        self.assertEqual(guard.source_problems(source, {"Mute"}), [])

    def test_normalized_labels_and_escaped_characters(self):
        for literal in ('" Mute "', '"Cafe\\u{301}"', '"\\u{110000}"'):
            with self.subTest(literal=literal):
                self.assertTrue(guard.source_problems('let text = ' + literal, {"Mute", "Café"}))

    def test_only_the_lookup_own_arguments_can_qualify_it(self):
        for call in (
            'findDescendant(of: root(), matching: AXLocalePolicy.moveMenuItem)',
            'findMenuItem(of: node(role: .button), matching: AXLocalePolicy.goToMenuItem)',
            'menuItem(under: nil, matching: AXLocalePolicy.moveMenuItem)',
            'findMenuItem(note: "role: button", matching: AXLocalePolicy.moveMenuItem)',
            'AXLocalePolicy.goToMenuItem.containsNormalized(title)',
        ):
            with self.subTest(call=call):
                self.assertTrue(guard.source_problems(call, set()))
        scoped = 'findMenuItem(of: root(), role: roleFor(item), matching: AXLocalePolicy.moveMenuItem)'
        self.assertEqual(guard.source_problems(scoped, set()), [])

    def test_unscoped_menu_lookups(self):
        for source in (
            'menuItem(labelPath: [AXLocalePolicy.goToMenuItem])',
            'let found = AXLocalePolicy.moveMenuItem.matches(title)',
            'let found = AXLocalePolicy.moveMenuItem.containsAny(in: title)',
            'menuItemRead(labelPath: [AXLocalePolicy.goToMenuItem].compactMap { $0 })',
            'menuItemRead(labelPath: labels + [AXLocalePolicy.moveMenuItem])',
            'menuItemRead(labelPath: [AXLocalePolicy . moveMenuItem])',
            'AXLocalePolicy.moveMenuItem.labels.contains(title)',
            'let found = AXLocalePolicy.controlSurfaceSetupMenuItem.matches(title)',
            'findDescendant(of: group, matching: AXLocalePolicy.moveMenuItem)',
        ):
            with self.subTest(source=source):
                self.assertTrue(guard.source_problems(source, set()))


if __name__ == "__main__":
    unittest.main()
