"""docs/ui-flows.json is well formed, covers the routing table, and the code names nothing outside it."""
from __future__ import annotations

import copy
import json
import tempfile
import unittest
from pathlib import Path

from Scripts.ui_flows import guards
from Scripts.ui_flows import registry as registry_module
from Scripts.ui_flows.registry import Registry

REGISTRY = registry_module.load()
SCHEMA = json.loads(registry_module.SCHEMA.read_text(encoding="utf-8"))
LABELS = json.loads(registry_module.LABELS.read_text(encoding="utf-8"))


def mutated(change) -> Registry:
    doc = copy.deepcopy(REGISTRY.doc)
    change(doc)
    return Registry(doc, LABELS, list(REGISTRY.evidence.values()))


class Schema(unittest.TestCase):
    def test_the_committed_registry_is_valid(self):
        self.assertEqual(registry_module.check(REGISTRY), [])

    def test_the_file_is_in_canonical_form(self):
        with tempfile.TemporaryDirectory() as tmp:
            out = Path(tmp) / "flows.json"
            registry_module.write(copy.deepcopy(REGISTRY.doc), out)
            self.assertEqual(out.read_text(encoding="utf-8"), registry_module.FLOWS.read_text(encoding="utf-8"))

    def test_structural_mistakes_are_named(self):
        cases = {
            "unknown key": lambda d: d["flows"]["track.focus"].update(extra=1),
            "bad status": lambda d: d["flows"]["track.focus"]["paths"][0].update(status="works"),
            "missing readback": lambda d: d["flows"]["track.focus"].pop("readback"),
            "bad flow id": lambda d: d["flows"].update({"Focus": d["flows"]["track.focus"]}),
            "bad path kind": lambda d: d["flows"]["track.focus"]["paths"][0].update(kind="mouse"),
        }
        for name, change in cases.items():
            with self.subTest(name):
                self.assertNotEqual(registry_module.schema_errors(mutated(change).doc, SCHEMA), [])

    def test_dangling_references_are_named(self):
        find = lambda d: d["flows"]["track.focus"]["find"]  # noqa: E731
        cases = {
            "unknown label": lambda d: find(d)["steps"][1].update(label="noSuchLabel"),
            "unknown scope": lambda d: find(d).update(scope="nowhere"),
            "role outside the vocabulary": lambda d: find(d)["steps"][1].update(role="AXWidget"),
            "measured without evidence": lambda d: d["flows"]["track.focus"]["paths"][0].update(status="measured_ok"),
            "evidence on an unmeasured path": lambda d: d["flows"]["track.focus"]["paths"][0].update(evidence="x"),
            "evidence that does not exist": lambda d: d["flows"]["transport.pause"]["paths"][0].update(evidence="nope"),
            "pending label already in ui-labels": lambda d: d["pending_labels"].update(
                fileMenuBar={"variants": {"ko-KR": ["x"]}, "seen_in": "x"}),
            "AX path without find": lambda d: d["flows"]["track.focus"].update(find=None),
            "evidence from another flow": lambda d: d["flows"]["transport.rewind"]["paths"][0].update(
                evidence="legacy/transport.pause#key_command"),
            "status the evidence contradicts": lambda d: d["flows"]["transport.pause"]["paths"][0].update(
                status="measured_fail"),
            "route tag for a row that does not exist": lambda d: d["flows"]["track.focus"]["used_by"].append(
                "route:no.such_op"),
        }
        for name, change in cases.items():
            with self.subTest(name):
                registry = mutated(change)
                self.assertEqual(registry_module.schema_errors(registry.doc, SCHEMA), [])
                self.assertNotEqual(registry_module.reference_errors(registry), [])

    def test_labels_come_from_ui_labels_or_the_pending_list_and_never_from_a_flow(self):
        text = json.dumps(REGISTRY.doc["flows"], ensure_ascii=False) + json.dumps(REGISTRY.doc["scopes"], ensure_ascii=False)
        self.assertIsNone(guards._CJK.search(text), "a flow or scope spells a label instead of naming its key")
        self.assertEqual(len(REGISTRY.variants("trackFocusRadio")), 1)
        self.assertIn("mute", REGISTRY.variants("trackMuteButton"))


class RoutingTable(unittest.TestCase):
    def test_every_routed_ui_operation_has_a_flow_in_the_same_channel_order(self):
        self.assertEqual(registry_module.route_errors(REGISTRY), [])
        self.assertGreater(len(registry_module.ui_routes()), 100)

    def test_a_new_row_a_reordered_row_and_a_removed_row_are_each_reported(self):
        with tempfile.TemporaryDirectory() as tmp:
            source = Path(tmp) / "RoutingTable.swift"
            text = registry_module.ROUTES.read_text(encoding="utf-8")
            source.write_text(text.replace('"track.rename":               [.accessibility],',
                                           '"track.rename": [.mcu, .accessibility],\n"track.brand_new": [.accessibility],')
                              .replace('"transport.set_tempo":        [.accessibility],', ""), encoding="utf-8")
            errors = registry_module.route_errors(REGISTRY, source)
        self.assertEqual(len(errors), 3, errors)
        self.assertTrue(any("track.brand_new has no flow" in e for e in errors))
        self.assertTrue(any(e.startswith("track.rename: paths") for e in errors))
        self.assertTrue(any(e.startswith("transport.set_tempo: claims") for e in errors))

    def test_a_stub_for_a_new_row_satisfies_the_check(self):
        registry = mutated(lambda d: d["flows"].pop("track.rename"))
        self.assertNotEqual(registry_module.route_errors(registry), [])
        registry.flows["track.rename"] = registry_module.stub("track.rename", ["accessibility"])
        self.assertEqual(registry_module.check(registry), [])


class Evidence(unittest.TestCase):
    def test_the_newest_record_sets_the_path_status(self):
        registry = mutated(lambda d: None)
        base = {"flow": "track.focus", "path": 0, "kind": "ax_action", "logic_version": "12.0", "logic_build": "6100",
                "locale": "ko-KR", "source": "measure.py"}
        registry.evidence["a"] = {**base, "id": "a", "outcome": "fail", "date": "2027-01-01"}
        registry.evidence["b"] = {**base, "id": "b", "outcome": "ok", "date": "2027-01-02"}
        self.assertEqual(registry_module.apply_evidence(registry), 1)
        path = registry.flows["track.focus"]["paths"][0]
        self.assertEqual((path["status"], path["evidence"]), ("measured_ok", "b"))
        self.assertEqual(registry_module.reference_errors(registry), [])

    def test_only_what_the_repository_states_is_marked_measured(self):
        measured = {(f, p["kind"]) for f, flow in REGISTRY.flows.items() for p in flow["paths"] if p["status"] != "unmeasured"}
        self.assertEqual(measured, {(r["flow"], r["kind"]) for r in REGISTRY.evidence.values() if r["outcome"] == "ok"})


class Guards(unittest.TestCase):
    def test_the_pipeline_names_no_label_or_ax_name_outside_the_registry(self):
        files = guards.pipeline_ui_files()
        self.assertIn("logic.py", [f.name for f in files])
        self.assertEqual(guards.python_literals(REGISTRY, files), [])

    def test_the_swift_channels_name_no_label_or_ax_name_outside_the_registry(self):
        files = sorted(guards.CHANNELS.glob("*.swift"))
        self.assertGreater(len(files), 40)
        self.assertEqual(guards.swift_literals(REGISTRY, files), [])

    def test_no_duplicate_method_names(self):
        files = sorted(guards.PIPELINE.glob("*.py")) + sorted((registry_module.REPO / "Scripts" / "ui_flows").glob("*.py"))
        self.assertEqual(guards.duplicate_methods(files), [])

    def test_each_guard_fails_on_the_thing_it_guards(self):
        with tempfile.TemporaryDirectory() as tmp:
            bad = Path(tmp) / "logic.py"
            bad.write_text(
                'class UI:\n'
                '    def press(self, e):\n        return 1\n'
                '    def run(self, w):\n'
                '        self.press(self.get(w, "RadioButton", "없는 라벨"))\n'
                '        self.press(self.get(w, "Gizmo"))\n'
                '        self.ax.perform(w, "AXTeleport")\n'
                '        return self.v(w, "Wobble")\n'
                '    def press(self, e):\n        return 2\n', encoding="utf-8")
            swift = Path(tmp) / "Channel.swift"
            swift.write_text('let role = "AXTeleporter"\n// "AXCommentedOut" is fine\nlet ok = "AXMenuItem"\n'
                             'let label = "없는 라벨"\n', encoding="utf-8")
            self.assertEqual(guards.pipeline_ui_files(Path(tmp)), [bad])
            python = guards.python_literals(REGISTRY, [bad])
            self.assertEqual(len(python), 4, python)
            for needle in ("label", "AXGizmo is not in ax_vocabulary.roles", "AXTeleport", "AXWobble is not in ax_vocabulary.attributes"):
                self.assertTrue(any(needle in finding for finding in python), needle)
            self.assertEqual(len(guards.swift_literals(REGISTRY, [swift])), 2)
            duplicates = guards.duplicate_methods([bad])
            self.assertEqual(len(duplicates), 1)
            self.assertIn("UI.press already defined on line 2", duplicates[0])


if __name__ == "__main__":
    unittest.main()
