#!/usr/bin/env python3
"""Offline contract tests for the #291 fixed-verifier pilot."""

import json
import os
from pathlib import Path
import sys
import unittest
from unittest import mock

HERE = os.path.dirname(os.path.abspath(__file__))
VERIFY = os.path.dirname(os.path.dirname(HERE))
sys.path.insert(0, VERIFY)

import runner_live  # noqa: E402
import setups  # noqa: E402
import engine  # noqa: E402
import evidence_doc  # noqa: E402
from live import fixture, spec_probes  # noqa: E402


APPLE_ROWS = {
    "input": "Input",
    "stereo_output": "Stereo Output",
    "no_output": "No Output",
    "bus": "Bus",
    "physical_output": "Output",
}


def routing_run(outputs=None, inputs=None, occupied=None, count=21, failures=0, send_counts=None):
    if outputs is None:
        outputs = {index: "Stereo Output" for index in range(19)}
    if inputs is None:
        inputs = {1: "Input 1"}
    occupied = occupied or set()
    send_counts = send_counts or [1] * (count - 2) + [0, 0]
    strips = []
    for index in range(count):
        strips.append({
            "outputs": ([{"description": outputs[index]}] if index in outputs else []),
            "inputs": ([{"description": inputs[index]}] if index in inputs else []),
            "sends": [{"occupied": index in occupied and slot == 0}
                      for slot in range(send_counts[index])],
        })
    return {"observation": {"readable": True, "mixer_found": True, "strips": strips,
                            "read_failures": failures}}


def flags_run():
    names = fixture.FIXTURES["locale_campaign_mixer"]["names"]
    tracks = [{"index": index, "name": name, "arm": 0, "mute": 0, "solo": 0,
               "matches": dict(arm=1, mute=1, solo=1), "value_errors": {}}
              for index, name in enumerate(names)]
    return {"observation": {"readable": True, "track_count": len(tracks), "tracks": tracks, "children_read_failures": []}}


class Sidecars:
    def __init__(self):
        self.kept = []

    def sidecar(self, data):
        self.kept.append(data)
        return "kept-sha"


class MixerSession:
    def __init__(self, edges, data_source="ax_poll", cache_age=0.01, refreshed=True,
                 product_run=None, before_fetched="2026-10-27T00:00:00Z",
                 after_fetched="2026-10-27T00:00:01Z", changed_sections=None,
                 input_states=None, omitted_input_observations=None,
                 output_states=None, omitted_output_observations=None):
        self.edges = edges
        self.data_source = data_source
        self.cache_age = cache_age
        self.refreshed = refreshed
        self.product_run = product_run or routing_run()
        self.before_fetched = before_fetched
        self.after_fetched = after_fetched
        self.changed_sections = (["project", "tracks", "transport", "mixer"]
                                 if changed_sections is None else changed_sections)
        self.input_states = input_states or {}
        self.omitted_input_observations = omitted_input_observations or set()
        self.output_states = output_states or {}
        self.omitted_output_observations = omitted_output_observations or set()
        self.calls = []
        self.reads = 0

    def call_structured(self, tool, command, params, _timeout):
        self.calls.append((tool, command, params))
        return {"operation": "system.refresh_cache", "refreshed": self.refreshed,
                "source": "ax_fallback_poller",
                "changed_sections": self.changed_sections,
                "message": "State refresh completed via AX fallback poller."}

    def read(self, uri, _timeout):
        assert uri == spec_probes.MIXER_STATE
        self.reads += 1
        observed = self.product_run["observation"]
        strips = []
        for index, strip in enumerate(observed["strips"]):
            row = {"trackIndex": index, "send_slots": [
                {"ordinal": ordinal,
                 "state": "occupied_unknown_destination" if slot["occupied"] else "observed_empty"}
                for ordinal, slot in enumerate(strip["sends"])
            ]}
            if strip["inputs"]:
                row["input"] = strip["inputs"][0]["description"]
                observation = {"state": "observed_source", "source": row["input"]}
            else:
                observation = {"state": "no_slot", "source": None}
            if index in self.input_states:
                observation = {"state": self.input_states[index], "source": None}
            if index not in self.omitted_input_observations:
                row["input_observation"] = observation
            if strip["outputs"]:
                row["output"] = strip["outputs"][0]["description"]
                output_observation = {
                    "state": "observed_destination", "destination": row["output"]}
            else:
                output_observation = {"state": "no_slot", "destination": None}
            if index in self.output_states:
                output_observation = {"state": self.output_states[index], "destination": None}
            if index not in self.omitted_output_observations:
                row["output_observation"] = output_observation
            strips.append(row)
        return json.dumps({"data_source": self.data_source, "cache_age_sec": self.cache_age,
                           "fetched_at": self.before_fetched if self.reads == 1 else self.after_fetched,
                           "strips": strips, "routing_graph": {"edges": self.edges}})


class PinnedRoutingRowsTestCase(unittest.TestCase):
    """Keep downstream contract tests independent of an installed Logic app.

    Production still resolves these labels from Apple's locale tables. These
    tests exercise the routing normalization, refresh and fixture contracts
    with the exact values they declare, including on non-Logic CI hosts.
    """

    def setUp(self):
        super().setUp()
        patcher = mock.patch.object(spec_probes, "_routing_rows", return_value=APPLE_ROWS)
        patcher.start()
        self.addCleanup(patcher.stop)


class RoutingSpecProbeTests(PinnedRoutingRowsTestCase):

    @staticmethod
    def fully_observed_run():
        return routing_run(outputs={index: "Stereo Output" for index in range(21)})

    def test_italian_without_help_uses_mixer_rows_and_refuses_partial_shapes(self):
        probes = spec_probes.live_probes
        fixture_dir = Path(VERIFY).parents[1] / "Tests/Fixtures/AX"
        italian = json.loads((fixture_dir / "logic-13-strip-it-IT.json").read_text())
        english = json.loads((fixture_dir / "logic-13-strip-en-US.json").read_text())
        labels = {e[1]: i[1] for es, it in zip(english, italian) for e, i in zip(es, it)}
        labels["send knob"] = "manopola invia"
        def parse(strips):
            nodes = []
            for n, strip in enumerate(strips):
                nodes.append(dict(path=[0, n], AXRole="AXLayoutItem", read_errors=[]))
                for m, row in enumerate(strip):
                    nodes.append(dict(path=[0, n, m], AXRole=row[0], AXDescription=row[1],
                                      AXHelp="", read_errors=[]))
                    if len(row) == 3:
                        for k, role in enumerate(row[2]):
                            nodes.append(dict(path=[0, n, m, k], AXRole=role, AXDescription="",
                                              AXHelp="", read_errors=[]))
            walk = dict(readable=True, value=dict(nodes=nodes, children_read_failures=[], frontier_truncations=[]))
            with mock.patch.object(probes, "ax_walk", return_value=walk), mock.patch.object(
                    probes.live_locale, "apple_row",
                    side_effect=lambda lp, key, **kw: dict(readable=key in labels, value=labels.get(key))):
                return probes.routing_slots_parse(probes.routing_slots_command({"pid": 1, "lproj": "it"}))
        observed = parse(italian)
        self.assertTrue(observed.get("mixer_found"))
        self.assertEqual(observed["read_failures"], 0)
        self.assertEqual([len(r["sends"]) for r in observed["strips"]], [1, 0, 1, 1, 1, 1, 1, 0, 0])
        self.assertEqual(observed["strips"][2]["inputs"][0]["description"], "Ingresso 1")
        audio = italian[0]
        slot = audio.index(["AXButton", "pulsante invia"])
        occupied = audio[:slot+1] + [["AXGroup", "", ["AXCheckBox", "AXButton"]],
                                     ["AXSlider", "manopola invia"]] + audio[slot+1:]
        self.assertEqual([s["occupied"] for s in parse([occupied])["strips"][0]["sends"]], [False, True])
        for broken in (audio[:slot] + audio[slot+1:], occupied[:slot+2] + occupied[slot+3:],
                       audio + [audio[slot]], audio + [["AXButton", "modalità canale"]]):
            with self.assertRaises(spec_probes.Unreadable):
                spec_probes.routing_slots_of({"observation": parse([audio, broken])}, APPLE_ROWS)
            with self.assertRaises(spec_probes.Unreadable):
                spec_probes.mixer_visible_of({"observation": parse([broken])})

    def test_tied_mixer_containers_are_unreadable(self):
        probes = spec_probes.live_probes
        nodes = []
        for window in (0, 1):
            nodes.extend([dict(path=[window, 0], AXRole="AXLayoutItem", read_errors=[]),
                          dict(path=[window, 0, 0], AXRole="AXButton", AXHelp="Output",
                               AXDescription="Stereo Out", read_errors=[])])
        walk = dict(readable=True, value=dict(nodes=nodes, children_read_failures=[], frontier_truncations=[]))
        raw = dict(labels=dict(input="Input", output="Output", send="Send"), walk=walk)
        self.assertFalse(probes.routing_slots_parse(raw)["readable"])

    def test_unattributed_knob_and_non_boolean_readability_are_unreadable(self):
        for key, value in (("read_failures", False), ("readable", 1), ("mixer_found", "yes")):
            run = routing_run()
            run["observation"][key] = value
            with self.assertRaises(spec_probes.Unreadable):
                spec_probes.routing_slots_of(run, APPLE_ROWS)
        run = routing_run()
        run["observation"]["strips"][0].update(knobs=1, knobs_attributed=0)
        with self.assertRaises(spec_probes.Unreadable):
            spec_probes.routing_slots_of(run, APPLE_ROWS)

    def test_probe_normalizes_outputs_and_send_occupancy(self):
        run = routing_run(outputs={**{index: "Stereo Output" for index in range(19)},
                                   1: "Output 3-4", 2: "Bus 17"},
                          occupied={1}, count=22)
        got = spec_probes.routing_slots_of(run, APPLE_ROWS)
        self.assertEqual(got["strip_count"], 22)
        self.assertEqual(got["occupied_strips"], [1])
        self.assertEqual(got["outputs"][1], {"kind": "physical", "ports": [3, 4]})
        self.assertEqual(got["outputs"][2], {"kind": "bus", "number": 17})
        self.assertEqual(got["outputs"][0], {"kind": "stereo_output"})
        self.assertEqual(got["inputs"][1], {"kind": "physical", "ports": [1]})

    def test_probe_compares_each_send_on_the_same_strip(self):
        independent = routing_run(occupied={1}, send_counts=[1, 2] + [1] * 19)
        product = routing_run(occupied={1}, send_counts=[1, 2] + [1] * 19)
        ctx = {"life": Sidecars(), "lproj": "en", "session": MixerSession([], product_run=product)}
        with mock.patch.object(spec_probes.live_probes, "run", return_value=independent):
            self.assertEqual(json.loads(spec_probes.routing_slots(ctx))["occupied_strips"], [1])
            product["observation"]["strips"][1]["sends"].reverse()
            ctx["session"] = MixerSession([], product_run=product)
            with self.assertRaisesRegex(spec_probes.Unreadable, "topology"):
                spec_probes.routing_slots(ctx)

    def test_raw_mixer_cannot_upgrade_occupancy_to_a_destination(self):
        session = MixerSession([], product_run=routing_run(occupied={1}))
        body = json.loads(session.read(spec_probes.MIXER_STATE, 1))
        slot = body["strips"][1]["send_slots"][0]
        slot["destination_display"] = "Bus 17"
        self.assertEqual(spec_probes._product_routing(body, APPLE_ROWS)["occupied_strips"], [1])
        for claim in ({"state": "occupied_known_destination"},
                      {"checked_destination": "bus:17"},
                      {"destination_source": "checked_menu"},
                      {"state": "observed_empty", "checked_destination": "bus:17"}):
            with self.subTest(claim=claim), mock.patch.dict(slot, claim):
                with self.assertRaisesRegex(spec_probes.Unreadable, "destination witness"):
                    spec_probes._product_routing(body, APPLE_ROWS)

    def test_product_requires_integer_strip_and_send_positions(self):
        for key in ("trackIndex", "ordinal"):
            for value in (False, 0.0):
                with self.subTest(key=key, value=value):
                    body = json.loads(MixerSession([]).read(spec_probes.MIXER_STATE, 1))
                    strip = body["strips"][0]
                    target = strip if key == "trackIndex" else strip["send_slots"][0]
                    target[key] = value
                    with self.assertRaises(spec_probes.Unreadable):
                        spec_probes._product_routing(body, APPLE_ROWS)

    def test_probe_refuses_an_incomplete_mixer_walk(self):
        with self.assertRaisesRegex(spec_probes.Unreadable, "read failure"):
            spec_probes.routing_slots_of(routing_run(failures=1), APPLE_ROWS)

    def test_live_probe_keeps_the_raw_walk_as_a_sidecar(self):
        sidecars = Sidecars()
        saved = spec_probes.live_probes.run
        complete = self.fully_observed_run()
        spec_probes.live_probes.run = lambda name, args: complete
        session = MixerSession([], product_run=complete)
        try:
            text = spec_probes.routing_slots(
                {"life": sidecars, "lproj": "en",
                 "decl": setups.declaration("lpm-locale-campaign-mixer"),
                 "session": session})
        finally:
            spec_probes.live_probes.run = saved
        got = json.loads(text)
        self.assertEqual(got["walk_sha256"], "kept-sha")
        self.assertEqual(got["strip_count"], 21)
        self.assertEqual(got["product_send_edges"], [])
        self.assertEqual(got["product_edges"], [])
        self.assertEqual(session.calls, [("logic_system", "refresh_cache", {})])
        self.assertEqual(len(sidecars.kept), 3)

    def test_refresh_receipt_uses_production_structured_content_without_weakening_text_calls(self):
        record = {"sent": True, "reply": {"result": {
            "content": [{"type": "text", "text": "State refresh completed via AX fallback poller."}],
            "structuredContent": {"operation": "system.refresh_cache", "refreshed": True,
                                  "source": "ax_fallback_poller",
                                  "changed_sections": ["mixer"],
                                  "message": "State refresh completed via AX fallback poller."},
        }}}
        with self.assertRaisesRegex(runner_live.runner.StepUnreadable, "not the same JSON"):
            runner_live.text_of(record, "content")
        self.assertEqual(runner_live.structured_of(record)["refreshed"], True)

    def test_live_probe_rejects_stale_or_non_ax_product_routing(self):
        sidecars = Sidecars()
        saved = spec_probes.live_probes.run
        complete = self.fully_observed_run()
        spec_probes.live_probes.run = lambda name, args: complete
        try:
            for session, reason in (
                (MixerSession([], data_source="mcu", product_run=complete), "data_source"),
                (MixerSession([], cache_age=9, product_run=complete), "cache_age_sec"),
                (MixerSession([], refreshed=False, product_run=complete), "refresh_cache"),
                (MixerSession([], after_fetched="2026-10-27T00:00:00Z",
                              product_run=complete), "fetched_at"),
            ):
                with self.subTest(reason=reason), self.assertRaisesRegex(
                        spec_probes.Unreadable, reason):
                    spec_probes.routing_slots(
                        {"life": sidecars, "lproj": "en",
                         "decl": setups.declaration("lpm-locale-campaign-mixer"),
                         "session": session})
        finally:
            spec_probes.live_probes.run = saved

    def test_live_probe_requires_the_requested_cycle_to_write_mixer(self):
        sidecars = Sidecars()
        saved = spec_probes.live_probes.run
        complete = self.fully_observed_run()
        spec_probes.live_probes.run = lambda name, args: complete
        try:
            with self.assertRaisesRegex(spec_probes.Unreadable, "Mixer section"):
                spec_probes.routing_slots(
                    {"life": sidecars, "lproj": "en",
                     "decl": setups.declaration("lpm-locale-campaign-mixer"),
                     "session": MixerSession([], product_run=complete,
                                             changed_sections=["project", "tracks"])})
        finally:
            spec_probes.live_probes.run = saved

    def test_live_probe_accepts_a_cold_cache_before_timestamp(self):
        sidecars = Sidecars()
        saved = spec_probes.live_probes.run
        complete = self.fully_observed_run()
        spec_probes.live_probes.run = lambda name, args: complete
        try:
            got = json.loads(spec_probes.routing_slots(
                {"life": sidecars, "lproj": "en",
                 "decl": setups.declaration("lpm-locale-campaign-mixer"),
                 "session": MixerSession([], product_run=complete, before_fetched=None)}))
        finally:
            spec_probes.live_probes.run = saved
        self.assertEqual(got["strip_count"], 21)

    def test_live_probe_rejects_missing_or_unreadable_product_input_status(self):
        sidecars = Sidecars()
        saved = spec_probes.live_probes.run
        complete = self.fully_observed_run()
        spec_probes.live_probes.run = lambda name, args: complete
        try:
            cases = (
                MixerSession([], product_run=complete, omitted_input_observations={0}),
                MixerSession([], product_run=complete, input_states={0: "unreadable"}),
            )
            for session in cases:
                with self.subTest(session=session), self.assertRaisesRegex(
                        spec_probes.Unreadable, "input observation"):
                    spec_probes.routing_slots(
                        {"life": sidecars, "lproj": "en",
                         "decl": setups.declaration("lpm-locale-campaign-mixer"),
                         "session": session})
        finally:
            spec_probes.live_probes.run = saved

    def test_live_probe_rejects_product_output_nil_as_unknown_not_absent(self):
        sidecars = Sidecars()
        saved = spec_probes.live_probes.run
        incomplete = routing_run()
        spec_probes.live_probes.run = lambda name, args: incomplete
        try:
            with self.assertRaisesRegex(spec_probes.Unreadable, "output"):
                spec_probes.routing_slots(
                    {"life": sidecars, "lproj": "en",
                     "decl": setups.declaration("lpm-locale-campaign-mixer"),
                     "session": MixerSession([], product_run=incomplete,
                                             output_states={0: "unreadable"})})
        finally:
            spec_probes.live_probes.run = saved

    def test_live_probe_accepts_explicit_no_output_slot_without_inventing_a_route(self):
        sidecars = Sidecars()
        saved = spec_probes.live_probes.run
        # The committed 21-strip fixture has two terminal strips with no output
        # control. That is a positive no-slot observation, not output:nil alone.
        fixture = routing_run(outputs={index: "Stereo Output" for index in range(19)})
        spec_probes.live_probes.run = lambda name, args: fixture
        try:
            got = json.loads(spec_probes.routing_slots(
                {"life": sidecars, "lproj": "en",
                 "decl": setups.declaration("lpm-locale-campaign-mixer"),
                 "session": MixerSession([], product_run=fixture)}))
        finally:
            spec_probes.live_probes.run = saved
        self.assertEqual(got["outputs"][19:], [None, None])

    def test_live_probe_rejects_a_fresh_product_topology_that_differs_from_the_ax_walk(self):
        sidecars = Sidecars()
        saved = spec_probes.live_probes.run
        independent = routing_run(occupied={1}, count=22,
            outputs={index: "Stereo Output" for index in range(22)})
        product = self.fully_observed_run()
        spec_probes.live_probes.run = lambda name, args: independent
        try:
            with self.assertRaisesRegex(spec_probes.Unreadable, "topology differs"):
                spec_probes.routing_slots(
                    {"life": sidecars, "lproj": "en",
                     "decl": setups.declaration("lpm-locale-campaign-mixer"),
                     "session": MixerSession([], product_run=product)})
        finally:
            spec_probes.live_probes.run = saved

    def test_live_probe_rejects_a_product_send_edge_without_destination_witness(self):
        sidecars = Sidecars()
        saved = spec_probes.live_probes.run
        complete = routing_run(occupied={1},
            outputs={index: "Stereo Output" for index in range(21)})
        spec_probes.live_probes.run = lambda name, args: complete
        try:
            with self.assertRaisesRegex(spec_probes.Unreadable, "source-edge"):
                spec_probes.routing_slots(
                    {"life": sidecars, "lproj": "en",
                     "decl": setups.declaration("lpm-locale-campaign-mixer"),
                     "session": MixerSession(
                         [{"kind": "send", "source": "mix_1", "destination": "bus_1"}],
                         product_run=complete)})
        finally:
            spec_probes.live_probes.run = saved

    def test_live_probe_rejects_a_product_output_edge_without_destination_witness(self):
        sidecars = Sidecars()
        saved = spec_probes.live_probes.run
        complete = routing_run(occupied={1},
            outputs={index: "Stereo Output" for index in range(21)})
        spec_probes.live_probes.run = lambda name, args: complete
        try:
            with self.assertRaisesRegex(spec_probes.Unreadable, "source-edge"):
                spec_probes.routing_slots(
                    {"life": sidecars, "lproj": "en",
                     "decl": setups.declaration("lpm-locale-campaign-mixer"),
                     "session": MixerSession(
                         [{"kind": "main_output", "source": "mix_1", "destination": "bus_1"}],
                         product_run=complete)})
        finally:
            spec_probes.live_probes.run = saved

    def test_send_actuator_uses_the_declared_strip_and_keeps_its_record(self):
        sidecars = Sidecars()
        saved = spec_probes.controls.select_send_bus
        spec_probes.controls.select_send_bus = lambda lproj, strip: {
            "strip": strip, "selected": "Bus 256", "press": {"status": -25204},
            "select_status": -25204}
        try:
            text = spec_probes.routing_send_assign(
                {"life": sidecars, "lproj": "en",
                 "decl": setups.declaration("lpm-locale-campaign-mixer")}, strip=1)
        finally:
            spec_probes.controls.select_send_bus = saved
        self.assertEqual(json.loads(text), {
            "record_sha256": "kept-sha", "selected": "Bus 256", "strip": 1})
        self.assertEqual(len(sidecars.kept), 1)

    def test_stereo_send_actuator_uses_the_declared_strip_and_keeps_its_record(self):
        sidecars = Sidecars()
        saved = spec_probes.controls.select_send_stereo
        spec_probes.controls.select_send_stereo = lambda lproj, strip: {
            "strip": strip, "selected": "Stereo Output", "press": {"status": -25204},
            "select_status": -25204,
        }
        try:
            text = spec_probes.routing_send_assign_stereo(
                {"life": sidecars, "lproj": "en",
                 "decl": setups.declaration("lpm-locale-campaign-mixer-saga")}, strip=1)
        finally:
            spec_probes.controls.select_send_stereo = saved
        self.assertEqual(json.loads(text), {
            "record_sha256": "kept-sha", "selected": "Stereo Output", "strip": 1})
        self.assertEqual(len(sidecars.kept), 1)

    def test_stereo_send_actuator_refuses_a_failed_measured_cleanup(self):
        saved = spec_probes.controls.select_send_stereo
        spec_probes.controls.select_send_stereo = lambda lproj, strip: {
            "strip": strip, "selected": "Stereo Output",
            "cause": "measured menu cleanup did not reach a clean screen",
        }
        try:
            with self.assertRaisesRegex(spec_probes.Unreadable, "cleanup"):
                spec_probes.routing_send_assign_stereo(
                    {"life": Sidecars(), "lproj": "en",
                     "decl": setups.declaration("lpm-locale-campaign-mixer-saga")}, strip=1)
        finally:
            spec_probes.controls.select_send_stereo = saved

    def test_routing_rejects_only_frontier_cuts_in_the_mixer(self):
        probes = spec_probes.live_probes
        nodes = [{"path": [0, 1], "AXRole": probes.AX_LAYOUT_ITEM, "read_errors": []},
                 {"path": [0, 1, 0], "AXRole": probes.AX_BUTTON, "AXHelp": "Output",
                  "AXDescription": "Stereo Output", "read_errors": []}]
        tree = {"nodes": nodes, "children_read_failures": []}
        raw = {"labels": {"output": "Output", "input": "Input", "send": "Send"},
               "walk": {"readable": True, "value": tree}}
        tree["frontier_truncations"] = [{"path": [1, 1], "children": 1}]
        self.assertEqual(probes.routing_slots_parse(raw)["read_failures"], 0)
        for errors in (["AXRole:-25204"], []):
            nodes.insert(0, {"path": [0, 0], "AXRole": "", "read_errors": errors})
            self.assertEqual(probes.routing_slots_parse(raw)["read_failures"], 1)
            nodes.pop(0)
        tree["frontier_truncations"] = [{"path": [0, 1, 0], "children": 1}]
        with self.assertRaisesRegex(spec_probes.Unreadable, "read failure"):
            spec_probes.routing_slots_of({"observation": probes.routing_slots_parse(raw)}, APPLE_ROWS)

    def test_send_menu_requires_attached_items_and_complete_open_submenus(self):
        controls = spec_probes.controls
        for fault in ("clean", "children", "role", "title", "enabled", "depth", "raised"):
            with self.subTest(fault=fault):
                ax = mock.Mock(app="app")
                tree = {"app": ["window"], "window": ["detached", "menu"],
                        "menu": ["chosen", "branch"], "branch": ["other"]}
                roles = {"window": "AXWindow", "menu": "AXMenu", "branch": "AXGroup"}

                def elements(node, key):
                    if node == "branch" and fault == "raised":
                        raise RuntimeError("menu read interrupted")
                    if node == "branch" and fault == "children":
                        return {"status": -25204, "elements": None}
                    return {"status": 0, "elements": tree.get(node, [])}

                def value(node, key):
                    if node == "other" and fault == key[2:].lower():
                        return {"status": -25204, "value": None}
                    return {"status": 0, "value": {"AXRole": roles.get(node, "AXMenuItem"),
                                                   "AXTitle": "Bus 12", "AXEnabled": True}[key]}

                ax.elements.side_effect = elements
                ax.value.side_effect = value
                with mock.patch.object(controls, "MENU_WALK_DEPTH", 1 if fault == "depth" else 14):
                    if fault == "clean":
                        count, items = controls._menu_items(ax, "menu")
                        self.assertEqual(count, 1)
                        self.assertEqual([item["element"] for item in items], ["chosen", "other"])
                    else:
                        with self.assertRaises(RuntimeError):
                            controls._menu_items(ax, "menu")

    def test_send_setup_uses_only_its_retained_empty_slot_and_new_mixer_menu(self):
        controls = spec_probes.controls
        resolve = controls.cfbridge.AX.element_at
        labels = {"output": "Output", "input": "Input", "send": "Send slot", "send_knob": "Level"}
        for select in (controls.select_send_bus, controls.select_send_stereo):
            for fault in ("clean", "opened_timeout", "ambiguous_timeout", "hard_error", "missing_role", "blank_role", "reorder", "initial_two", "fresh_two", "failed_press",
                          "foreign_menu", "preexisting", "swapped_menu", "two_menus", "duplicate", "timeout", "dirty",
                          "initial_occupied", "fresh_occupied", "initial_error", "fresh_error", "replaced"):
                with self.subTest(control=select.__name__, fault=fault):
                    tree = {"app": ["window", "other"], "window": ["mixer"], "mixer": ["first", "second"],
                            "first": ["output", "slot"], "second": ["output2", "slot2"],
                            "menu": ["chosen", "lower"], "foreign": ["unrelated"]}
                    roles = {"window": "AXWindow", "other": "AXWindow", "mixer": "AXLayoutArea",
                             "first": "AXLayoutItem", "second": "AXLayoutItem", "level": "AXSlider",
                             "menu": "AXMenu", "foreign": "AXMenu", "chosen": "AXMenuItem",
                             "lower": "AXMenuItem", "unrelated": "AXMenuItem"}
                    if fault == "preexisting":
                        tree["mixer"].append("menu")
                    bus = select is controls.select_send_bus
                    title = "Bus 12" if bus else "Stereo Output"
                    ax = mock.Mock(app="app", timeout_status=0)
                    ax.same.side_effect = lambda a, b: a == b
                    presses = []
                    walks = 0

                    def elements(node, key):
                        children = list(tree.get(node, []))
                        if node == "first":
                            phase = "initial" if walks == 1 else "fresh"
                            if fault == phase + "_two":
                                children.append("extra")
                            if fault == phase + "_occupied":
                                children.append("level")
                        return {"status": 0, "elements": children}

                    def value(node, key):
                        nonlocal walks
                        if node == "chosen" and key == "AXEnabled" and fault == "swapped_menu":
                            tree["mixer"][-1] = "foreign"
                        if node == "window" and key == "AXTitle":
                            walks += 1
                        if node == "other" and key == "AXTitle" and fault == "reorder" and walks == 1:
                            tree["mixer"] = ["second", "first"]
                        if node == "first" and key == "AXRole" and fault == "blank_role":
                            return {"status": -25212, "value": None}
                        if node == "first" and key == "AXRole" and fault == "missing_role":
                            return {"status": -25204, "value": None}
                        if node == "output" and key == "AXDescription" and fault == (
                                "initial_error" if walks == 1 else "fresh_error"):
                            return {"status": -25204, "value": None}
                        label = "Output" if node.startswith("output") else "Level" if node == "level" else "Send slot"
                        name = "Bus 2" if node == "lower" and fault != "duplicate" else title
                        return {"status": 0, "value": {"AXRole": roles.get(node, "AXButton"), "AXHelp": label,
                                "AXTitle": name, "AXDescription": label, "AXEnabled": True}[key]}

                    def press(node, action):
                        presses.append((node, action))
                        if node in ("slot", "slot2"):
                            if fault in ("failed_press", "foreign_menu"):
                                tree["other"] = ["foreign"]
                            elif fault in ("two_menus", "ambiguous_timeout"):
                                tree["mixer"] += ["menu", "foreign"]
                            elif fault not in ("timeout", "preexisting"):
                                tree["mixer"].append("menu")
                            if fault in ("failed_press", "opened_timeout", "ambiguous_timeout"):
                                return -25204
                            if fault == "hard_error":
                                return -25205
                        return 0

                    def at(path):
                        resolved = resolve(ax, path)
                        if fault == "replaced" and walks >= 2 and resolved["element"] == "slot":
                            resolved["element"] = "new"
                        return resolved

                    ax.elements.side_effect = elements
                    ax.value.side_effect = value
                    ax.perform.side_effect = press
                    ax.element_at.side_effect = at
                    dirt = [{"kind": "menu_open"}] if fault == "dirty" else []
                    with mock.patch.object(controls.probes, "_single_logic_pid",
                                           return_value={"readable": True, "value": 123}), \
                         mock.patch.object(controls.probes, "_labels", return_value=({}, labels)), \
                         mock.patch.object(controls.live_locale, "apple_row",
                                           return_value={"readable": True, "value": "Bus" if bus else title}), \
                         mock.patch.object(controls.cfbridge, "AX", return_value=ax), \
                         mock.patch.object(controls, "MENU_WAIT_S", 0), \
                         mock.patch.object(controls.screen, "settle_to_clean",
                                           return_value={"final": {"dirt": dirt}}) as settle:
                        record = select("en", 0)
                    expected = []
                    if fault in ("clean", "dirty", "opened_timeout", "ambiguous_timeout", "hard_error", "failed_press", "foreign_menu", "swapped_menu", "two_menus", "duplicate", "timeout"):
                        expected.append(("slot", "AXPress"))
                        settle.assert_called_once_with(timeout_s=8.0, max_escapes=0, pid=123)
                    if fault in ("clean", "dirty", "opened_timeout"):
                        expected.append(("chosen", "AXPress"))
                        self.assertEqual(record["selected"], title)
                    self.assertEqual(presses, expected)
                    ax.close.assert_called_once()
                    if not expected:
                        settle.assert_not_called()
                    if fault in ("clean", "opened_timeout"):
                        self.assertEqual(record["press"]["status"], -25204 if fault == "opened_timeout" else 0)
                        self.assertEqual(record["select_status"], 0)
                        self.assertNotIn("cause", record)
                    else:
                        self.assertIn("cause", record)
                    if fault == "dirty":
                        self.assertIn("cleanup", record["cause"])
                    if fault == "duplicate":
                        self.assertIn("not unique", record["cause"])
                    if fault in ("fresh_two", "fresh_occupied", "fresh_error", "replaced"):
                        self.assertEqual(walks, 2)


class MixerFixtureGateTests(PinnedRoutingRowsTestCase):

    def test_ambiguous_header_or_failed_read_refuses_the_mixer_fixture(self):
        fx = fixture.FIXTURES["locale_campaign_mixer"]
        for change in ({"matches": dict(arm=2, mute=1, solo=1)}, {"value_errors": {"mute": -25204}}):
            flags = flags_run()
            flags["observation"]["tracks"][1].update(change)
            reading = runner_live.gate_reading_of(fx, flags, None, routing_run(), "en")
            self.assertTrue(setups.gate_problems(setups.declaration("lpm-locale-campaign-mixer"), reading, reading))

    def test_campaign_track_sends_exclude_stereo_out_and_master(self):
        fx = fixture.FIXTURES["locale_campaign_mixer"]
        observed = routing_run(send_counts=[1] * 19 + [0, 0])
        reading = runner_live.gate_reading_of(fx, flags_run(), None, observed, "en")
        self.assertTrue(fixture.fingerprint_matches(fx, reading["fingerprint"]))
        reading["fingerprint"]["routing"]["send_counts"] = [1] * 21
        self.assertFalse(fixture.fingerprint_matches(fx, reading["fingerprint"]))

    def test_mixer_fixture_is_live_and_its_strip_count_is_gated(self):
        decl = setups.declaration("lpm-locale-campaign-mixer")
        life = runner_live.LiveLifecycle()
        self.assertEqual(life.fixture_problems(decl), [])
        reading = runner_live.gate_reading_of(
            fixture.FIXTURES[decl["live"]], flags_run(), None, routing_run(), "en")
        self.assertEqual(setups.gate_problems(decl, reading, reading), [])
        reading["fingerprint"]["mixer_strips"] = 20
        self.assertEqual(setups.gate_problems(decl, reading, reading),
                         ["20 Mixer strips, declared 21"])

    def test_mixer_fixture_gate_refuses_partial_or_wrong_routing_state(self):
        decl = setups.declaration("lpm-locale-campaign-mixer")
        fx = fixture.FIXTURES[decl["live"]]
        partial = runner_live.gate_reading_of(fx, flags_run(), None,
                                              routing_run(failures=9), "en")
        self.assertTrue(any("routing" in problem.lower() for problem in
                            setups.gate_problems(decl, partial, partial)))

        wrong = runner_live.gate_reading_of(
            fx, flags_run(), None,
            routing_run(outputs={}, inputs={}, occupied={1}, send_counts=[2] * 21), "en")
        problems = setups.gate_problems(decl, wrong, wrong)
        for field in ("occupied_strips", "send_counts", "inputs", "outputs"):
            self.assertTrue(any(problem.startswith(setups.ROUTING_FINGERPRINT_LABELS[field])
                                for problem in problems), (field, problems))

    def test_reset_fingerprint_requires_the_exact_declared_routing(self):
        fx = fixture.FIXTURES["locale_campaign_mixer"]
        exact = runner_live.gate_reading_of(fx, flags_run(), None, routing_run(), "en")
        self.assertTrue(fixture.fingerprint_matches(fx, exact["fingerprint"]))
        replacements = {"occupied_strips": [1], "send_counts": [], "inputs": [], "outputs": []}
        for field, replacement in replacements.items():
            wrong = json.loads(json.dumps(exact["fingerprint"]))
            wrong["routing"][field] = replacement
            self.assertFalse(fixture.fingerprint_matches(fx, wrong), field)


class RoutingAcceptanceTests(unittest.TestCase):

    @staticmethod
    def observation(step, value):
        return evidence_doc.make_observation(step, json.dumps(value, sort_keys=True))

    def send_row_and_values(self):
        spec_path = os.path.join(os.path.dirname(os.path.dirname(VERIFY)),
                                 "docs", "acceptance", "291.json")
        with open(spec_path, encoding="utf-8") as handle:
            row = next(row for row in json.load(handle)["rows"]
                       if row["id"] == "send-occupancy-is-not-an-edge")

        as_found = {"strip_count": 21, "occupied_strips": [],
                    "send_counts": [1] * 19 + [0, 0], "occupied_slots": [],
                    "inputs": [None, {"kind": "physical", "ports": [1]}] + [None] * 19,
                    "outputs": [{"kind": "stereo_output"}] * 19 + [None, None]}
        after = {"strip_count": 22, "occupied_strips": [1],
                 "send_counts": [2] * 20 + [0, 0], "occupied_slots": [[1, 1]],
                 "inputs": [None, {"kind": "physical", "ports": [1]}] + [None] * 20,
                 "product_edges": [],
                 "product_send_edges": [],
                 "outputs": [{"kind": "stereo_output"}] * 19 + [None, None, None]}
        reply = {"strips": {"witnesses": {"count": 22},
                              "rows": [{"strip_index": i, "send_slots": [
                                  {"ordinal": j, "state": ("occupied_unknown_destination"
                                   if [i, j] == [1, 1] else "observed_empty")}
                                  for j in range(n)]} for i, n in enumerate(after["send_counts"])]},
                 "routing": {"coverage": "partial", "graph": {"sends": {"state": "partial"}},
                             "edges": []}}
        baseline_reply = {"strips": {"witnesses": {"count": 21}, "rows": []},
                          "routing": {"coverage": "partial",
                                      "graph": {"sends": {"state": "partial"}}, "edges": []}}
        values = {"baseline_reply": baseline_reply, "as_found": as_found,
                  "mutate": {"selected": "Bus 256"}, "pre": after,
                  "reply": reply, "post": after, "undo": {"state": "A"},
                  "restored": as_found}
        return row, values

    def evaluate(self, row, values):
        run_row = {"observations": {
            step["as"]: self.observation(step, values[step["as"]])
            for step in row["steps"] + row["restore"]
        }}
        return engine.evaluate_row(row, run_row, "en")

    def test_send_ordinal_and_topology_are_independently_bound(self):
        row, values = self.send_row_and_values()
        self.assertEqual(self.evaluate(row, values)["verdict"], "PASS")
        for changed in ({"occupied_slots": [[1, 0]]}, {"inputs": []}, {"outputs": []}, {"send_counts": []}):
            with self.subTest(changed=changed):
                sample = {**values, "post": {**values["post"], **changed}}
                self.assertEqual(self.evaluate(row, sample)["verdict"], "FAIL")

    def test_census_rejects_partial_duplicate_or_invented_occupancy(self):
        for mutation in ("partial", "duplicate", "extra", "missing", "edge"):
            row, values = self.send_row_and_values()
            rows = values["reply"]["strips"]["rows"]
            if mutation == "partial":
                rows[:] = rows[1:2]
            elif mutation == "duplicate":
                rows[-1]["strip_index"] = 20
            elif mutation == "extra":
                rows[3]["send_slots"][0]["state"] = "occupied_unknown_destination"
            elif mutation == "missing":
                rows[2]["send_slots"].pop()
            else:
                edge = [{"kind": "main_output", "source": "mix_1", "destination": "bus_1"}]
                values["pre"]["product_edges"] = values["reply"]["routing"]["edges"] = edge
            with self.subTest(mutation=mutation):
                self.assertNotEqual(self.evaluate(row, values)["verdict"], "PASS")

    def test_physical_output_inverse_and_neighbors(self):
        row = json.loads((Path(VERIFY).parents[1] / "docs/acceptance/291.json").read_text())["rows"][0]
        pre = {**fixture.CAMPAIGN_MIXER_ROUTING, "occupied_slots": []}
        pair = {"kind": "physical", "ports": [3, 4]}
        post = {**pre, "outputs": list(pre["outputs"])}
        post["outputs"][1] = pair
        values = dict(as_found=pre, pre=pre, post=post, restored=pre, undo={},
                      baseline_reply=dict(write_attempted=False, changed=False,
                                          after={"kind": "stereo_output"}),
                      reply=dict(write_attempted=True, changed=True, after=pair))
        self.assertEqual(self.evaluate(row, values)["verdict"], "PASS")
        for name in ("post", "restored"):
            wrong = {**values[name], "outputs": list(values[name]["outputs"])}
            wrong["outputs"][2] = pair
            self.assertEqual(self.evaluate(row, {**values, name: wrong})["verdict"], "FAIL")
        for field in ("inputs", "send_counts", "occupied_slots"):
            corrupt = {**pre, field: [99]}
            sample = dict(values, pre=corrupt, post={**post, field: [99]}, restored=corrupt)
            self.assertNotEqual(self.evaluate(row, sample)["verdict"], "PASS")
        inverse = row["restore"][0]["call"]
        self.assertEqual(inverse["command"], "set_output_verified")
        self.assertEqual(inverse["params"], dict(track=1, destination=pre["outputs"][1], expected_current=pair))

    def test_send_undo_must_restore_the_original_send_topology(self):
        row, values = self.send_row_and_values()
        values["restored"] = {**values["restored"], "send_counts": [2] * 21}
        verdict = self.evaluate(row, values)
        self.assertEqual(verdict["verdict"], "FAIL", verdict)
        self.assertTrue(any("send_counts" in reason for reason in verdict["reasons"]), verdict)

    def test_inspect_reply_cannot_invent_a_send_edge_absent_from_product_state(self):
        row, values = self.send_row_and_values()
        values["reply"] = json.loads(json.dumps(values["reply"]))
        values["reply"]["routing"]["edges"] = [
            {"kind": "send", "source": "mix_1", "destination": "bus_1"}
        ]
        verdict = self.evaluate(row, values)
        self.assertEqual(verdict["verdict"], "FAIL", verdict)
        self.assertTrue(any("reply.routing.edges" in reason
                            for reason in verdict["reasons"]), verdict)


if __name__ == "__main__":
    unittest.main()
