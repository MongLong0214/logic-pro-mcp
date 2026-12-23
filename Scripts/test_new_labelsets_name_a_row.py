#!/usr/bin/env python3
"""Drive `check-new-labelsets-name-a-row.py` with the defects it names, and with what it allows.

Every case here INJECTS the fault and shows the guard failing on it. A guard exercised only on a
clean tree reports clean for two reasons that look identical -- it works, or it sees nothing -- and
the second is how a check with a broken extractor passes everything.

The absence proof is driven against a STUB corpus rather than the real one. `prove_absent` takes
its `canon` as an argument precisely so this is possible: the interesting cases are "the waiver is
false" and "the corpus is empty", and neither should need Logic installed to test.
"""
import contextlib
import importlib.util
import io
import os
import tempfile
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.dirname(HERE)


def _load(name, filename):
    spec = importlib.util.spec_from_file_location(name, os.path.join(HERE, filename))
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


guard = _load("new_labelsets_guard", "check-new-labelsets-name-a-row.py")
canon_for_stub = _load("canon_for_labelset_stub", "logic_canon.py")


def policy(*declarations):
    return "enum AXLocalePolicy {\n" + "\n".join(declarations) + "\n}\n"


def labelset(name, canonical, derived=None):
    body = [f'    static let {name} = LabelSet(',
            f'        canonical: "{canonical}",',
            f'        variants: [],',
            f'        rationale: "x"']
    if derived:
        body[-1] += ","
        body.append(f'        derivedFrom: "{derived}"')
    body.append("    )")
    return "\n".join(body)


ROW = ("logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2F"
       "Resources%2FLocalizable.strings/en/Cycle#value")


class CanonError(Exception):
    pass


class StubCanon:
    """A corpus that holds exactly the strings it is given, in every source it is given."""

    CanonError = CanonError
    normalize = staticmethod(canon_for_stub.normalize)

    def __init__(self, present=(), sources=("strings",), raises=None):
        self.present = {self.normalize(text) for text in present}
        self.sources = tuple(sources)
        self.raises = raises

    def load_manifest(self):
        return {"sources": {name: {"locales": ["en", "ko"]} for name in self.sources}}

    def is_absent(self, source, locale, text):
        if self.raises:
            raise CanonError(self.raises)
        return self.normalize(text) not in self.present

    # The guard asks `presence` since #992. This corpus compares strings, so nothing it holds is
    # a collision and nothing is unconfirmed; `test_canon_presence.py` drives the third answer.
    SHIPS, ABSENT, UNCONFIRMED = "ships", "absent", "unconfirmed"

    def presence(self, source, locale, text):
        return self.ABSENT if self.is_absent(source, locale, text) else self.SHIPS


class GuardRun(unittest.TestCase):
    def run_guard(self, before, now, waivers=None, canon=None, env=None):
        """Run `main()` against injected sources, returning (exit code, stderr)."""
        root = tempfile.mkdtemp()
        policy_path = os.path.join(root, "AXLocalePolicy.swift")
        with open(policy_path, "w", encoding="utf-8") as handle:
            handle.write(now)
        waiver_path = os.path.join(root, "waivers.json")
        if waivers is not None:
            import json
            with open(waiver_path, "w", encoding="utf-8") as handle:
                json.dump({"labelsets": waivers}, handle)

        saved = {k: getattr(guard, k) for k in ("REPO", "POLICY", "WAIVERS")}
        derived = _load("derived_for_stub", "check-labelsets-are-derived.py")
        if canon is not None:
            derived._canon = lambda: canon
        saved_load = guard._load
        guard._load = lambda name, filename: (
            derived if filename == "check-labelsets-are-derived.py" else saved_load(name, filename))
        guard.REPO, guard.POLICY, guard.WAIVERS = root, "AXLocalePolicy.swift", waiver_path
        environ = dict(os.environ)
        os.environ.pop("CI", None)
        if before is not None:
            os.environ[guard.BASE_SEAM] = before
        else:
            os.environ.pop(guard.BASE_SEAM, None)
        os.environ.update(env or {})
        err = io.StringIO()
        try:
            with contextlib.redirect_stderr(err), contextlib.redirect_stdout(io.StringIO()):
                code = guard.main()
        finally:
            for key, value in saved.items():
                setattr(guard, key, value)
            guard._load = saved_load
            os.environ.clear()
            os.environ.update(environ)
        return code, err.getvalue()


class TheGuardCatchesWhatItNames(GuardRun):
    def test_a_new_labelset_with_no_row_and_no_waiver_is_refused(self):
        code, err = self.run_guard(policy(), policy(labelset("added", "Widget")))
        self.assertEqual(code, 1)
        self.assertIn("added is NEW and names no row", err)

    def test_a_waiver_whose_canonical_is_in_the_corpus_is_refused(self):
        code, err = self.run_guard(
            policy(), policy(labelset("added", "Cycle")),
            waivers={"added": {"why_no_row": "claimed"}},
            canon=StubCanon(present={"Cycle"}))
        self.assertEqual(code, 1)
        self.assertIn("IS a value in strings/en", err)

    def test_a_waiver_without_a_reason_is_refused(self):
        code, err = self.run_guard(
            policy(), policy(labelset("added", "Widget")),
            waivers={"added": {}}, canon=StubCanon())
        self.assertEqual(code, 1)
        self.assertIn("no `why_no_row`", err)

    def test_a_new_labelset_cannot_be_kept_as_measured(self):
        # `kept_measured` is for sets that predate the rule. Mutation killed: dropping the refusal
        # of that kind in the loop over ADDED sets, which lets a new set skip naming a row.
        code, err = self.run_guard(
            policy(), policy(labelset("added", "Widget")),
            waivers={"added": {"kind": "kept_measured", "reason": "read live",
                               "record": "docs/observations/x.json"}},
            canon=StubCanon())
        self.assertEqual(code, 1)
        self.assertIn("added is NEW and its waiver is `kept_measured`", err)

    def test_a_kept_measured_waiver_is_not_an_absence_claim(self):
        # An existing set kept as measured may well have its canonical in the corpus -- `Save` is
        # everywhere -- and that is not a refusal: the entry does not claim there is no row.
        # Mutation killed: running prove_absent over `kept_measured` entries too.
        code, err = self.run_guard(
            policy(labelset("kept", "Cycle")), policy(labelset("kept", "Cycle")),
            waivers={"kept": {"kind": "kept_measured", "reason": "read live",
                              "record": "docs/observations/x.json"}},
            canon=StubCanon(present={"Cycle"}))
        self.assertEqual(code, 0, err)

    def test_an_empty_corpus_cannot_prove_an_absence(self):
        code, err = self.run_guard(
            policy(), policy(labelset("added", "Widget")),
            waivers={"added": {"why_no_row": "composed"}},
            canon=StubCanon(sources=()))
        self.assertEqual(code, 1)
        self.assertIn("vacuously true", err)

    def test_a_corpus_that_cannot_answer_is_not_an_absence(self):
        code, err = self.run_guard(
            policy(), policy(labelset("added", "Widget")),
            waivers={"added": {"why_no_row": "composed"}},
            canon=StubCanon(raises="no absence set for strings/en"))
        self.assertEqual(code, 1)
        self.assertIn("no absence set", err)

    def test_under_ci_an_unreadable_base_fails_rather_than_passing_everything(self):
        code, err = self.run_guard(
            None, policy(labelset("added", "Widget")),
            env={"CI": "true", "LPM_LABELSET_BASE_REF": "refs/heads/no-such-ref-for-this-test"})
        self.assertEqual(code, 1)
        self.assertIn("fetch-depth", err)


class TheGuardAllowsWhatItShould(GuardRun):
    def test_a_new_labelset_that_names_a_row_passes(self):
        code, err = self.run_guard(policy(), policy(labelset("added", "Cycle", derived=ROW)))
        self.assertEqual(code, 0, err)

    def test_a_branch_that_adds_no_labelset_passes_without_touching_the_corpus(self):
        same = policy(labelset("kept", "Widget"))
        code, err = self.run_guard(same, same, canon=StubCanon(raises="must not be consulted"))
        self.assertEqual(code, 0, err)

    def test_a_truthful_waiver_passes(self):
        code, err = self.run_guard(
            policy(), policy(labelset("added", "Show Widget")),
            waivers={"added": {"why_no_row": "Logic composes this from `Show %@`"}},
            canon=StubCanon(present={"Widget"}))
        self.assertEqual(code, 0, err)

    def test_a_labelset_removed_on_the_branch_is_not_treated_as_new(self):
        code, err = self.run_guard(
            policy(labelset("a", "A"), labelset("b", "B")), policy(labelset("a", "A")))
        self.assertEqual(code, 0, err)


class AComposition(unittest.TestCase):
    """A waiver may say the set is two rows MULTIPLIED, and then the product is checked.

    `showLibraryMenuItem` is the case: Logic assembles `Show %@` with the Library noun, so the
    result is the value of nothing while both factors are rows. Everything below drives
    `prove_composition` directly against a stub corpus, because the interesting states are the
    ones where it must refuse.
    """

    def _spec(self, **over):
        spec = {
            # `stub-canon://`, not `logic-canon://`. A reference in this tree that LOOKS like a
            # citation must resolve against the committed index -- `check-canon-citations.py` says
            # so and caught these when they were written with the real scheme. A fixture
            # pretending to be a citation is the same defect as a citation nobody checked.
            "template": "stub-canon://strings/U/en/T#value",
            "noun": "stub-canon://strings/U/en/N#value",
            "why_this_noun": "because",
            "template_values": {"en": "Show %@", "de": "%@ einblenden"},
            "noun_values": {"en": "Library", "de": "Bibliothek"},
        }
        spec.update(over)
        return {"composed_from": spec}

    def _run(self, entry, members, present=("Show %@", "%@ einblenden", "Library", "Bibliothek"),
             name="s"):
        failures = []
        declared = guard.prove_composition(name, entry, members, _StubCanon(present), failures)
        return declared, failures

    def test_a_composition_matching_the_members_passes(self):
        declared, failures = self._run(self._spec(), ["Show Library", "Bibliothek einblenden"])
        self.assertTrue(declared)
        self.assertEqual(failures, [])

    def test_no_declaration_is_not_a_composition(self):
        declared, failures = self._run({}, ["anything"])
        self.assertFalse(declared)
        self.assertEqual(failures, [])

    def test_a_factor_value_the_row_does_not_hold_is_refused(self):
        """The step that makes declared text usable: a neighbouring row's value does not verify."""
        spec = self._spec(noun_values={"en": "Library", "de": "Mediathek"})
        declared, failures = self._run(spec, ["Show Library", "Mediathek einblenden"])
        self.assertTrue(declared)
        self.assertTrue(any("is not what that row holds" in f for f in failures), failures)

    def test_a_composed_value_the_set_does_not_carry_is_refused(self):
        declared, failures = self._run(self._spec(), ["Show Library"])
        self.assertTrue(any("the LabelSet does not carry" in f for f in failures), failures)

    def test_a_member_neither_composed_nor_declared_is_refused(self):
        declared, failures = self._run(
            self._spec(), ["Show Library", "Bibliothek einblenden", "something typed"])
        self.assertTrue(any("neither composed nor declared" in f for f in failures), failures)

    def test_a_declared_extra_is_accounted_for(self):
        spec = self._spec(extra=["Bibliothek"], why_extra="the bare noun")
        declared, failures = self._run(
            spec, ["Show Library", "Bibliothek einblenden", "Bibliothek"])
        self.assertEqual(failures, [])

    def test_case_changes_require_a_normalized_track_group_consumer(self):
        for name in ("trackHeadersDescription", "trackContentExplicit"):
            with self.subTest(name=name):
                declared, failures = self._run(
                    self._spec(), ["show library", "bibliothek einblenden"], name=name)
                self.assertTrue(declared)
                self.assertEqual(failures, [])

    def test_other_compositions_keep_exact_member_comparison(self):
        _, failures = self._run(self._spec(), ["show library", "bibliothek einblenden"])
        self.assertTrue(any("the LabelSet does not carry" in f for f in failures), failures)

    def test_member_comparison_does_not_fold_accents_nbsp_or_sharp_s(self):
        for name in ("s", "trackHeadersDescription", "trackContentExplicit"):
            for member in ("Bíbliothek einblenden", "Bibliothek\u00a0einblenden"):
                with self.subTest(name=name, member=member):
                    _, failures = self._run(self._spec(), ["Show Library", member], name=name)
                    self.assertTrue(any("the LabelSet does not carry" in f for f in failures), failures)
            with self.subTest(name=name, member="Show Straße"):
                _, failures = self._run(
                    self._spec(noun_values={"en": "STRASSE", "de": "Bibliothek"}),
                    ["Show Straße", "Bibliothek einblenden"],
                    present=("Show %@", "%@ einblenden", "STRASSE", "Bibliothek"), name=name)
                self.assertTrue(any("the LabelSet does not carry" in f for f in failures), failures)

    def test_an_extra_without_a_reason_is_refused(self):
        spec = self._spec(extra=["Bibliothek"])
        declared, failures = self._run(
            spec, ["Show Library", "Bibliothek einblenden", "Bibliothek"])
        self.assertTrue(any("without `why_extra`" in f for f in failures), failures)

    def test_every_required_field_is_required(self):
        for field in ("template", "noun", "why_this_noun", "template_values", "noun_values"):
            spec = self._spec()
            spec["composed_from"].pop(field)
            declared, failures = self._run(spec, ["Show Library", "Bibliothek einblenden"])
            self.assertTrue(any(f"no `{field}`" in f for f in failures), (field, failures))


class _StubCanon:
    """A corpus that verifies exactly the values it is given, whatever the reference says."""

    class CanonError(Exception):
        pass

    class CanonRef:
        def __init__(self, source, unit, locale, key, field):
            self.source, self.unit, self.locale = source, unit, locale
            self.key, self.field = key, field

        def __str__(self):
            return f"logic-canon://{self.source}/{self.unit}/{self.locale}/{self.key}#{self.field}"

        @classmethod
        def parse(cls, text):
            rest = text.split("://", 1)[1]
            source, unit, locale, tail = rest.split("/", 3)
            key, field = tail.split("#", 1)
            return cls(source, unit, locale, key, field)

    def __init__(self, present):
        self.present = set(present)
        self.checked = {}

    LOCALE_NAMES = ("en", "de")
    TRANSLATION_NAMESPACE = {}

    def load_manifest(self):
        return {"sources": {"strings": {"locales": list(self.LOCALE_NAMES)}}}

    CASE_INSENSITIVE = canon_for_stub.CASE_INSENSITIVE
    ci_digest = staticmethod(canon_for_stub.ci_digest)

    def resolve_offline(self, ref):
        original = self.CanonRef(ref.source, ref.unit, ref.locale, ref.key,
                                 ref.field.removesuffix(self.CASE_INSENSITIVE))
        return self.ci_digest(self.checked[str(original)])

    def check_citation(self, ref, value):
        if value not in self.present:
            raise self.CanonError(f"{value!r} is not at {ref}")
        self.checked[ref] = value


class TheRepositorysOwnComposition(GuardRun):
    def _run_repository(self, waivers, canon=None, source=None):
        with open(os.path.join(REPO, "Sources/LogicProMCP/Accessibility/AXLocalePolicy.swift"),
                  encoding="utf-8") as handle:
            original = handle.read()
        return self.run_guard(original, original if source is None else source,
                              waivers=waivers, canon=canon)

    def test_metronome_command_member_case_mutation_is_refused(self):
        with open(os.path.join(REPO, "Sources/LogicProMCP/Accessibility/AXLocalePolicy.swift"),
                  encoding="utf-8") as handle:
            source = handle.read()
        original = '"Metronom-Klick ein/aus"'
        self.assertEqual(source.count(original), 1)
        mutated = source.replace(original, '"metronom-klick ein/aus"', 1)
        code, err = self._run_repository(guard.waivers(), source=mutated)
        self.assertEqual(code, 1, err)
        self.assertIn("metronomeClickKeyCommandName: the composition produces", err)
        self.assertIn("Metronom-Klick ein/aus", err)

    def test_a_missing_spanish_factor_on_either_or_both_sides_is_refused(self):
        # Spanish and Portuguese compose the SAME member. A set intersection or member union
        # still sees Mostrar Biblioteca after Spanish vanishes; it must check the locale axes.
        for fields in (("template_values",), ("noun_values",),
                       ("template_values", "noun_values")):
            with self.subTest(fields=fields):
                waivers = guard.waivers()
                composition = waivers["showLibraryMenuItem"]["composed_from"]
                for field in fields:
                    del composition[field]["es"]
                code, err = self._run_repository(waivers)
                self.assertEqual(code, 1, err)
                self.assertIn("missing locales ['es']", err)

    def test_wrong_factor_and_unknown_locale_are_refused_by_the_entrypoint(self):
        mutations = (("wrong_row", "noun_values", "de", "Mediathek", "not what that row holds"),
                     ("wrong_accent", "noun_values", "fr", "Bibliotheque", "not what that row holds"),
                     ("wrong_nbsp", "template_values", "en", "Show\u00a0%@", "not what that row holds"),
                     ("unknown_locale", "noun_values", "unknown", "Library", "extra locales ['unknown']"))
        for case, field, locale, value, diagnostic in mutations:
            with self.subTest(case=case):
                waivers = guard.waivers()
                waivers["showLibraryMenuItem"]["composed_from"][field][locale] = value
                code, err = self._run_repository(waivers)
                self.assertEqual(code, 1, err)
                self.assertIn(diagnostic, err)

    def test_a_provider_manifest_missing_a_supported_locale_is_refused(self):
        canon = _load("canon_with_missing_provider_locale", "logic_canon.py")
        manifest = canon.load_manifest()
        manifest["sources"]["strings"]["locales"].remove("es")
        canon.load_manifest = lambda: manifest
        code, err = self._run_repository(guard.waivers(), canon=canon)
        self.assertEqual(code, 1, err)
        self.assertIn("provider", err)
        self.assertIn("es", err)

    def test_every_composition_names_every_supported_locale_and_verifies(self):
        canon = _load("canon_for_composition_locale_control", "logic_canon.py")
        waivers = guard.waivers()
        composed = {name: entry["composed_from"] for name, entry in waivers.items()
                    if "composed_from" in entry}
        self.assertEqual(set(composed), {"metronomeClickKeyCommandName", "showLibraryMenuItem",
                                         "trackHeadersDescription", "trackContentExplicit",
                                         "showChordTrackMenuItem", "hideChordTrackMenuItem"})
        for name, composition in composed.items():
            for field in ("template_values", "noun_values"):
                self.assertEqual(set(composition[field]), set(canon.LOCALE_NAMES), (name, field))
        code, err = self._run_repository(waivers)
        self.assertEqual(code, 0, err)

    def test_show_library_is_declared_as_a_composition_and_still_verifies(self):
        """Pins the repository's own state.

        Composition is OPTIONAL in the schema, so deleting `composed_from` from an entry leaves
        the guard green with one fewer thing checked -- observed by injecting exactly that. This
        is what makes that deletion a failure instead of a quieter run.
        """
        entry = guard.waivers()["showLibraryMenuItem"]
        self.assertIn("composed_from", entry,
                      "showLibraryMenuItem is a composition and must say so")
        self.assertEqual(guard.main(), 0)


class TheWaiverFileIsReadStrictly(unittest.TestCase):
    def test_a_renamed_key_refuses_rather_than_reading_zero_waivers(self):
        root = tempfile.mkdtemp()
        path = os.path.join(root, "waivers.json")
        with open(path, "w", encoding="utf-8") as handle:
            handle.write('{"sets": {}}')
        saved = guard.WAIVERS
        guard.WAIVERS = path
        try:
            with self.assertRaises(SystemExit):
                guard.waivers()
        finally:
            guard.WAIVERS = saved

    def test_the_repositorys_own_waiver_file_parses(self):
        self.assertIsInstance(guard.waivers(), dict)


if __name__ == "__main__":
    unittest.main(verbosity=1)
