"""measure.py offline (dry run and a fake tree) and worklist.py on two snapshot versions."""
from __future__ import annotations

import contextlib
import copy
import io
import json
import unittest

from Scripts.ui_flows import measure, worklist
from Scripts.ui_flows import registry as registry_module
from Scripts.ui_flows.registry import Registry
from Scripts.ui_flows.tree import TreeBackend, toggle
from Scripts.test_ui_flows_executor import SCREEN, ax_first, control, project, raw

REGISTRY = ax_first(registry_module.load())
LABELS = json.loads(registry_module.LABELS.read_text(encoding="utf-8"))
CONTEXT = measure.Context("13.0", "7801", "ko-KR", "2027-01-05")
FIXTURES = registry_module.REPO / "Tests" / "Fixtures" / "AX"


class Measure(unittest.TestCase):
    def test_dry_run_plans_every_flow_and_says_why_one_cannot_be_measured(self):
        steps = {s["flow"]: s for s in measure.plan(REGISTRY, sorted(REGISTRY.flows), {})}
        self.assertEqual(set(steps), set(REGISTRY.flows))
        self.assertIn("decompose the Swift handler", steps["transport.set_tempo"]["skip"])
        self.assertEqual(steps["track.set_mute"]["skip"], "missing params ['track', 'value']")
        self.assertIn("no readback", steps["open_panel.commit_path"]["skip"])
        self.assertIsNone(steps["menu.settings.general"]["skip"])
        with_params = measure.plan(REGISTRY, ["track.set_mute"], {"track.set_mute": {"params": {"track": 1}, "cycle": {"value": [1, 0]}}})
        self.assertIsNone(with_params[0]["skip"])
        self.assertEqual([s["kind"] for s in with_params[0]["steps"]], ["ax_action", "mcu", "key_command", "click"])

    def test_the_command_line_dry_run_touches_nothing(self):
        out = io.StringIO()
        with contextlib.redirect_stdout(out), contextlib.redirect_stderr(io.StringIO()):
            self.assertEqual(measure.main(["measure", "--dry-run", "--flows", "track.focus,settings.close"]), 0)
        self.assertEqual([s["flow"] for s in json.loads(out.getvalue())], ["track.focus", "settings.close"])

    def test_each_path_is_driven_alone_read_back_recorded_and_the_control_restored(self):
        window = project()
        mute = control(window, 2, "AXCheckBox", "trackMuteButton")
        backend = TreeBackend([window], screen=SCREEN)
        backend.channels["mcu"] = lambda detail, params: toggle(mute) or True
        specs = {"track.set_mute": {"params": {"track": 2}, "cycle": {"value": [1, 0]}}}

        records = measure.measure(REGISTRY, backend, ["track.set_mute"], specs, CONTEXT, lambda s: None)

        by = {r["id"].split("#")[1]: r for r in records}
        self.assertEqual(by["inspect"]["actions"], ["AXPress"])
        self.assertIs(by["inspect"]["value_settable"], False)
        self.assertEqual(by["inspect"]["window"], [1024, 774])
        self.assertEqual({k: r["outcome"] for k, r in by.items() if k.isdigit()},
                         {"0": "ok", "1": "ok", "2": "unavailable", "3": "ok"})
        self.assertEqual([by[k]["observed"] for k in "013"], [1, 0, 1], "each path had a real change to make")
        self.assertEqual(by["restore"]["outcome"], "ok")
        self.assertEqual(mute.value, 0, "left as found")
        for record in records:
            self.assertLessEqual(registry_module.EVIDENCE_KEYS, set(record))
            self.assertEqual((record["logic_version"], record["locale"], record["date"]), ("13.0", "ko-KR", "2027-01-05"))
        json.dumps(records)

        registry = Registry(copy.deepcopy(REGISTRY.doc), LABELS, [*REGISTRY.evidence.values(), *records])
        self.assertEqual(registry_module.apply_evidence(registry), 2)
        self.assertEqual([p["status"] for p in registry.flows["track.set_mute"]["paths"]],
                         ["measured_ok", "measured_ok", "unmeasured"])
        self.assertEqual(registry_module.reference_errors(registry), [])

    def test_a_path_that_does_nothing_is_recorded_as_a_failure(self):
        window = project()
        control(window, 2, "AXCheckBox", "trackMuteButton").attrs["ignores_press"] = True
        backend = TreeBackend([window], screen=SCREEN)
        records = measure.measure(REGISTRY, backend, ["track.set_mute"],
                                  {"track.set_mute": {"params": {"track": 2}, "cycle": {"value": [1, 0]}}}, CONTEXT, lambda s: None)
        by = {r["id"].split("#")[1]: r for r in records}
        self.assertEqual((by["0"]["outcome"], by["0"]["detail"]), ("fail", "no_effect"))
        self.assertEqual(by["3"]["outcome"], "ok")

    def test_a_control_that_is_not_there_is_recorded_not_raised(self):
        records = measure.measure(REGISTRY, TreeBackend([project()], screen=SCREEN), ["bounce.confirm"], {}, CONTEXT, lambda s: None)
        self.assertEqual(records[0]["outcome"], "not_found")
        self.assertEqual(records[1]["outcome"], "fail")


def snapshot(version: str, rows: list[dict], scope: str | None = None) -> dict:
    return {"logicVersion": version, "locale": "ko", "scope": scope or raw("trackHeadersDescription"), "capturedFrom": "synthetic",
            "root": {"role": "AXGroup", "children": rows}}


def row(*controls: dict) -> dict:
    return {"role": "AXLayoutItem", "children": list(controls)}


def box(label: str, role: str = "AXCheckBox", value_range: str = "0...1") -> dict:
    return {"role": role, "description": raw(label), "valueRange": value_range, "children": []}


V1 = snapshot("13.0", [row(box("trackMuteButton"), box("trackSoloButton"), box("trackRecordEnableCheckbox"),
                           box("trackFocusRadio", "AXRadioButton")) for _ in range(3)])


class Worklist(unittest.TestCase):
    def reasons(self, new: dict, **kw) -> dict:
        report = worklist.worklist(REGISTRY, [V1], [new], **kw)
        self.report = report
        return {item["flow"]: item["reasons"] for item in report["remeasure"]}

    def test_identical_versions_need_nothing_but_what_no_snapshot_covers(self):
        self.assertEqual(self.reasons(copy.deepcopy(V1)), {})
        self.assertEqual(self.report["stable"], ["track.focus", "track.set_arm", "track.set_mute", "track.set_solo"])
        self.assertIn("bounce.confirm", self.report["uncovered"])
        self.assertEqual(len(self.report["stable"]) + len(self.report["uncovered"]), len(REGISTRY.flows))

    def test_the_new_version_names_exactly_the_flows_whose_control_changed(self):
        v2 = snapshot("13.1", [
            row({"role": "AXGroup", "children": [box("trackMuteButton")]},   # moved one level down
                box("trackSoloButton", value_range="0...2"),                   # same place, different range
                box("trackFocusRadio", "AXRadioButton"),                       # untouched; record-arm is gone
                box("trackInputMonitoringButton"))                             # new in this version
            for _ in range(3)])
        self.assertEqual(self.reasons(v2), {
            "track.set_mute": ["moved:ko"],
            "track.set_solo": ["attributes_changed:ko"],
            "track.set_arm": ["missing:ko"],
            "track.set_input_monitoring": ["appeared:ko"],
        })
        self.assertEqual(self.report["stable"], ["track.focus"])
        self.assertEqual((self.report["from"], self.report["to"]), (["13.0"], ["13.1"]))

    def test_a_label_whose_spellings_changed_puts_its_flows_on_the_list(self):
        old_labels = copy.deepcopy(LABELS)
        old_labels["labels"]["fileMenuBar"]["variants"].append("Fichero")
        reasons = self.reasons(copy.deepcopy(V1), old_labels=old_labels)
        self.assertIn("menu.file.save_as", reasons)
        self.assertEqual(reasons["menu.file.save_as"], ["label_changed:fileMenuBar"])
        self.assertNotIn("track.set_mute", reasons)

    def test_a_scope_captured_on_one_side_only_is_uncovered_not_stable(self):
        report = worklist.worklist(REGISTRY, [V1], [snapshot("13.1", [], scope="window")])
        self.assertEqual(report["stable"], [])
        self.assertIn("track.set_mute", report["uncovered"])

    def test_the_crawl_plan_covers_every_scope_and_says_which_cannot_be_captured_yet(self):
        plan = {entry["scope"]: entry for entry in worklist.crawl_plan(REGISTRY)}
        self.assertEqual(set(plan), set(REGISTRY.scopes))
        self.assertEqual(plan["track_headers"]["capture"], {"ax_snapshot_scope": {"label": "trackHeadersDescription"}})
        self.assertEqual(plan["control_bar"]["capture"], {"ax_snapshot_scope": "control-bar"})
        self.assertEqual(plan["project_window"]["capture"], {"ax_snapshot_scope": "window"})
        self.assertIn("window selector", plan["bounce_dialog"]["why_not"])
        self.assertEqual(plan["bounce_dialog"]["opened_by"], "menu.file.bounce_project")

    def test_the_recorded_12_x_and_13_0_captures_classify_the_header_flows(self):
        def load(name):
            return json.loads((FIXTURES / name).read_text(encoding="utf-8"))

        report = worklist.worklist(REGISTRY, [load("logic-12.x-desktop-ko-track-headers.json")],
                                   [load("logic-13.0-desktop-ko-track-headers.json")])
        judged = set(report["stable"]) | {item["flow"] for item in report["remeasure"]}
        self.assertLessEqual({"track.set_mute", "track.set_solo", "track.set_arm"}, judged)
        self.assertEqual((report["from"], report["to"]), (["12.x"], ["13.0"]))


if __name__ == "__main__":
    unittest.main()
