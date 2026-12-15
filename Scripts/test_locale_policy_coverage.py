import importlib.util
import pathlib
import unittest

spec = importlib.util.spec_from_file_location(
    "locale_coverage", pathlib.Path(__file__).with_name("check-locale-policy-coverage.py"))
guard = importlib.util.module_from_spec(spec)
spec.loader.exec_module(guard)


class PolicyCoverage(unittest.TestCase):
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
            'let found = AXLocalePolicy.controlSurfaceSetupMenuItem.matches(title)',
            'findDescendant(of: group, matching: AXLocalePolicy.moveMenuItem)',
        ):
            with self.subTest(source=source):
                self.assertTrue(guard.source_problems(source, set()))


if __name__ == "__main__":
    unittest.main()
