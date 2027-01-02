#!/usr/bin/env python3
"""The parts of recipe_runner.py that need no Logic."""
import json, struct, tempfile, unittest
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import Mock, patch

import recipe_runner as R
import logic_live_ax as L

DUMPS = R.REPO / "docs/observations/evidence/2026-09-27-send-slot-strip-dumps-ko-KR-en-US.json"


class FastRunTests(unittest.TestCase):
    def test_owned_color_and_tempo_write_require_exact_delta_and_inverse(self):
        rows = {r["op"]:r for r in R.read_table()["recipes"]}
        for op, field, old, new in (("tracks.set_color_verified","color",9,81),
                                    ("project.set_tempo_event","tempo",120,120.1)):
            before = [dict(identity=i, **{field:old}) for i in range(4 if field=="color" else 1)]
            index = 2 if field=="color" else 0
            expected = [dict(r) for r in before]
            expected[index][field] = new
            inverse = {"color":old} if field=="color" else {"bpm":old}
            expect = R.fill(rows[op]["expect"], dict(expected_rows=expected, saved_inverse=inverse, new_bpm=new))
            reply = dict(state="A", verified=True, saved=True, write_attempted=True, inverse=inverse,
                         observed_color=new, observed=new)
            self.assertFalse(R.unmet(expect,before,expected,reply))
            for wrong in (before, expected[:-1], [dict(expected[0],identity=10)]+expected[1:]):
                self.assertTrue(R.unmet(expect,before,wrong,reply))
            self.assertTrue(R.unmet(expect,before,expected,dict(reply,inverse={})))

    def test_manifest_matches_each_host_row(self):
        sample = [dict(row_index=0,observed_label="Peak 1 Gain:",control_roles=["AXSlider"],control_values=[240])]
        param = dict(index=0,page=0,name="Peak 1 Gain",control_role="AXSlider")
        reply = dict(row_observation_count=1,row_observations=sample,parameters=[param],parameter_count=1)
        self.assertFalse(R.manifest_matches(sample,dict(reply,parameters=[])))
        for change in (dict(index=1),dict(name="wrong"),dict(control_role="AXCheckBox")):
            self.assertFalse(R.manifest_matches(sample,dict(reply,parameters=[dict(param,**change)])))
        self.assertTrue(R.manifest_matches(sample,reply))
        for change in (dict(control_values=[241]),dict(row_index=1),dict(observed_label="Peak 2 Gain:")):
            self.assertFalse(R.manifest_matches(sample,dict(reply,row_observations=[dict(sample[0],**change)])))
        self.assertFalse(R.manifest_matches(sample,dict(reply,row_observations=[])))

    def test_eq_rows_require_the_observed_band_and_matching_target(self):
        rows = {r["op"]:r for r in R.read_table()["recipes"]}
        for op, before, after in (("set_eq_band_verified",0,3),("apply_parameters_verified",0,-3),
                                  ("undo_parameters_verified",-3,0)):
            row = rows["plugins."+op]
            reply = dict(state="A",verified=True,observed_display="+3.0 dB",write_attempted=True,
                         target_identity=dict(plugin_id="logic.stock.effect.channel_eq",insert=0,track_index=0))
            expect = row["expect"]
            def snapshot(value):
                return {"Peak 1 Gain":[240+10*value,f"{value} dB"]}
            wrong = snapshot(after+1)
            before,after = snapshot(before),snapshot(after)
            self.assertFalse(R.unmet(expect,before,after,reply))
            self.assertTrue(R.unmet(expect,before,wrong,reply))
            self.assertTrue(R.unmet(expect,after,after,reply))
            reply["target_identity"]["insert"]=1
            self.assertTrue(R.unmet(expect,before,after,reply))
        params = R.eq_reference()
        self.assertEqual({p["position"] for p in params},set(range(1,43))-{39})
        controls = {k:[v=="On",v] for k,v in R.eq_defaults(params).items()}
        self.assertTrue(R.eq_parameters(params,controls))
        for change in (dict(param="invented"),dict(position=39),dict(control=.1),dict(display="unknown"),dict(value=17),dict(unit="Hz"),dict(param_key="wrong")):
            self.assertFalse(R.eq_parameters(params[:-1]+[dict(params[-1],**change)],controls))
        self.assertFalse(R.eq_parameters(params[:-1],controls))
        self.assertFalse(R.eq_parameters(params,dict(controls, **{"Peak 2 Gain":[270,"3 dB"]})))

    def test_eq_ordinal_and_peers(self):
        fields = {k:dict(read_status="read",display_read_status="read",observed_raw=1,observed_display="1")
                  for k in ("gain","frequency","enabled","slope","q")}
        bands = [dict(band=i,name=n,filter_role=r,**fields) for i,(n,r) in enumerate(R.EQ_BANDS,1)]
        self.assertEqual(len(R.eq_bands(bands)),32)
        for change in (dict(name="Peak 2"),dict(filter_role="parametric2")):
            self.assertIsNone(R.eq_bands(bands[:2]+[dict(bands[2],**change)]+bands[3:]))
        before = {"Peak 1 Gain":[240,"0 dB"],"Peak 2 Gain":[240,"0 dB"]}
        after = dict(before, **{"Peak 1 Gain":[270,"3 dB"]})
        self.assertTrue(R.eq_change(before,after,[0,3]))
        self.assertFalse(R.eq_change(dict(before,other=[1]),dict(after,other=[2]),[0,3]))
        self.assertFalse(R.eq_change(before,dict(after, **{"Peak 2 Gain":[270,"3 dB"]}),[0,3]))

    def test_positives_require_direct_evidence(self):
        rows = {r["op"]:r for r in R.read_table()["recipes"]}
        def good(op,b,a,reply):
            return not R.unmet(rows[op]["expect"],b,a,reply)
        refresh = dict(operation="system.refresh_cache",source="ax_fallback_poller",changed_sections=["tracks"],refreshed=True)
        prior = dict(epoch=1,observed=10,revision=2,mute=True,ax=True,fresh=True)
        after = dict(prior,observed=11,revision=3)
        self.assertTrue(good("system.refresh_cache",prior,after,refresh))
        for bad in (prior,dict(after,observed=10),dict(after,ax=False),dict(after,fresh=False),dict(after,epoch=2)):
            self.assertFalse(good("system.refresh_cache",prior,bad,refresh))
        for change in (dict(refreshed=False),dict(changed_sections=[])):
            self.assertFalse(good("system.refresh_cache",prior,after,dict(refresh,**change)))
        self.assertTrue(good("project.audit",{}, {},dict(project={},findings=[])))
        self.assertFalse(good("project.audit",{}, {},dict(project={},findings=[dict(id="export_blocked_by_modal_dialog")])))
        def windows(*titles):
            return [dict(id=i,title=t) for i,t in enumerate(titles)]
        self.assertTrue(good("edit.toggle_step_input",windows("Tracks"),windows("Tracks","스텝 입력 키보드"),{}))
        self.assertFalse(good("edit.toggle_step_input",windows("Tracks"),windows("Tracks","Mixer"),{}))
        self.assertFalse(good("edit.toggle_step_input",windows("Tracks"),windows("Other","Step Input Keyboard"),{}))
        source = [(3,"A","Region starts at 1 bar and ends at 2 bars , MIDI region")]
        copied = (3,"A","Region starts at 5 bars and ends at 6 bars , MIDI region")
        self.assertTrue(R.pasted(source,source+[copied]))
        for bad in ((2,"A",copied[2]),(3,"B",copied[2]),(3,"A",copied[2].replace("5","4"))):
            self.assertFalse(R.pasted(source,source+[bad]))

    def test_same_title_does_not_restore_another_window(self):
        it = R.Live.__new__(R.Live)
        it.app = Mock(return_value="app")
        windows = iter([["original"],["original","keyboard"],["replacement"]])
        it.get = lambda w,k: next(windows) if k=="AXWindows" else ("Step Input Keyboard" if w=="keyboard" else "Tracks")
        first = it.read_windows()
        self.assertTrue(R.keyboard_opened(first,it.read_windows()))
        self.assertNotEqual(first,it.read_windows())

    def test_refresh_negative_compares_state_across_polls(self):
        before = dict(revision=2,observed=10,epoch=1,ax=False,mute=False,fresh=True)
        later = dict(before,revision=3,observed=11)
        self.assertTrue(R.negative_unchanged("refresh",before,later))
        for key in ("epoch","ax","mute"):
            self.assertFalse(R.negative_unchanged("refresh",before,dict(later,**{key:2})))
        self.assertFalse(R.negative_unchanged("refresh",before,dict(later,revision=1)))

    def test_saved_color_keeps_inventory(self):
        from unittest.mock import patch
        it = R.Live.__new__(R.Live)
        it.copy = Path("/fixture")
        def rows(_,inventory):
            inventory.append(next(routes))
            return [{"name":"A","color":9}]
        routes = iter(["bus1","bus2"])
        with patch("probe_970.document",return_value=False),patch("probe_970.snapshot",return_value=(0,1)),patch("probe_970.saved_rows",rows):
            self.assertNotEqual(it.read_saved_colors(),it.read_saved_colors())
        def colored(_,inventory):       # the track's own object carries its colour too
            color = next(colors)
            inventory.append((96,(b"\x01","A",color)))
            return [{"name":"A","color":color,"uuid":"01"}]
        colors = iter([9,81])
        with patch("probe_970.document",return_value=False),patch("probe_970.snapshot",return_value=(0,1)),patch("probe_970.saved_rows",colored):
            first, second = it.read_saved_colors(), it.read_saved_colors()
        self.assertEqual(first["inventory"],second["inventory"])
        self.assertNotEqual(first["rows"],second["rows"])

    def test_stopped_logic_is_an_observed_negative(self):
        for op, reply, error in (
                ("system.permissions",dict(automation_logic_pro="not_verifiable",all_granted=None,
                    text="Automation (Logic Pro): NOT VERIFIABLE (Logic Pro not running)"),False),
                ("system.health",dict(logic_pro_running=False,logic_pro_has_document=False),False),
                ("project.is_running",dict(value=False),False),
                ("edit.toggle_step_input",dict(state="C",error="unsupported_state",operation="edit.toggle_step_input",
                    write_attempted=False,dialog_presence_reason="app_root_unresolvable",
                    refusal_names_an_actual_dialog=False),True)):
            self.assertTrue(R.stopped_negative(op,reply,error))
            self.assertFalse(R.stopped_negative(op,{},error))
            self.assertFalse(R.stopped_negative(op,reply,not error))
        self.assertFalse(R.stopped_negative("system.permissions",
            dict(automation_logic_pro="denied",all_granted=False,text="denied"),False))

    def test_cache_refuses_credit_when_a_modal_blocks_the_poll(self):
        row = dict(op="system.refresh_cache")
        reply = dict(operation=row["op"],refreshed=False,changed_sections=[],source="ax_fallback_poller")
        self.assertTrue(R.modal_refusal(row,reply))
        self.assertFalse(R.modal_refusal(row,dict(reply,refreshed=True)))
        self.assertFalse(R.modal_refusal(row,dict(reply,changed_sections=["tracks"])))

    def test_cleanup_plan_must_observe_and_then_lose_the_duplicate(self):
        step = dict(id="rename_duplicate_recipepair_0_1",target_identifier="tracks:0,1",tool="logic_tracks",
                    command="rename",supported_by_current_tools=True,mutates_project=True)
        self.assertTrue(R.cleanup_pair([step], True))
        self.assertFalse(R.cleanup_pair([step], False))
        self.assertTrue(R.cleanup_pair([], False))
        self.assertFalse(R.cleanup_pair([], True))
        self.assertFalse(R.cleanup_pair([dict(step,target_identifier="tracks:0,2")], True))

    def test_handler_negatives_are_bound_to_the_observed_state(self):
        rows = {r["op"]:r for r in R.read_table()["recipes"]}
        for op, reply, error in (
                ("navigate.zoom_to_fit",dict(operation="nav.zoom_to_fit", state="C", error="element_not_found",write_attempted=False), True),
                ("navigate.capture_markers",dict(operation="nav.capture_markers",state="C",error="readback_unavailable",write_attempted=False),True),
                ("edit.read_chords",dict(operation="chord.read",state="C",error="element_not_found",hint="The project window could not be verified."),True),
                ("project.get_regions",dict(state="C",operation="region.get_regions",error="channels_exhausted",last_error="Cannot locate Logic Pro main window"),True),
                ("system.dialog_state",dict(operation="system.dialog_state",state="A",open=False,write_attempted=False),False),
                ("project.launch",dict(text="Logic Pro is already running"),False)):
            self.assertFalse(R.parser_only(rows[op]))
            self.assertTrue(R.handler_negative(op,reply,error))
            self.assertFalse(R.handler_negative(op,reply,not error))
            self.assertFalse(R.handler_negative(op,dict(error="invalid_params"),error))
            self.assertFalse(R.handler_negative(op,dict(reply,write_attempted=True),error))
        finding = dict(id="export_blocked_by_modal_dialog",severity="blocker",provenance="ax_live",
                       evidence=dict(values=["blocking_dialog_present=true"]))
        self.assertTrue(R.modal_refusal(rows["project.audit"],dict(findings=[finding])))
        self.assertFalse(R.modal_refusal(rows["project.audit"],dict(findings=[])))

    def test_edit_modal_requires_the_handler_and_an_actual_blocker(self):
        for op in ("edit.undo","edit.redo","edit.paste","edit.select_all"):
            row = next(r for r in R.read_table()["recipes"] if r["op"]==op)
            self.assertFalse(R.parser_only(row))
            reply = dict(operation=op,error="unsupported_state",state="C",write_attempted=False,
                         hint=op+" sent nothing: a dialog is open in Logic")
            self.assertTrue(R.modal_refusal(row,reply))
            for change in (dict(operation="edit.cut"),dict(hint=""),dict(write_attempted=True)):
                self.assertFalse(R.modal_refusal(row,dict(reply,**change)))
            shared = dict(operation=op,error="unsupported_state",write_attempted=False,
                          failure_stage="preflight_blocking_dialog",refusal_names_an_actual_dialog=True)
            self.assertTrue(R.modal_refusal(row,shared))
            for change in (dict(operation="edit.cut"),dict(refusal_names_an_actual_dialog=False)):
                self.assertFalse(R.modal_refusal(row,dict(shared,**change)))

    def test_unreadable_session_baseline_never_opens_a_project(self):
        args = SimpleNamespace(binary="test", behind=False, typing=False, limit=600, release=False)
        it = Mock(server=None, listener=None, typist=None)
        with patch.object(R, "Live", return_value=it), patch.object(R.signal, "alarm"), \
                patch.object(R.signal, "signal"), patch.object(R.subprocess, "run", return_value=Mock(stdout="")), \
                patch.object(R.shutil, "copytree", side_effect=AssertionError("unproved session")):
            with self.assertRaises(SystemExit):
                R.session(args, Path("/tmp/test"), [], {}, {})

    def test_unreadable_document_count_is_not_empty(self):
        it = R.Live.__new__(R.Live)
        it.osa = Mock(side_effect=["0", ""])
        self.assertEqual(it.read_document_count(), 0)
        with self.assertRaises(RuntimeError):
            it.read_document_count()

    def test_recovery_only_closes_individually_owned_paths(self):
        it = R.Live.__new__(R.Live)
        it.out, it.created_document = Path("/tmp/run"), None
        it.owned_documents = {"/tmp/run/Recipes.logicx", "/tmp/run/Second.logicx"}
        for foreign in ("missing value", "/tmp/run/Other.logicx", "/tmp/run/Saved.logicx", ""):
            it.osa = Mock(return_value=foreign)
            it.read_document_count = Mock(return_value=1)
            with self.assertRaises(RuntimeError):
                it.close_own()
            self.assertEqual(len(it.osa.call_args_list), 1)
        it.osa = Mock(return_value=", ".join(sorted(it.owned_documents)))
        it.read_document_count = Mock(side_effect=[2,0])
        it.close_own()
        self.assertEqual([c.args[0] for c in it.osa.call_args_list[1:]],
                         [f'close (first document whose path is "{p}") saving no' for p in sorted(it.owned_documents)])

    def test_standalone_live_probe_closes_only_its_declared_copy(self):
        it = R.Live.__new__(R.Live)
        it.copy = Path("/tmp/run/Probe.logicx")
        it.created_document, it.owned_documents = None, set()
        it.osa, it.read_document_count = Mock(return_value=str(it.copy)), Mock(side_effect=[1,0])
        it.close_own()
        it.osa.assert_called_with('close (first document whose path is "/tmp/run/Probe.logicx") saving no')

    def test_region_event_partial_oracle_is_excluded(self):
        rows = R.read_table()["recipes"]
        self.assertNotIn("midi.read_region_events", [r["op"] for r in R.select_rows(rows, None, True)])
        self.assertIn("midi.read_region_events", [r["op"] for r in rows])
        entry, = [e for e in json.loads(R.LIST.read_text())["entries"] if e["operation"] == "midi.read_region_events"]
        self.assertEqual(entry["reason"], "semantic_validator_unavailable")

    def test_mixer_must_be_in_the_fixture_window(self):
        it = R.Live.__new__(R.Live)
        it.copy = Path("/tmp/Recipes.logicx")
        it.app, it.window = Mock(return_value="app"), Mock(return_value="fixture")
        it.project_mixers = lambda w: [w+" mixer"]
        attrs = {"AXWindows":["foreign","fixture"],"AXDocument":it.copy.as_uri()}
        it.get = lambda e,k: attrs[k]
        self.assertEqual(it.mixer_area(), "fixture mixer")
        attrs["AXDocument"] = "file:///tmp/Other.logicx"
        with self.assertRaises(RuntimeError):
            it.mixer_area()

    def test_bus_setup_only_chooses_a_new_menu_on_the_held_strip(self):
        for fault in ("none","existing","moved","wrong_strip","replaced","wrong_owner","foreign","missing_leaf","late_ack",
                      "no_frame","no_menu","input_error","send_error","error_wrong_owner","note_error"):
            with self.subTest(fault=fault):
                it = R.Live.__new__(R.Live)
                it.ax, it.L, it.note = Mock(), L, Mock()
                send = fault == "send_error"
                it.mixer_area, it.window = Mock(return_value="area"),Mock(return_value="fixture")
                it.app, it.front = Mock(return_value="app"),Mock(return_value="com.apple.logic10")
                it.copy = Path("/tmp/Recipes.logicx")
                it.osa, it.read_document_count = Mock(return_value=str(it.copy)), Mock(return_value=1)
                it.names = dict(track0="Audio")
                it.read_population = Mock(return_value=dict(names=["Audio"], strips=["Audio","B"],
                                             pairs=[int(fault=="wrong_strip")], elements=["old" if fault=="replaced" else "strip","other"]))
                it.named_strips = Mock(return_value=[("Audio","strip"),("B","other")])
                it.target_strip = Mock(return_value=("strip",dict(input=None,sends=[]),["Audio","B"]))
                it.slot_kinds = Mock(return_value=["send" if send else "input"])
                it.overlays = Mock(return_value=["menu"] if fault=="existing" else [])
                it.settle = Mock(return_value=dict(kind="bus",number=5))
                if send:
                    it.settle.side_effect = [[[dict(kind="bus", number=5), False]], ["Audio", "B", "Aux"]]
                    it.bind_bus_output = Mock()
                tree = {"area":["strip","other"],"strip":["button"],"menu":["parent"],"parent":["leaf"]}
                if fault=="existing": tree["area"].append("menu")
                it.ax.children = lambda e: tree.get(e,[])
                it.ax.walk = lambda e,d: [] if fault=="missing_leaf" else [("leaf",1)]
                def press(e, action):
                    if e=="button":
                        if fault == "no_menu": return 0
                        tree["area"].append("menu")
                        if fault in ("send_error","input_error","error_wrong_owner"): return -25204
                        if fault=="moved": tree["strip"].clear()
                        return -25204 if fault in ("late_ack", "missing_leaf") else 0
                    if (e, action)==("menu","AXCancel"):
                        tree["area"].remove("menu")
                    return 0
                it.ax.perform.side_effect = press
                it.ax.frame = lambda e: (500,500,80,80) if e=="menu" and fault.endswith("wrong_owner") else (1,1,20,20)
                if fault=="no_frame": it.ax.frame = Mock(return_value=None)
                def get(e,k):
                    if k=="AXMainWindow": return "foreign" if fault=="foreign" else "fixture"
                    if k=="AXRole": return {"button":"AXButton","menu":"AXMenu","leaf":"AXMenuItem"}.get(e,"AXLayoutItem")
                    if k=="AXParent": return {"menu":"area","button":"strip","strip":"area"}.get(e)
                    if k=="AXTitle": return "Bus" if e=="parent" else "Bus 5"
                it.get = get
                success = fault in ("none","input_error","send_error","late_ack")
                if success:
                    it.prepare_bus_input(send=send)
                    if send:
                        it.bind_bus_output.assert_called_once_with("Aux", 5)
                    if fault != "none":
                        evidence = it.note.call_args.kwargs["bus_open"]
                        self.assertEqual(evidence["press_status"], -25204)
                        self.assertEqual(evidence["menu_frames"], [(1,1,20,20)])
                elif fault=="no_menu":
                    it.popup_windows = Mock(return_value=[])
                    with patch.object(R,"wait_for",side_effect=lambda read,ready,limit: read()):
                        with self.assertRaisesRegex(RuntimeError, r"press_status.*0.*menu_frames.*\[\]"):
                            it.prepare_bus_input()
                elif fault=="no_frame":
                    with self.assertRaisesRegex(RuntimeError, "unreadable.*frame"):
                        it.prepare_bus_input()
                elif fault in ("missing_leaf", "note_error"):
                    if fault == "note_error":
                        it.note.side_effect = RuntimeError("diagnostic failed")
                    with self.assertRaises((RuntimeError, ValueError)):
                        it.prepare_bus_input()
                    self.assertNotIn("menu", tree["area"])
                    it.ax.perform.assert_called_with("menu", "AXCancel")
                else:
                    with self.assertRaises(RuntimeError):
                        it.prepare_bus_input()
                presses = [c.args[0] for c in it.ax.perform.call_args_list if c.args[1]=="AXPress"]
                self.assertEqual(presses, ["button","leaf"] if success else
                                 ["button"] if fault in ("moved","wrong_owner","no_menu","error_wrong_owner","missing_leaf","note_error") else [])

    def test_quantize_campaign_by_locale(self):
        table = R.read_table()
        rows = [r for r in table["recipes"] if r["op"] == "edit.quantize"]
        keys = R.recipe_fingerprints(rows, table["states"])
        base, = [r for r in rows if "case" not in r]
        self.assertEqual(base["params"]["value"], "1/4")
        with tempfile.TemporaryDirectory() as folder:
            for locale in R.LOCALES:
                due = R.select_rows(rows, None, False, locale)
                self.assertIn(base, due)
                if locale in ("en-US", "ko-KR"):
                    self.assertEqual([r["params"]["value"] for r in due],
                                     ["1/16T","1/8T","1/4T","1/64","1/32","1/16","1/8","1/2","1/1","1/4"])
                else:
                    self.assertEqual([r.get("case") for r in due], ["grid-labels", None])
                selected = list(map(R.row_key, due))
                provisional = dict(locale=locale, selected=list(keys), fingerprints=keys.copy(),
                                   results=dict.fromkeys(keys, "not run"))
                self.assertEqual(R.observed_rows(rows, provisional), due)
                self.assertEqual(list(provisional["results"]), selected)
                self.assertEqual(list(provisional["fingerprints"]), selected)
                report = dict(mode="front", locale=locale, complete=True, sha256="digest",
                              selected=selected, results=dict.fromkeys(selected,"pass"),
                              fingerprints={k: keys[k] for k in selected})
                path = Path(folder) / locale / "results.json"
                path.parent.mkdir()
                path.write_text(json.dumps(report))
                self.assertEqual(R.remaining_rows(folder,locale,"digest","front",rows,keys), [])
            self.assertIn("edit.quantize", R.eligible(folder,"digest"))
            report["results"]["edit.quantize[grid-labels]"] = "fail"
            path.write_text(json.dumps(report))
            self.assertNotIn("edit.quantize", R.eligible(folder,"digest"))
            self.assertEqual(R.remaining_rows(folder,locale,"digest","front",rows,keys), due[:1])
            changed = dict(rows[0], locales=["ko-KR"])
            new = R.recipe_fingerprints([changed], table["states"])
            self.assertEqual(R.remaining_rows(folder,"ko-KR","digest","front",[changed],new), [changed])
        for bad in ([], None, "en-US", ["en"], ["ko-KR","ko-KR"]):
            with self.assertRaises(ValueError):
                R.select_rows([dict(rows[0], locales=bad)], None, False, "ko-KR")
        self.assertEqual(R.select_rows(rows, "edit.quantize[1/2]", False, "de-DE"), [])

    def test_grid_menu_once_and_closed_even_on_bad_labels(self):
        it = R.Live.__new__(R.Live)
        it.labels = json.loads(R.LEDGER.read_text())["labels"]
        it.ax, it.app, it.window = Mock(), Mock(return_value="app"), Mock(return_value="window")
        it.ax.walk.return_value = []
        it.note, it.overlays = Mock(), Mock(return_value=[])
        it.ui_strings = Mock(return_value={"Make Groove Template": "Groove-Template erzeugen"})
        titles = [it.labels["quantizeGrid" + suffix]["variants"][0] for suffix in R.GRID_LABELS]
        self.assertEqual({"quantizeGrid" + suffix for suffix in R.GRID_LABELS},
                         {key for key in it.labels if key.startswith("quantizeGrid")} - {"quantizeGridQuarterNote"})
        self.assertEqual(len(set(titles)), 9)
        for fault in ("ok","missing","duplicate","disabled","wrong mark","wrong id"):
            opened, actions = [], []
            items = ["off","separator","Groove-Template erzeugen"] + titles + (titles[:1] if fault == "duplicate" else [])
            if fault == "missing":
                items.pop()
            def perform(element, action):
                actions.append((element,action))
                opened[:] = ["menu"] if action == "AXPress" else []
            def get(e, key):
                title = "" if e == "separator" else e
                return dict(AXRole="AXMenu" if e == "menu" else "AXMenuItem", AXTitle=title,
                            AXIdentifier="wrong" if fault == "wrong id" and e == titles[0]
                            else "Make Groove Template" if e == "Groove-Template erzeugen" else title,
                            AXEnabled=e != "separator" and not (e == titles[0] and fault == "disabled"),
                            AXMenuItemMarkChar=e == "off" and fault != "wrong mark").get(key)
            it.get, it.ax.perform = get, perform
            it.ax.children = lambda e: items if e == "menu" else opened.copy() if e == "app" else []
            if fault == "ok":
                it.check_grid_menu("inspector","grid","off")
            else:
                with self.assertRaises(RuntimeError):
                    it.check_grid_menu("inspector","grid","off")
            self.assertEqual(actions, [("grid","AXPress"),("menu","AXCancel")])

    def test_the_surface_question_is_answered_in_ten_languages_for_our_name_only(self):
        from logic_live_ax import matches
        from probe_299 import connect_index
        # Each language's own quotes, the names in its order; "Don't Connect" stands first as in German.
        for text, no, yes in (("OSC app “TouchOSC” on “%s” wants to connect to Logic Pro.", "Don’t connect", "Connect"),
                              ("L’app OSC «\xa0TouchOSC\xa0» sur «\xa0%s\xa0» veut se connecter à Logic\xa0Pro.", "Ne pas connecter", "Connecter"),
                              ("Die OSC-App „TouchOSC“ auf „%s“ möchte die Verbindung zu Logic Pro herstellen.", "Nicht verbinden", "Verbinden"),
                              ("L’app OSC TouchOSC su “%s” vuole connettersi a Logic Pro.", "Non connettere", "Connetti"),
                              ("「%s」上的 OSC App「TouchOSC」想要連接 Logic Pro。", "不要連接", "連接"),
                              ("‘%s’의 OSC 앱 ‘TouchOSC’이(가) Logic\xa0Pro에 연결하려고 합니다.", "연결하지 않음", "연결")):
            for name, index in (("LogicProMCP", 1), ("iPad", None)):
                row = dict(role="AXDialog", title="", text=[text % name], buttons=[no, yes])
                self.assertEqual(connect_index(row, matches), index)

    def test_case_selection_resume_and_promotion(self):
        rows = R.select_rows(R.read_table()["recipes"], "mixer.set_volume[return],mixer.set_volume[stereo]", False)
        a, b = map(R.row_key, rows)
        self.assertEqual(R.select_rows(rows, b, False), rows[1:])
        with self.assertRaises(SystemExit):
            R.select_rows(rows + rows, None, False)
        it, results = Mock(behind=False, surface_on=False), {}
        it.row.side_effect = [([], [], 0, -6), (["wrong strip"], [], 0, 0)]
        R.run_rows(it, rows, {}, results)
        self.assertEqual(results, {a:"pass", b:"fail"})
        keys = R.recipe_fingerprints(rows, R.read_table()["states"])
        self.assertNotEqual(keys[a], keys[b])
        with tempfile.TemporaryDirectory() as folder:
            for locale in R.LOCALES:
                path = Path(folder) / locale / "results.json"
                path.parent.mkdir()
                report = dict(mode="front", locale=locale, sha256="digest", complete=True,
                              selected=[a,b], results={a:"pass", b:"pass"}, fingerprints=keys)
                path.write_text(json.dumps(report))
            self.assertIn("mixer.set_volume", R.eligible(folder, "digest"))
            report["results"][b] = "fail"
            path.write_text(json.dumps(report))
            self.assertNotIn("mixer.set_volume", R.eligible(folder, "digest"))
            self.assertEqual(R.remaining_rows(folder, locale, "digest", "front", rows, keys), rows[1:])

    def test_new_cases_require_exact_independent_results(self):
        rows = {R.row_key(r): r for r in R.read_table()["recipes"] if "case" in r}
        self.assertEqual(len(rows), 23)
        self.assertTrue(all(r["gate"] is False for r in rows.values()))
        self.assertEqual(len([r for r in rows.values() if r["op"] == "edit.quantize"]), 10)
        for key, bindings, before, good, bad in (
                ("edit.quantize[1/8T]", {}, [[32.2,60,100,.6],[33.33,64,90,.6]],
                 [[32.333,60,100,.6],[33.333,64,90,.6]], [[32,60,100,.6],[33,64,90,.6]]),
                ("tracks.solo[2set]", dict(korean="ko"), [False,"ko"], [True,"ko"], [True,"other"]),
                ("mixer.set_volume[stereo]", dict(master_before=0), [0,0], [-3,0], [-3,-3]),
                ("project.close[saving_no]", {}, [0], [], [0])):
            expect = R.fill(rows[key]["expect"], bindings)
            self.assertFalse(R.unmet(expect, before, good, {}))
            self.assertTrue(R.unmet(expect, before, bad, {}))

    def test_dirty_quit_only_in_probe_and_restart_proves_each_choice(self):
        import probe_1697
        self.assertEqual([R.row_key(r) for r in R.read_table()["recipes"] if r["op"] == "project.quit"],
                         ["project.quit"])
        self.assertEqual(list(map(R.row_key, probe_1697.QUIT)), ["project.quit[saving_yes]", "project.quit[saving_no]"])
        for row in probe_1697.QUIT:
            yes = row["params"]["saving"] == "yes"
            for correct in (True, False):
                with tempfile.TemporaryDirectory() as folder, patch.object(R.subprocess, "run") as native:
                    it = Mock(out=Path(folder), behind=False, typing=False, owned_documents=set(), apart=True)
                    it.fixture = it.out / "fixture"
                    it.fixture.mkdir()
                    second = str(it.out / ("project.quit-" + row["case"] + ".logicx"))
                    it.osa.side_effect = lambda query: "true" if "modified" in query else second
                    it.read_document_count.return_value = 1
                    it.read_logic_running.return_value = False
                    it.read_mutes.side_effect = [[], [0]]
                    it.read_reopened_mutes.return_value = [0] if yes == correct else []
                    it.whole.side_effect = ["clean", "dirty", "dirty", "dirty" if yes else "clean"]
                    it.call.side_effect = [({"error":"unsupported_state","write_attempted":False}, True),
                                           ({"state":"A"}, False)]
                    wrong, lost, _, _ = R.Live.saving_row(it, row)
                    self.assertEqual(bool(wrong or lost), not correct)
                    self.assertFalse(it.apart)
                    self.assertEqual([c.args for c in it.call.call_args_list],
                                     [("project.quit", dict(confirmed=True)), ("project.quit", row["params"])])
                    it.read_logic_running.assert_called_once()
                    self.assertEqual([c.args[0] for c in native.call_args_list],
                                     [["open", "-b", "com.apple.logic10", second]] * 2)
                    it.recover.assert_called_once()

    def test_dirty_quit_lost_reply_still_restarts_logic(self):
        import probe_1697
        it = Mock(behind=False)
        it.saving_row.side_effect = TimeoutError()
        it.read_logic_running.return_value = False
        with self.assertRaises(TimeoutError):
            R.Live.row(it, probe_1697.QUIT[0], {})
        it.recover.assert_called_once()

    def test_korean_source_restored_on_failure_and_stop_even_during_restore(self):
        for interrupt in ("none", "setup", "body", "restore", "error"):
            it = R.Live.__new__(R.Live)
            source = Mock(active="old")
            source.current.side_effect = lambda: source.active
            it.L = SimpleNamespace(Source=lambda: source, KOREAN_2SET="ko")
            it.names = {}
            def select(target):
                source.active = target
                if (target, interrupt) in (("ko", "setup"), ("old", "restore")):
                    it.stop(R.signal.SIGTERM, None)
            source.runtime.select_source_id.side_effect = select
            def exercise():
                with it.korean_input():
                    self.assertEqual(source.active, "ko")
                    if interrupt == "body":
                        it.stop(R.signal.SIGINT, None)
                    if interrupt == "error":
                        raise ValueError("failed reading")
            if interrupt == "none":
                exercise()
            else:
                with self.assertRaises(ValueError if interrupt == "error" else SystemExit):
                    exercise()
            self.assertEqual(source.active, "old")

    def test_automation_requires_unique_readable_toolbar_button(self):
        it = R.Live.__new__(R.Live)
        it.L, it.ax, it.window = L, Mock(), Mock()
        box = dict(AXRole="AXCheckBox", AXSubrole="AXSegment", AXHelp="오토메이션 보기/가리기   A")
        it.get = lambda element, key: element.get(key)
        for value in (0, 1):
            box["AXValue"] = value
            it.ax.walk.return_value = [(box, 3), (dict(box, AXHelp="Other"), 3)]
            self.assertIs(it.read_automation_visible(), bool(value))
        for boxes in ([], [box, box], [dict(box, AXValue=None)]):
            it.ax.walk.return_value = [(b, 3) for b in boxes]
            with self.assertRaises(ValueError):
                it.read_automation_visible()

    def test_adjacent_return_and_editor_share_after_inverse_only(self):
        rows = {R.row_key(r): r for r in R.read_table()["recipes"]}
        for first, last in (("navigate.toggle_view[step_editor]", "navigate.toggle_view[score]"),
                            ("mixer.set_volume[return]", "mixer.set_pan[return]")):
            a, b = rows[first], rows[last]
            self.assertTrue(R.can_share(a, b))
            self.assertFalse(R.can_share(b, a))
            self.assertFalse(R.can_share(dict(a, undo=[]), b))
            self.assertFalse(R.can_share(a, dict(b, state="tracks")))

    def test_shared_return_requires_same_route_and_one_verified_removal(self):
        rows = [r for r in R.read_table()["recipes"] if r.get("case") == "return"]
        clean = [["Track"], [], None]
        def route(bus):
            source = dict(kind="bus", number=bus)
            return [["Track", "Recipe return"], [[source, False]], source]
        for changed in (False, True):
            it = R.Live.__new__(R.Live)
            it.behind = it.typing = False
            it.names, it.pinned_document = {}, None
            it.note, it.cleanup, it.overlays = Mock(), Mock(), Mock(return_value=[])
            it.whole = Mock(return_value=dict(tracks=[], regions=[], mixer=True))
            it.window_evidence, it.steps = Mock(return_value={}), Mock()
            it.mix_name, it.reference = Mock(return_value="Recipe return"), Mock(return_value="mix_ref")
            it.read_aux_setup = Mock(side_effect=[route(5), route(5), route(6 if changed else 5), clean])
            it.read = Mock(side_effect=lambda what: clean if what == "aux_setup" else 0)
            it.settle = Mock(side_effect=[-6, 0, -.5, 0])
            it.recipe_call = Mock(return_value=({"state":"A"}, False))
            it.call = Mock(return_value=({}, True))
            results = {}
            R.run_rows(it, rows, {}, results)
            self.assertEqual(results, dict.fromkeys(map(R.row_key, rows), "fail" if changed else "pass"))
            self.assertEqual(it.recipe_call.call_count, 1 if changed else 2)
            if not changed:
                self.assertEqual([c.args[0][0].get("use") or c.args[0][0]["call"]
                                  for c in it.steps.call_args_list if c.args[0]],
                                 ["return_made", "mixer.set_volume", "mixer.set_pan", "mixer.remove_aux_bus_verified"])

    def test_saving_refusal_precedes_write_and_native_reopen_decides(self):
        row, = R.select_rows(R.read_table()["recipes"], "project.close[saving_yes]", False)
        with tempfile.TemporaryDirectory() as directory, patch.object(R.subprocess, "run") as native:
            it = Mock(out=Path(directory), behind=False, typing=False, owned_documents=set())
            it.fixture = it.out / "fixture"
            it.fixture.mkdir()
            second = str(it.out / "project.close-saving_yes.logicx")
            it.osa.side_effect = lambda query: "true" if "modified" in query else second
            it.read_document_count.side_effect = [1,1,0,1]
            it.read_mutes.side_effect = [[],[0]]
            it.read_reopened_mutes.return_value = []
            it.whole.side_effect = ["clean","dirty","dirty","clean"]
            it.call.side_effect = [({"error":"unsupported_state","write_attempted":False},True),
                                   ({"state":"A"},False)]
            wrong, _, before, after = R.Live.saving_row(it, row)
            self.assertTrue(wrong)
            self.assertEqual((before,after), ([0],[]))
            self.assertEqual(native.call_count, 2)
            self.assertEqual([c.args[1] for c in it.call.call_args_list],
                             [dict(confirmed=True,path=second), dict(confirmed=True,path=second,saving="yes")])
            it.recover.assert_called_once()

    def test_solo_allows_only_automatic_blink_on_other_headers(self):
        row, = R.select_rows(R.read_table()["recipes"], "tracks.solo[2set]", False)
        before = dict(tracks=[dict(mute=0),dict(solo=0)])
        for value in (-1,0,1,None):
            after = dict(tracks=[dict(mute=value),dict(solo=1)])
            self.assertEqual(bool(R.changed(before, after, row)), value not in (-1,0))
        before["regions"] = [["Pad", "help"]]
        for name, ok in (("Pad, muted",True),("Pad, 음소거",True),("Pad, stummgeschaltet",True),("Pads, muted",False),("Pad!",False)):
            after = dict(tracks=[dict(mute=-1),dict(solo=1)], regions=[[name, "help"]])
            self.assertEqual(not R.changed(before, after, row), ok)

    def test_bounce_requires_container_and_encoding(self):
        with tempfile.TemporaryDirectory() as folder:
            it = SimpleNamespace(out=Path(folder))
            dest = it.out / "bounces"
            dest.mkdir()
            # The words of afinfo on macOS 26.
            for name, header, encoding, bits in (("Recipe.aif",b"FORM1234AIFF","24-bit big-endian signed integer","24"),
                                                  ("Recipe.caf",b"caff","32-bit big-endian float","32f")):
                path = dest / name
                path.write_bytes(header)
                with patch.object(R.subprocess, "run", return_value=SimpleNamespace(
                        stdout="2 ch, 48000 Hz " + encoding + " estimated duration: 2.0")):
                    self.assertEqual(R.Live.read_wav(it), [[name,48000,2,True,bits]])
                    path.write_bytes(b"RIFF")
                    with self.assertRaises(ValueError):
                        R.Live.read_wav(it)
                path.unlink()

    def test_only_explicit_current_retry_supersedes_a_failure(self):
        table = R.read_table()
        op = "edit.copy"
        rows = R.select_rows(table["recipes"],op,False)
        keys = R.recipe_fingerprints(rows,table["states"])
        digest = R.sha256(__file__)
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            for locale in R.LOCALES:
                path = root / locale / "results.json"
                path.parent.mkdir()
                report = dict(mode="front", locale=locale, sha256=digest, complete=True,
                              selected=[op], results={op:"pass"}, fingerprints=keys)
                path.write_text(json.dumps(report))
            bad = root / "results.json"
            for change in (dict(mode="behind"), dict(fingerprints={op:"0"*64},complete=False,
                                                     results={op:"not run"})):
                bad.write_text(json.dumps({**report,"results":{op:"fail"},**change}))
                self.assertIn(op,R.eligible(root,digest))
                self.assertFalse(R.remaining_rows(root,locale,digest,"front",rows,keys))
            bad.write_text(json.dumps(dict(report,results={op:"fail"})))
            self.assertNotIn(op,R.eligible(root,digest))
            args = SimpleNamespace(out=root/"retry", binary=__file__, only=op, release=False,
                                   resume=root, locale=locale, behind=False, typing=False)
            def session(args,out,rows,states,report):
                report["locale"] = locale
                report["results"][op] = "pass"
                return True
            with patch.object(R,"session",side_effect=session):
                self.assertEqual(R.live(args),0)
            self.assertIn(op,R.eligible(root,digest))
            self.assertFalse(R.remaining_rows(root,locale,digest,"front",rows,keys))
            bad.write_text(json.dumps(dict(report,results={op:"fail"},error="new failure")))
            self.assertNotIn(op,R.eligible(root,digest))
            self.assertEqual(R.remaining_rows(root,locale,digest,"front",rows,keys),rows)

    def test_bus_output_uses_matching_physical_format_through_inverse(self):
        it = R.Live.__new__(R.Live)
        it.ax, it.L, it.note = Mock(), L, Mock()
        it.mixer_area = Mock(return_value="area")
        it.read_tracks = Mock(return_value=["A", "B", "Keys"])
        it.names = {"track0":"A","track1":"B","track2":"Keys"}
        it.named_strips = Mock(return_value=[("A","a"),("B","b"),("Keys","k"),("Aux","r")])
        modes = dict(a="Mono", b=None, k="Stereo", r="Stereo")
        it.ax.children = lambda e: [e]
        it.get = lambda e,k: {"AXRole":"AXButton","AXDescription":"channel mode","AXValue":modes[e]}[k]
        it.strip = lambda e: dict(name="Aux", input=dict(kind="bus",number=5))
        it.reference, it.read_strip = Mock(return_value="fresh"), Mock(return_value={"kind":"stereo_output"})
        it.bind_bus_output("Aux")
        row, = R.select_rows(R.read_table()["recipes"], "mixer.set_output_verified", False)
        for request in [row, row["undo"][0], row["refuse"]]:
            self.assertEqual(R.fill(request["params"],it.names)["target_ref"], "fresh")
            self.assertEqual(it.reference.call_args.args[0], 2)
        self.assertEqual(it.read(row["read"]), {"kind":"stereo_output"})
        it.read_strip.assert_called_once_with(2,"output")
        modes["k"] = None
        it.bind_bus_output("Aux")
        self.assertEqual(it.names["bus_source"], 0)
        it.note.assert_called_with(source_index=0, source_mode="pluginFormatMono", receiver_mode="pluginFormatStereo")
        modes["r"] = None
        with self.assertRaises(RuntimeError):
            it.bind_bus_output("Aux")

    def test_autopunch_toolbar_after_browser_group(self):
        ax = Mock()
        ax.walk.return_value = [("browser",1),("toolbar",1)]
        ax.children = lambda e: ["Browser"] if e=="browser" else ["Play","Autopunch"]
        def attr(e,k):
            return {"AXRole":{"browser":"AXGroup","toolbar":"AXToolbar"}.get(e,"AXCheckBox"),
                    "AXDescription":"Control Bar" if e in ("browser","toolbar") else e,
                    "AXValue":1}.get(k)
        ax.value = attr
        it = R.Live.__new__(R.Live)
        it.ax, it.L, it.get, it.window = ax,L,attr,Mock()
        self.assertTrue(it.read_autopunch())

    def test_autopunch_identifier_is_independent_of_button_label(self):
        it = R.Live.__new__(R.Live)
        it.ax, it.L, it.window = Mock(), L, Mock()
        it.get = lambda e,k: "controlBar/autopunchButton" if k=="AXIdentifier" else None
        with patch.object(L,"control_bar_boxes",return_value=[("Mode",1,"box")]):
            self.assertTrue(it.read_autopunch())
        with patch.object(L,"control_bar_boxes",return_value=[("Mode",None,"box")]):
            with self.assertRaises(RuntimeError):
                it.read_autopunch()

    def test_hidden_autopunch_is_temporarily_revealed(self):
        it = R.Live.__new__(R.Live)
        it.L = L
        it.autopunch_boxes = Mock(side_effect=[[], [("Autopunch",1,"visible")], []])
        it.customize_autopunch, it.note = Mock(), Mock()
        with self.assertRaisesRegex(ValueError, "interrupted"):
            with it.visible_autopunch():
                raise ValueError("interrupted")
        self.assertEqual([c.args for c in it.customize_autopunch.call_args_list], [(True,), (False,)])

    def test_organize_type_label_restores_exact_components(self):
        import probe_slot_kinds
        it = R.Live.__new__(R.Live)
        it.ui_strings = Mock(return_value={"Type and Number Label":"Label","Channel Strip Type and Number":"Number"})
        it.note = Mock()
        base = {"Label":False, "Other":True}
        shown = dict(base, Label=True)
        with patch.object(probe_slot_kinds,"components",side_effect=[base,base,shown,shown,shown,base]) as change:
            with it.visible_type_label():
                pass
            self.assertEqual(change.call_args_list[1].args, (it,"Label",base))
            self.assertEqual(change.call_args_list[4].args, (it,"Label",shown))

    def test_organize_renews_stale_snapshot_before_binding(self):
        it = R.Live.__new__(R.Live)
        it.names, it.whole, it.read_tracks = {}, Mock(return_value={}), Mock(return_value=["A"])
        stale = dict(snapshot_retention=dict(retained=True), snapshot_id="old",
                     tracks=dict(coverage="unstable", reasons=["target_snapshot_stale"], rows=[]))
        fresh = dict(stale, snapshot_id="new", tracks=dict(coverage="complete",
                      rows=[dict(name="A", track_index=0, track_ref="fresh")]))
        it.call = Mock(side_effect=[(stale,False), (dict(refreshed=True),False), (fresh,False)])
        it.prepare_plan("project.organize_plan")
        self.assertEqual(it.names["organize_ref"], "fresh")
        self.assertEqual(it.names["snapshot"], "new")
        self.assertEqual(it.call.call_args_list[1].args[0], "system.refresh_cache")

        it.call = Mock(side_effect=[(stale,False), (dict(refreshed=False),False), (fresh,False)])
        it.prepare_plan("project.organize_plan")
        self.assertEqual(it.call.call_count, 3)
        it.call = Mock(side_effect=[(stale,False), (dict(refreshed=True),False), (stale,False)])
        with self.assertRaisesRegex(RuntimeError, "target_snapshot_stale"):
            it.prepare_plan("project.organize_plan")

    def test_position_requires_stable_ticks_and_supports_compact_lcd(self):
        it = R.Live.__new__(R.Live)
        it.pane, it.get = Mock(), Mock(return_value=0)
        it.current_position_dialog = Mock(return_value=[4,1,1,17])
        with patch.object(R.time, "sleep"):
            it.position_part = Mock(side_effect=[4,1,1,17,4,1,1,18])
            with self.assertRaises(ValueError):
                it.read_stopped_position()
            it.position_part = Mock(side_effect=[4,None,None,None]*2)
            self.assertEqual(it.read_stopped_position(), [4,1,1,17,False])
            it.current_position_dialog.assert_called_once()

    def test_modal_negative_records_window_before_attempting_write(self):
        it = R.Live.__new__(R.Live)
        it.L, it.note, it.dialog_window = L, Mock(), Mock(return_value="window")
        attrs = dict(AXRole="AXWindow", AXSubrole="AXFloatingWindow", AXTitle="Go To Position", AXModal=True)
        it.get = lambda e,k: attrs[k]
        self.assertEqual(it.owned_go_to(), "window")
        it.note.assert_called_once_with(go_to_window=attrs)
        attrs["AXTitle"] = "Unrelated"
        with self.assertRaises(RuntimeError):
            it.owned_go_to()

    def test_position_uses_disabled_current_not_editable_new_value(self):
        it = R.Live.__new__(R.Live)
        it.ax, it.L, it.by_menu = Mock(), L, Mock()
        it.dialog_window = Mock(side_effect=[None,"dialog","dialog"])
        it.ax.walk.return_value = [("current",1),("new",1),("clock",1)]
        values = {"current":"\t4\t1\t2\t17", "new":"\t4\t1\t1\t1", "clock":"01:00:02:00.00"}
        it.get = lambda e,k: {"AXTitle":"Go To Position","AXRole":"AXGroup",
                              "AXEnabled":int(e=="new"),"AXValue":values.get(e)}.get(k)
        self.assertEqual(it.current_position_dialog(), [4,1,2,17])
        it.by_menu.assert_called_with(["cancel"])

    def test_autopunch_title_is_not_hidden_by_description(self):
        it = R.Live.__new__(R.Live)
        it.L, it.ax, it.window = L, Mock(), Mock()
        it.get = lambda e,k: "Auto Punch" if k=="AXTitle" else None
        with patch.object(L,"control_bar_boxes",return_value=[("mode",0,"box")]):
            self.assertIs(it.read_autopunch(), False)

    def test_mixer_selection_requires_reciprocal_header(self):
        it = R.Live.__new__(R.Live)
        it.ax, it.note = Mock(), Mock()
        it.ax.set.return_value = 0
        it.whole = Mock(return_value=dict(tracks=[dict(name="A"),dict(name="B")], mixer=True, tracks_selected=[1]))
        it.restore_selection, it.window_evidence = Mock(), Mock()
        it.read_tracks, it.headers = Mock(return_value=["A","B"]), Mock(return_value=["ha","hb"])
        it.window, it.project_mixers = Mock(return_value="window"), Mock(return_value=["area"])
        it.named_strips = Mock(return_value=[("A","a"),("B","b")])
        it.L, it.ax.walk.return_value = Mock(), [("rail",1)]
        active = [1]
        it.get = lambda e,k: [["a","b"][active[0]]] if k=="AXSelectedChildren" else None
        def select(e,k,children):
            if e=="area":
                active[0] = ["a","b"].index(children[0])
            return 0
        it.ax.set.side_effect = select
        it.read_tracks_selected = lambda: active.copy()
        with patch.object(R.time,"sleep"):
            self.assertEqual(it.read_population()["pairs"], [0,1])
            self.assertEqual(active, [1])
            it.read_tracks_selected = lambda: [1]
            with self.assertRaises(ValueError):
                it.read_population()

    def test_selection_can_renew_only_the_selected_strip_with_same_frame_and_name(self):
        old = [("A","a"), ("B","b")]
        new = [("A","a2"), ("B","b")]
        frames = [(0,0,10,10), (10,0,10,10)]
        self.assertEqual(R.selected_strip(old, new, frames, frames, ["a2"], []), 0)
        for rows, rects, child, retired in (
            (new, frames, ["b"], []), (new, frames, ["a2"], [("a2",1)]),
            (new, frames[::-1], ["a2"], []), (new, frames, [], []),
            ([("X","a2"),old[1]], frames, ["a2"], []),
            ([new[0],("B","b2")], frames, ["a2"], [])):
            with self.assertRaises(ValueError):
                R.selected_strip(old, rows, frames, rects, child, retired)

    def test_stale_snapshot_refreshes_before_reinspection_and_never_uses_stale_ref(self):
        it = R.Live.__new__(R.Live)
        it.names = {"track0":"Audio 1"}
        it.note, it.window_evidence = Mock(), Mock(return_value={"title":"Recipes"})
        stale = dict(project=dict(project_epoch=1, topology_generation=0),
                     tracks=dict(reasons=["target_snapshot_stale"]),
                     strips=dict(reasons=["target_snapshot_stale"], rows=[dict(name="Audio 1",mixer_strip_ref="old")]),
                     associations=dict(coverage="unavailable", unresolved=[dict(reason="track_ref_unavailable")]))
        fresh = dict(strips=dict(rows=[dict(name="Audio 1",mixer_strip_ref="new")]),
                     associations=dict(coverage="complete", rows=[dict(track_index=0,mixer_strip_ref="new")]))
        with patch.object(R.time,"sleep"):
            for last in (fresh, stale):
                it.call = Mock(side_effect=[(stale,False), (dict(refreshed=True),False), (last,False)])
                if last is stale:
                    with self.assertRaisesRegex(RuntimeError, "target_snapshot_stale"):
                        it.reference(0, require_header=False)
                else:
                    self.assertEqual(it.reference(0, require_header=False), "new")
                self.assertEqual([c.args[0] for c in it.call.call_args_list],
                                 ["project.inspect_session","system.refresh_cache","project.inspect_session"])

    def test_recovery_records_new_window_at_same_path(self):
        it = R.Live.__new__(R.Live)
        with tempfile.TemporaryDirectory() as folder:
            it.out = Path(folder)
            it.fixture, it.copy = it.out / "seed", it.out / "Recipes.logicx"
            it.fixture.mkdir()
            it.copy.mkdir()
            it.held, it.last = "first", {}
            it.read_logic_running, it.close_own = Mock(return_value=True), Mock()
            it.window, it.window_evidence = Mock(return_value="second"), Mock(return_value={"title":"Recipes"})
            it.ready, it.learn, it.call, it.bring, it.note = Mock(), Mock(), Mock(), Mock(), Mock()
            with patch.object(R.subprocess,"run"):
                it.recover()
            it.note.assert_any_call(reopened=True, same_window=False, window={"title":"Recipes"})

    def test_exception_records_source_and_native_window_before_cleanup(self):
        it = Mock(behind=False)
        it.window_evidence.return_value = {"title":"Recipes","headers":["A"],"selected":[0]}
        def fail(*args):
            raise ValueError("unreadable child")
        it.row.side_effect = fail
        R.run_rows(it, [R.read_table()["recipes"][0]], {}, {})
        record = it.note.call_args.kwargs
        self.assertIn("test_recipe_runner.py:",record["wrong"][0])
        self.assertIn("Recipes",record["wrong"][0])
        self.assertLess([c[0] for c in it.method_calls].index("window_evidence"),
                        [c[0] for c in it.method_calls].index("cleanup"))

    def test_review_mixer_values_and_inverse(self):
        rows = {r["op"]: r for r in R.read_table()["recipes"]}
        row = rows["mixer.set_send_level_verified"]
        self.assertTrue(R.unmet(row["expect"], "-∞", "-5", {}))
        self.assertFalse(R.unmet(row["expect"], "-∞", "-6", {}))
        self.assertEqual(row["undo"][0]["params"]["level_db"], "$initial_send_level")
        self.assertEqual(R.level_db("−6,0 dB"), "-6")
        for value in (None, 2, "0", -1):
            with self.assertRaises(ValueError):
                R.checkbox(value)
        route = rows["mixer.set_send_output_verified"]["expect"]
        bus = [{"kind":"bus","number":5},False]
        stereo = [{"kind":"stereo_output"},False]
        self.assertTrue(R.unmet(route, [], [bus], {}))
        self.assertTrue(R.unmet(route, [bus], [stereo, stereo], {}))
        self.assertFalse(R.unmet(route, [], [stereo], {}))
        before = [["A"], [], None]
        after = [["A","Recipe return"], [bus], bus[0]]
        for bad in ([after[0], [], bus[0]], [after[0], [bus], None], [after[0], [bus], stereo[0]]):
            self.assertFalse(R.aux_added(before, bad))
        self.assertTrue(R.aux_added(before, after))
        self.assertFalse(R.aux_added([["A"], [bus], None], after))

    def test_only_recorded_release_fixture_can_close(self):
        with tempfile.TemporaryDirectory() as tmp:
            fixture = Path(tmp).resolve() / "fx-release-pipeline-test.logicx"
            fixture.mkdir()
            token = fixture / ".release-pipeline-owner"
            token.write_text("owned")
            st = fixture.stat()
            record = fixture.parent / "fx-release-pipeline.json"
            record.write_text(json.dumps(dict(path=str(fixture), identity=[st.st_dev, st.st_ino], token="owned")))
            it = Mock()
            it.read_document_count.return_value = 1
            with patch.dict(R.os.environ, LPM_FIXTURE_DIR=str(fixture.parent)):
                for path in (fixture.parent / "personal.logicx", fixture):
                    it.osa.return_value = str(path)
                    if path == fixture:
                        token.write_text("replacement")
                    with self.assertRaises(ValueError):
                        R.release_fixture(it)
                token.write_text("owned")
                self.assertEqual(R.release_fixture(it), fixture)
                self.assertFalse(any("close every" in str(c) for c in it.osa.call_args_list))

    def test_inside_survives_fast_run(self):
        it = R.Live.__new__(R.Live)
        it.ax, it.window, it.L = Mock(), Mock(), Mock()
        it.ax.walk.return_value = [("child", 1)]
        it.get = Mock(return_value="AXGroup")
        self.assertEqual(it.inside(8, "AXGroup", "trackContentExplicit"), "child")

    def test_track_creation_and_winding_need_a_real_modal_failure(self):
        rows = R.read_table()["recipes"]
        for op in ("tracks.create_audio", "tracks.create_instrument", "tracks.create_drummer",
                   "tracks.create_external_midi", "transport.record", "transport.rewind_continuous",
                   "transport.fast_forward_continuous"):
            row, = R.select_rows(rows, op, False)
            self.assertTrue(row["refuse"]["unknown"])
            self.assertFalse(R.parser_only(row))
            refusal = dict(operation=op.replace("tracks.", "track."), failure_stage="preflight_blocking_dialog",
                           refusal_names_an_actual_dialog=True)
            self.assertTrue(R.modal_refusal(row, refusal))
            self.assertFalse(R.modal_refusal(row, dict(refusal, operation="other")))

    def test_cleanup_requires_exact_duplicate_pair_and_restored_names(self):
        row, = R.select_rows(R.read_table()["recipes"], "project.cleanup_apply", False)
        old = ["A","B","C","D"]
        duplicate = ["RecipePair","RecipePair","C","D"]
        step = dict(id="rename_duplicate_recipepair_0_1", target_identifier="tracks:0,1",
                    supported_by_current_tools=True, mutates_project=True, tool="logic_tracks", command="rename")
        it = R.Live.__new__(R.Live)
        it.names = {}
        for change in (dict(target_identifier="tracks:1,2"), dict(supported_by_current_tools=False), {}):
            it.call = Mock(return_value=(dict(steps=[dict(step, **change)]), False))
            if change:
                with self.assertRaises(ValueError):
                    it.prepare_cleanup(old, duplicate)
            else:
                it.prepare_cleanup(old, duplicate)
        self.assertEqual(R.fill(row["params"],it.names)["names"], old[:2])
        reply = dict(state="A", target_track_indices=[0,1], step_id=step["id"])
        expect = R.fill(row["expect"], it.names)
        self.assertFalse(R.unmet(expect, duplicate, old, reply))
        self.assertTrue(R.unmet(expect, duplicate, ["B","A","C","D"], reply))
        self.assertTrue(R.unmet(expect, duplicate, old, dict(reply, target_track_indices=[1,2])))

    def test_plan_reads_the_same_compressor_twice_without_moving_it(self):
        row, = R.select_rows(R.read_table()["recipes"], "plugins.plan_parameter_changes", False)
        entry = dict(request_index=0, param="threshold", requested_value=40, observed_before=60,
                     raw_unit="normalized", status="change", delta=-20,
                     read_observations=[dict(bookend=k, response=dict(observed_raw=60)) for k in ("initial","final")])
        reply = dict(entries=[entry], complete=True, write_attempted=False, application_authorized=False,
                     target_identity=dict(track_index=0, insert=1, plugin_id="logic.stock.effect.compressor"))
        for diff in ({}, dict(delta=-10), dict(observed_before=58), dict(read_observations=[])):
            got = dict(reply, entries=[dict(entry, **diff)])
            self.assertEqual(bool(R.unmet(row["expect"], 60, 60, got)), bool(diff))
        self.assertTrue(R.unmet(row["expect"], 60, 40, reply))

    def test_position_must_be_stopped_at_beat_one(self):
        row, = R.select_rows(R.read_table()["recipes"], "transport.rewind", False)
        for value in ([4,1,1,1,False], [4,2,1,1,False], [4,1,1,1,True]):
            self.assertEqual(bool(R.unmet(row["expect"], [5,1,1,1,False], value, {})), value != [4,1,1,1,False])


    def test_quantize_reuses_inverse_but_reads_after_refusal(self):
        row, = R.select_rows(R.read_table()["recipes"], "edit.quantize[1/2]", False)
        original = [[32.2,60,100,.6],[33.33,64,90,.6]]
        for final in (original, []):
            it = R.Live.__new__(R.Live)
            it.behind = it.typing = False
            it.names, it.pinned_document, it.timing = {}, None, R.RowTiming(R.time.monotonic(), row["op"])
            it.whole = Mock(return_value=dict(tracks=[], regions=[], mixer=True))
            it.get, it.arrange_control = Mock(return_value=1), Mock()
            it.steps, it.edit_undo = Mock(), Mock(return_value=True)
            it.read = Mock(side_effect=[[], original, final, ["created"]])
            it.settle = Mock(return_value=row["expect"]["adds"])
            it.recipe_call, it.call = Mock(return_value=({}, False)), Mock(return_value=({}, True))
            wrong, lost, _, _ = it.row(row,{})
            self.assertEqual(wrong, [])
            self.assertEqual(lost, [] if final else ["refusal changed state"])
            self.assertEqual([c.args[0] for c in it.read.call_args_list].count("notes2"), 2)
            self.assertEqual(it.edit_undo.call_count, 2 if final else 1)

    def test_event_readers_share_only_a_verified_sequence(self):
        rows = [r for r in R.read_table()["recipes"] if r.get("state") == "event_sequence"]
        self.assertTrue(R.can_share(*rows))
        self.assertFalse(R.can_share(*reversed(rows)))
        notes = [[32.06,60,100,.8], [33.06,64,90,.8]]
        reply = dict(state="B", verified=False, reason="timing_and_traversal_unproven",
                     event_list_owner_proven=True, observed_rows_content_stable=True,
                     selected_region_observation=dict(track_index=2),
                     raw_rows=[{"Num":{"slider_value":pitch}, "Length/Info":{"group_slider_values":[1]}}
                               for pitch in (60,64)])
        for mismatch in (False, True):
            it = R.Live.__new__(R.Live)
            it.behind = it.typing = False
            it.pinned_document, it.names = None, {}
            it.note, it.cleanup, it.overlays = Mock(), Mock(), Mock(return_value=[])
            it.whole = Mock(return_value=dict(tracks=[], regions=[], mixer=True))
            it.get, it.arrange_control = Mock(return_value=1), Mock()
            it.prepare_event_list, it.save_rail, it.steps = Mock(), Mock(), Mock()
            it.read = Mock(side_effect=[[], notes, notes, [] if mismatch else notes, notes, notes, ["region"]])
            it.settle = Mock(return_value=notes)
            it.recipe_call = Mock(return_value=(reply, False))
            it.call = Mock(side_effect=[(dict(region_ref="ref", region_ref_scope="session_project"), False),
                                        ({}, True), ({}, True)])
            it.edit_undo = Mock(return_value=True)
            it.window_evidence = Mock(return_value={})
            results = {}
            R.run_rows(it, rows, {}, results)
            self.assertEqual(results, dict.fromkeys([r["op"] for r in rows], "fail" if mismatch else "pass"))
            self.assertEqual(it.prepare_event_list.call_count, 2)
            if not mismatch:
                self.assertEqual(it.recipe_call.call_count, 2)
                self.assertEqual(it.call.call_count, 3)
                self.assertEqual([c.args[0] for c in it.steps.call_args_list if c.args[0]],
                                 [[{"use":"event_sequence"}], [{"use":"none_selected"}]])
                it.edit_undo.assert_called_once_with("regions", [], limit=9, changed_now=True)

    def test_send_baseline_uses_one_menu_after_binding_and_still_changes_mode(self):
        row, = R.select_rows(R.read_table()["recipes"], "mixer.set_send_mode_verified", False)
        for initial, target in (("pre_fader","post_pan"), ("post_pan","pre_fader")):
            it = R.Live.__new__(R.Live)
            it.behind = it.typing = False
            it.names = dict(strip0=Mock(side_effect=["first","negative"]), send0=0)
            it.pinned_document, it.timing = None, R.RowTiming(R.time.monotonic(), row["op"])
            it.whole = Mock(return_value=dict(tracks=[], regions=[], mixer=True))
            it.steps, it.edit_undo = Mock(), Mock(return_value=True)
            mode = dict(mode=initial, other=["Bus"])
            it.read_send0_mode = Mock(return_value=mode)
            it.read = Mock(side_effect=[[], mode, mode])
            it.settle = Mock(side_effect=[dict(mode=target, other=["Bus"]), mode])
            it.recipe_call, it.call = Mock(return_value=({},False)), Mock(return_value=({},True))
            self.assertEqual(it.row(row,{})[:2], ([],[]))
            it.read_send0_mode.assert_called_once()
            self.assertEqual(it.recipe_call.call_args.args[1], dict(target_ref="first", ordinal=0,
                                                                    mode=target, expected_current=initial))
            self.assertEqual(it.call.call_args.args[1]["target_ref"], "negative")

    def test_shared_send_keeps_both_probes_and_one_restoration(self):
        rows = [r for r in R.read_table()["recipes"] if r["op"] in
                ("mixer.get_send_destination_verified", "mixer.get_send_bypass_verified")]
        for restored in (True, False):
            it = R.Live.__new__(R.Live)
            it.behind = it.typing = False
            it.pinned_document = None
            it.names = dict(strip0=Mock(return_value="ref"), send0=1)
            it.note, it.overlays, it.cleanup, it.steps = Mock(), Mock(return_value=[]), Mock(), Mock()
            it.whole = Mock(return_value=dict(tracks=[], regions=[], mixer=True))
            route = {"kind": "stereo_output"}
            it.read = Mock(side_effect=[[], route, route, [[route, False]],
                                        [[route, False]], False, False])
            it.settle = Mock(side_effect=[route, False])
            it.recipe_call = Mock(side_effect=[({"current_destination": route}, False), ({"bypassed": False}, False)])
            it.call = Mock(return_value=({"error": "readback_unavailable"}, True))
            it.edit_undo = Mock(return_value=restored)
            results = {}
            R.run_rows(it, rows, {}, results)
            self.assertEqual(results, {r["op"]: "pass" if restored else "fail" for r in rows})
            self.assertEqual(it.cleanup.call_count, 2)
            self.assertEqual(it.names["strip0"].call_count, 2)
            self.assertEqual([c.args[1]["ordinal"] for c in it.call.call_args_list], [9, 9])
            self.assertEqual([c.args[0] for c in it.steps.call_args_list if c.args[0]], [[{"use": "send"}]])
            it.edit_undo.assert_called_once_with("strip0.sends", [], limit=4)
            for c in it.note.call_args_list:
                self.assertEqual(set(c.kwargs["phases"]), {"setup", "call", "independent", "undo", "cleanup"})
                self.assertAlmostEqual(sum(c.kwargs["phases"].values()), c.kwargs["seconds"], delta=0.051)

    def test_wrong_even_without_lost_state_forces_recovery(self):
        it = Mock(behind=False)
        rows = R.read_table()["recipes"][:2]
        it.row.side_effect = [(["wrong"], [], None, None), ([], [], None, None)]
        R.run_rows(it, rows, {}, {})
        it.recover.assert_called_once()
        calls = [c[0] for c in it.method_calls if c[0] in ("row", "recover")]
        self.assertEqual(calls, ["row", "recover", "row"])

    def test_midi_binding_must_be_complete_unique_and_match_the_track(self):
        track = dict(track_index=2, track_ref="target", name="Original")
        it = Mock(names={"track2": "Original"})
        for rows, coverage in [([track], "partial"), ([track, track], "complete"),
                               ([dict(track, name="Other")], "complete"), ([track], "complete")]:
            it.call.return_value = (dict(project={"project_ref": "project"},
                                         tracks=dict(coverage=coverage, rows=rows)), False)
            if rows == [track] and coverage == "complete":
                self.assertEqual(R.Live.midi_refs(it, 2), dict(project_ref="project", target_ref="target"))
            else:
                with self.assertRaises(RuntimeError):
                    R.Live.midi_refs(it, 2)

    def test_undo_skips_only_the_confirmed_change_and_checks_each_inverse(self):
        it = Mock()
        it.settle.side_effect = [["partial"], []]
        self.assertTrue(R.Live.edit_undo(it, "notes2", [], limit=2, changed_now=True))
        self.assertEqual([c[0] for c in it.method_calls], ["call", "settle", "call", "settle"])

    def test_zoom_stops_waiting_at_the_target(self):
        it = Mock()
        it.get.side_effect = [1.0, 0.0]
        with patch.object(R.time, "sleep") as sleep:
            R.Live.vertical_zoom(it, 0.0)
            sleep.assert_not_called()


class PinnedMixerTests(unittest.TestCase):
    @patch.object(R.subprocess, "run")
    def test_only_an_exact_native_open_and_close_pair_explains_the_change(self, run):
        for opened, closed in [(False, False), (True, False), (False, True)]:
            live = Mock(out=Path("/tmp"), copy=Path("/tmp/Recipes.logicx"))
            one, both = ["Recipes.logicx"], ["Recipes.logicx", "Second.logicx"]
            live.read_documents.side_effect = [one, both, one]
            live.read_mixer_visible.side_effect = [True, False, False, False]
            live.settle.side_effect = [both, one, True]
            live.osa.return_value = "/tmp/Recipes.logicx, /tmp/Second.logicx"
            self.assertEqual(R.Live.compare_open_mixer(live, True, opened, closed), not opened and not closed)
            live.ax.perform.assert_called_once()
            live.osa.assert_called_with('close (first document whose path is "/tmp/Second.logicx") saving no')

    def test_inspector_and_repeated_paths_are_not_second_mixers(self):
        live = R.Live.__new__(R.Live)
        live.pinned_document, live.window = "copy", Mock(return_value="window")
        live.ax, live.L = Mock(), Mock()
        live.get = lambda e, k: "AXGroup" if k == "AXRole" else e
        live.L.matches.side_effect = lambda text, label: text.startswith("mixer")
        live.ax.children.return_value = ["inspector", "mixer", "mixer"]
        self.assertTrue(live.read_mixer_visible())
        live.ax.children.assert_called_once_with("window")
        live.ax.children.return_value = ["inspector"]
        self.assertFalse(live.read_mixer_visible())
        live.ax.children.return_value = ["mixer", "mixer2"]
        with self.assertRaisesRegex(RuntimeError, "ambiguous Mixer"):
            live.read_mixer_visible()


class SagaCancellationTests(unittest.TestCase):
    def test_execution_reply_survives_cancel_receiving_first(self):
        live = R.Live.__new__(R.Live)
        live.pending, live.lines = {}, Mock()
        live.lines.get.side_effect = ['{"id":1}', '{"id":2}']
        self.assertEqual(live.receive(2), {"id": 2})
        self.assertEqual(live.receive(1), {"id": 1})


class SortPreparationTests(unittest.TestCase):
    def test_sort_maps_all_four_numeric_names_to_fresh_refs(self):
        live = Mock(names={})
        original = ["오디오 1", "오디오 2", "Deluxe", "오디오 3"]
        before = ["003 Recipe sort", "002 Recipe sort", "001 Recipe sort", "000 Recipe sort"]
        live.read_tracks.side_effect = [original, before]
        live.call.return_value = ({"verified": True}, False)
        live.settle.side_effect = [before[:i] + original[i:] for i in range(1, 5)]
        live.resource.return_value = {"data": [{"name": n, "track_ref": str(i)} for i, n in enumerate(before)]}
        R.Live.learn_sort(live, original)
        self.assertEqual(live.names["sorted_refs"], ["3", "2", "1", "0"])
        self.assertEqual(live.names["sorted_names"], before[::-1])
        self.assertEqual(live.call.call_count, 4)

    def test_sort_requires_each_rename_to_land(self):
        live = Mock()
        original = list("ABCD")
        live.read_tracks.return_value = original
        live.call.return_value = ({"verified": True}, False)
        live.settle.return_value = original
        with self.assertRaisesRegex(RuntimeError, "rename failed"):
            R.Live.learn_sort(live, original)


class Dumped(R.Live):
    """The reader over one recorded Mixer strip."""
    def __init__(self, elements):
        self.L, self.ax, self.elements = L, self, elements

    def children(self, element):
        return [e for e in self.elements if e["path"].rpartition(".")[0] == element["path"]]

    def get(self, element, name):
        text = str(element[{"AXRole": "role", "AXDescription": "desc", "AXHelp": "help", "AXValue": "value", "AXValueDescription": "valuedesc"}[name]])
        return None if text.startswith("<-") else int(text[1:]) if text[:1] == "#" and text[1:].isdigit() else text


class Recipes(unittest.TestCase):
    def setUp(self):
        fixture = tempfile.TemporaryDirectory()
        self.addCleanup(fixture.cleanup)
        root = Path(fixture.name)
        data = root / "Alternatives/000/ProjectData"
        data.parent.mkdir(parents=True)
        data.write_bytes(b"offline fixture")
        setting = patch.object(R, "FIXTURE", root)
        setting.start()
        self.addCleanup(setting.stop)

    def test_grid_labels_preserve_one_selection(self):
        row = next(r for r in R.read_table()["recipes"]
                   if r["op"] == "edit.quantize" and r.get("case") == "grid-labels")
        self.assertEqual(R.unmet(row["expect"], 1, 1, {}), [])
        for before, after in [(0, 1), (1, 0), (2, 2)]:
            self.assertTrue(R.unmet(row["expect"], before, after, {}))

    def test_unknown_fixture_has_no_fingerprint(self):
        table = R.read_table()
        (R.FIXTURE / "Alternatives/000/ProjectData").unlink()
        with self.assertRaises(ValueError):
            R.recipe_fingerprints(table["recipes"], table["states"])

    def test_midi_listener_separates_surface_and_preserves_arrival_times(self):
        it = R.Live.__new__(R.Live)
        it.out = R.FIXTURE
        (it.out / "midi.txt").write_text("100.0 903C50\n150.2 MCU:902E7F\n180.0 803C00\n")
        self.assertEqual(it.read_midi_in(), ["903C50","803C00"])
        self.assertEqual(it.read_surface_out(), ["MCU:902E7F"])
        self.assertEqual(it.read_timed_notes(), [["903C50",100.0],["803C00",180.0]])

    def test_repair_only_applies_one_bound_mixer_flip(self):
        it = R.Live.__new__(R.Live)
        it.names = {}
        it.read_mixer_visible = Mock(return_value=True)
        it.read_tracks = Mock(return_value=["A", "B"])
        it.whole = Mock(return_value={"mixer": True})
        capture = dict(snapshot_id="snap", snapshot_retention=dict(retained=True), project=dict(project_ref="prj"))
        step = dict(kind="mixer_visibility", target_ref="prj", before=dict(visible=True), after=dict(visible=False),
                    blocked_reasons=[])
        policy = dict(schema="logic_pro_mcp_repair_policy.v1", project_ref="prj", targets=[], roles=[], outputs=[],
                      presentation=dict(mixer_visible=False))
        plan = dict(read_only=True, executable=True, requires_plan_confirmation=True, baseline_snapshot_id="snap",
                    approved_policy=policy, approved_names=[], steps=[step], preview=[step], reasons=[],
                    plan_id="plan_example", digest="1"*64)
        for change in ({}, dict(baseline_snapshot_id="other"), dict(approved_policy={}), dict(executable=False),
                       dict(preview=[]), dict(steps=[step, step]), dict(steps=[dict(step, target_ref="other")]),
                       dict(digest="invalid"), dict(steps=[dict(step, before=dict(visible=False))])):
            it.call = Mock(side_effect=[(capture, False), ({**plan, **change}, False)])
            if change:
                with self.assertRaises(RuntimeError):
                    it.prepare_plan("project.apply_session_repair")
            else:
                it.prepare_plan("project.apply_session_repair")
                self.assertEqual(it.names["plan_id"], "plan_example")
                self.assertEqual(it.names["plan_digest"], plan["digest"])

    def test_organize_proves_ordered_native_names_and_requested_rename(self):
        it = R.Live.__new__(R.Live)
        it.names = {}
        it.whole = Mock(return_value={})
        it.read_tracks = Mock(return_value=["A", "B"])
        tracks = [dict(track_index=i, name=n, track_ref="ref"+n) for i, n in enumerate(["A", "B"])]
        capture = dict(snapshot_id="snap", snapshot_retention=dict(retained=True), project=dict(project_ref="prj"),
                       tracks=dict(coverage="complete", rows=tracks))
        it.call = Mock(return_value=(capture, False))
        it.prepare_plan("project.organize_plan")
        expected = it.names["organize_expect"]
        step = {"kind":"rename", "target_ref":"refA", "from":"A", "to":"Recipe Voice", "executable":True}
        reply = dict(snapshot_id="snap", tracks=tracks, steps=[step], execution_mode="apply_session_repair",
                     track_coverage="complete", unmatched_overrides=[], write_attempted=False)
        for diff in ({}, dict(tracks=tracks[::-1]), dict(steps=[]), dict(steps=[dict(step, target_ref="refB")]),
                     dict(snapshot_id="other")):
            self.assertEqual(bool(R.unmet({"organize":expected}, ["A","B"], ["A","B"], {**reply, **diff})), bool(diff))
        it.read_tracks.return_value = ["B", "A"]
        with self.assertRaises(RuntimeError):
            it.prepare_plan("project.organize_plan")

    def test_changed_recipe_cannot_use_passes_from_earlier_versions(self):
        op = "edit.copy"
        table = R.read_table()
        with tempfile.TemporaryDirectory() as folder, patch.object(R, "read_table", return_value=table):
            root = Path(folder)
            fingerprints = R.recipe_fingerprints(table["recipes"], table["states"])
            original = dict(sha256="a", complete=True, selected=[op], results={op: "pass"},
                            fingerprints={op: fingerprints[op]}, mode="front")
            for locale in R.LOCALES:
                path = root / locale / "results.json"
                path.parent.mkdir()
                path.write_text(json.dumps({**original, "locale": locale}))
            self.assertEqual(R.eligible(root, "a"), {op})
            table["states"]["region"].append({"regions": "none"})
            self.assertEqual(R.eligible(root, "a"), set())

    def test_partial_metadata_cannot_supply_a_pass(self):
        table = R.read_table()
        op = "edit.copy"
        rows = R.select_rows(table["recipes"], op, False)
        keys = R.recipe_fingerprints(rows, table["states"])
        with tempfile.TemporaryDirectory() as folder:
            for locale in R.LOCALES:
                path = Path(folder) / locale / "results.json"
                path.parent.mkdir()
                report = dict(sha256="a", locale=locale, mode="front", complete=True,
                              selected=[op], results={op: "pass"})
                path.write_text(json.dumps(report))
            self.assertFalse(R.eligible(folder, "a"))
            report.update(selected=[op, "edit.paste"], fingerprints=keys,
                          results={op: "pass", "edit.paste": "not run"})
            path.write_text(json.dumps(report))
            self.assertEqual(R.remaining_rows(folder, locale, "a", "front", rows, keys), rows)

    def test_resume_and_promotion_refuse_duplicate_result_fields(self):
        with tempfile.TemporaryDirectory() as folder:
            path = Path(folder) / "results.json"
            path.write_text('{"sha256":"wrong","sha256":"a","locale":"ko-KR","mode":"front",'
                            '"complete":true,"selected":["a"],"fingerprints":{"a":"x"},'
                            '"results":{"a":"fail","a":"pass"}}')
            with self.assertRaises(ValueError):
                R.remaining_rows(folder, "ko-KR", "a", "front", [dict(op="a", refuse={})], {"a":"x"})
            with self.assertRaises(ValueError):
                R.eligible(folder, "a")

    def promoted_list(self):
        data = json.loads(R.LIST.read_text())
        data["entries"] = [e for e in data["entries"] if e["operation"] not in self.mixer_ops()]
        return Mock(read_text=Mock(return_value=json.dumps(data)))

    def test_release_still_runs_all_promoted_recipes_without_resume_fields(self):
        with tempfile.TemporaryDirectory() as folder, patch.object(R, "LIST", self.promoted_list()):
            args = SimpleNamespace(out=folder, binary=__file__, only=None, release=True)
            campaign = Path(folder) / "languages"
            table = R.read_table()
            rows = R.select_rows(table["recipes"], None, True)
            keys = R.recipe_fingerprints(rows, table["states"])
            with patch.object(R, "session") as start:
                for locale in R.LOCALES:
                    path = campaign / locale / "results.json"
                    path.parent.mkdir(parents=True)
                    evidence = dict(mode="front", locale=locale, sha256=R.sha256(__file__),
                                    complete=True, selected=list(keys), results=dict.fromkeys(keys, "pass"),
                                    fingerprints=keys)
                    path.write_text(json.dumps(evidence))
                    if locale != R.LOCALES[-1]:
                        self.assertEqual(R.live(args), 1)
                        start.assert_not_called()
                for change in (dict(sha256="other"), dict(results=dict.fromkeys(keys, "fail"))):
                    path.write_text(json.dumps(dict(evidence, **change)))
                    self.assertEqual(R.live(args), 1)
                    start.assert_not_called()
                path.write_text(json.dumps(evidence))
            def session(args, out, rows, states, report):
                report["locale"] = "en-US"
                report["results"].update(dict.fromkeys(report["selected"], "pass"))
                return True
            with patch.object(R, "session", side_effect=session) as start:
                self.assertEqual(R.live(args), 0)
                start.assert_called_once()
            report = json.loads((Path(folder) / "results.json").read_text())
            self.assertEqual(set(report), {"sha256", "locale", "results", "complete", "selected"})
            self.assertIn("mixer.get_output_verified", report["selected"])
            args.resume = folder
            with patch.object(R, "session") as start:
                self.assertNotEqual(R.live(args), 0)
                start.assert_not_called()

    def test_probe_batches_follow_the_table(self):
        import probe_1697
        table = R.read_table()["recipes"]
        with patch.object(R, "select_rows", side_effect=AssertionError("probe must stay fixed after promotion")):
            batches = probe_1697.batches()
        self.assertCountEqual([op for batch in batches for op in batch], [R.row_key(r) for r in table])
        self.assertEqual(set(probe_1697.outstanding()), {"edit.region_tempo","system.doctor","transport.set_cycle_range","system.setup_arm_key",
                                                     "system.setup_control_surface","system.setup_midi_key_commands"})
        for batch in batches:
            self.assertEqual(batch, [R.row_key(r) for r in R.select_rows(table, ",".join(batch), False)])
        self.assertIn("project.apply_session_repair", batches[5])
        self.assertIn("midi.step_input", batches[6])

    def test_step_input_needs_the_exact_wire_sequence(self):
        row, = R.select_rows(R.read_table()["recipes"], "midi.step_input", False)
        self.assertEqual(row["read"], "timed_notes")
        self.assertEqual(row["params"], {"note": 60, "duration": 80})
        self.assertEqual(row["refuse"]["params"], {"note": 60, "duration": 0})
        before = [["B07700", 0]]
        for ms in (0, 80, 2000):
            self.assertEqual(bool(R.unmet(row["expect"], before, before + [["903C50",10], ["803C00",10+ms]], {})), ms != 80)
        for extra in (["903C50", "803C00"], ["803C00", "903C50"], ["903C50"], ["903C50", "803C01"]):
            self.assertEqual(bool(R.unmet(row["expect"], before, before + [[v, i*80] for i,v in enumerate(extra)], {})),
                             extra != ["903C50", "803C00"])

    def test_changed_fixture_invalidates_resume(self):
        table = R.read_table()
        with tempfile.TemporaryDirectory() as folder, patch.object(R, "FIXTURE", Path(folder)):
            project = Path(folder) / "Alternatives/000/ProjectData"
            project.parent.mkdir(parents=True)
            project.write_bytes(b"one")
            first = R.recipe_fingerprints(table["recipes"], table["states"])
            project.write_bytes(b"two")
            second = R.recipe_fingerprints(table["recipes"], table["states"])
            self.assertNotEqual(first["edit.copy"], second["edit.copy"])

    def test_probe_rejects_missing_observations_and_cleans_its_copy(self):
        import contextlib, io, probe_1697
        op = "mixer.get_output_verified"
        with tempfile.TemporaryDirectory() as folder:
            for before, code in ((None, 1), (["stereo_output"], 0)):
                args = SimpleNamespace(binary=__file__, out=Path(folder) / str(code))
                def fake(opts):
                    out = Path(opts.out)
                    (out / "Recipes.logicx").mkdir()
                    (out / "results.json").write_text(json.dumps(dict(sha256=R.sha256(__file__), locale="en-US",
                        complete=True, selected=[op], results={op: "pass"})))
                    (out / "records.jsonl").write_text(json.dumps(dict(row=op, verdict="pass", wrong=[], lost=[],
                                                                      before=before, after=["stereo_output"])))
                    return 0
                with patch.object(R, "live", side_effect=fake), contextlib.redirect_stdout(io.StringIO()) as output:
                    self.assertEqual(probe_1697.run(args, [op]), code)
                self.assertEqual(output.getvalue().splitlines()[-1], f"RESULT {1-code}/1")
                self.assertFalse(list(args.out.rglob("*.logicx")))

    def test_bar_must_come_from_a_unique_playhead_slider(self):
        it = R.Live.__new__(R.Live)
        it.L, it.ax, it.window = L, Mock(), Mock(return_value="window")
        it.resource = Mock(side_effect=AssertionError("cannot use a server resource"))
        def walk(e, depth):
            return [("position", 1)] if e == "window" else sliders
        it.ax.walk.side_effect = walk
        it.get = lambda e, k: {"AXRole": "AXGroup" if e == "position" else "AXSlider",
                               "AXDescription": "playhead position" if e == "position" else "bar",
                               "AXValue": 5}[k]
        sliders = [("bar", 1)]
        self.assertEqual(it.read_bar(), 5)
        sliders.append(("second", 1))
        with self.assertRaises(ValueError):
            it.read_bar()

    def test_one_bar_recipe_requires_both_parser_and_modal_refusal(self):
        table = R.read_table()
        for op, after in (("transport.rewind", 4), ("transport.fast_forward", 6)):
            row, = [r for r in table["recipes"] if r["op"] == op]
            for parser, modal, final, expected in ((True, True, 5, "pass"), (False, True, 5, "fail"),
                                                    (True, False, 5, "fail"), (True, True, 6, "fail")):
                it = R.Live.__new__(R.Live)
                it.behind = it.typing = False
                it.names, it.pinned_document = {}, None
                it.overlays, it.cleanup, it.note = Mock(return_value=[]), Mock(), Mock()
                it.whole = Mock(return_value=dict(tracks=[], regions=[], mixer=True))
                pos = lambda x: [x,1,1,1,False]
                it.read = Mock(side_effect=[pos(5), pos(5), pos(5), pos(final)])
                it.settle = Mock(side_effect=[pos(after), pos(5)])
                it.by_menu, it.dialog_window = Mock(), Mock(side_effect=[None, 1, 1])
                it.L, it.get = L, Mock(side_effect=lambda e,k: {"AXRole":"AXWindow", "AXSubrole":"AXFloatingWindow",
                                                             "AXTitle":"Go To Position", "AXModal":True}[k])
                it.recipe_call = Mock(return_value=({}, False))
                it.call = Mock(side_effect=[(dict(write_attempted=False, unknown_params=["recipe_unknown"]), parser),
                                            (dict(write_attempted=False, error="unsupported_state", operation=op,
                                                  failure_stage="preflight_blocking_dialog",
                                                  refusal_names_an_actual_dialog=True), modal)])
                results = {}
                R.run_rows(it, [row], table["states"], results)
                self.assertEqual(results[op], expected)
                if expected == "pass":
                    self.assertEqual([c.args for c in it.call.call_args_list], [(op, {"recipe_unknown": True}), (op, {})])

    def test_instrument_requires_the_setting_of_the_selected_strip(self):
        it = R.Live.__new__(R.Live)
        it.names = {"track2": "Deluxe Classic"}
        it.read_tracks = Mock(return_value=["A", "B", "Deluxe Classic", "Piano"])
        it.read_tracks_selected = Mock(return_value=[2])
        it.pane, it.mixer_area = Mock(return_value="browser"), Mock()
        it.named_strips = Mock(return_value=[("Deluxe Classic", "target"), ("Piano", "other")])
        it.ax = Mock()
        it.ax.children.return_value = ["setting"]
        it.locale = Mock(return_value="zh-TW")
        it.get = Mock(side_effect=lambda e,k: {"AXRole": "AXButton", "AXDescription": "寬闊底部", "AXValue": 0}[k])
        # Traditional Chinese Logic shows the patch under its Library's translated name; the reading is the file's name.
        with patch.object(R, "shown_patch_names", return_value={"Punchy Bottom": "寬闊底部", "Deluxe Classic": "高級經典"}):
            self.assertEqual(it.read_instrument_patch(), "Punchy Bottom")
        # Before, only the file's name was looked for: without the table the translated button is no setting.
        english = patch.object(R, "shown_patch_names", return_value={})
        english.start()
        self.addCleanup(english.stop)
        with self.assertRaises(ValueError):
            it.read_instrument_patch()
        it.get = Mock(side_effect=lambda e,k: {"AXRole": "AXButton", "AXDescription": "Punchy Bottom", "AXValue": 0}[k])
        self.assertEqual(it.read_instrument_patch(), "Punchy Bottom")
        it.ax.children.assert_called_with("target")
        it.read_tracks_selected.return_value = [3]
        with self.assertRaises(ValueError):
            it.read_instrument_patch()
        it.read_tracks_selected.return_value = [2]
        it.named_strips.return_value.append(("Deluxe Classic", "duplicate"))
        with self.assertRaises(ValueError):
            it.read_instrument_patch()
        it.named_strips.return_value.pop()
        it.ax.children.return_value = []
        with self.assertRaises(ValueError):
            it.read_instrument_patch()

    def test_the_customization_dialog_is_read_with_its_own_titles(self):
        it = R.Live.__new__(R.Live)
        localizable = {"Autopunch": "Punch automático", "Cycle": "Repetição"}
        dialog = {"100296.title": "Punch Automático"}
        it.ui_strings = Mock(side_effect=lambda table="Localizable": dialog if table == "TransportCustomization" else localizable)
        self.assertEqual(it.customization_title("Autopunch", localizable), "Punch Automático")
        self.assertEqual(it.customization_title("Cycle", localizable), "Repetição")
        dialog.clear()   # English: only the nib, titled like Localizable
        self.assertEqual(it.customization_title("Autopunch", {"Autopunch": "Autopunch"}), "Autopunch")

    def test_side_chain_uses_checked_menu_leaf_even_when_button_text_is_stale(self):
        live = R.Live.__new__(R.Live)
        live.ax, live.L = Mock(), L
        from itertools import product
        cases = (({"own"}, {"kind": "none"}), ({"repeat", "source"}, {"kind": "input", "ports": [1]}),
                 ({"repeat"}, None), ({"own", "source"}, None), (set(), None))
        for status, (marked, result) in product((0, -25204), cases):
            children = {"editor": ["popup"], "popup": [], "menu": ["own", "group", "repeat"],
                        "group": ["submenu"], "submenu": ["source"]}
            live.ax.children.side_effect = lambda e: children.get(e, [])
            def press(element, action):
                if (element, action) == ("popup", "AXPress"):
                    children["popup"].append("menu")
                    return status
                elif (element, action) == ("menu", "AXCancel"):
                    children["popup"].remove("menu")
                else:
                    self.fail((element, action))
                return 0
            live.ax.perform.side_effect = press
            def get(e, key):
                return {"AXRole": {"popup": "AXPopUpButton", "menu": "AXMenu", "submenu": "AXMenu"}.get(e, "AXMenuItem"),
                        "AXHelp": "사이드 체인 팝업 메뉴.", "AXValue": "내부",
                        "AXTitle": {"own": "내부", "group": "입력"}.get(e, "Input 1  (입력 1)"),
                        "AXMenuItemMarkChar": "✓" if e in marked else None}.get(key)
            live.get = get
            if result is None:
                with self.assertRaises(RuntimeError):
                    live.side_chain_source("editor")
            else:
                self.assertEqual(live.side_chain_source("editor"), result)
            self.assertFalse(children["popup"])

    def test_autopunch_requires_unique_live_checkbox_and_owned_dialog(self):
        it = R.Live.__new__(R.Live)
        it.L, it.ax, it.window = L, Mock(), Mock()
        with patch.object(L, "control_bar_boxes") as boxes:
            for value in (0, 1):
                boxes.return_value = [("오토펀치", value, "check")]
                self.assertIs(it.read_autopunch(), bool(value))
            for observed in (None, [], [("Autopunch", None, "check")], [("Autopunch", 0, "check")] * 2):
                boxes.return_value = observed
                with self.assertRaises(RuntimeError):
                    it.read_autopunch()

    def test_autopunch_never_inverts_an_unobserved_change_or_credits_an_unrelated_refusal(self):
        op = "transport.toggle_autopunch"
        table = R.read_table()
        row, = [r for r in table["recipes"] if r["op"] == op]
        for after, dialog, refusal, result in ((True, 1, True, "pass"), (False, 1, True, "fail"),
                                                (True, 2, True, "fail"), (True, 1, False, "fail")):
            it = R.Live.__new__(R.Live)
            it.behind = it.typing = False
            it.names, it.pinned_document = {}, None
            it.overlays, it.cleanup, it.note = Mock(return_value=[]), Mock(), Mock()
            it.whole = Mock(return_value=dict(tracks=[], regions=[], mixer=True))
            it.read, it.settle = Mock(side_effect=[False, after, False, False]), Mock(side_effect=[after, False])
            it.by_menu = Mock()
            it.dialog_window = Mock(side_effect=[None, 1, dialog])
            it.L, it.get = L, Mock(side_effect=lambda e,k: {"AXRole":"AXWindow", "AXSubrole":"AXFloatingWindow",
                                                         "AXTitle":"Go To Position", "AXModal":True}[k])
            it.recipe_call = Mock(return_value=(dict(state="A", previous=False, observed=True, action="axpress"), False))
            it.call = Mock(return_value=(dict(error="unsupported_state", write_attempted=False,
                                               refusal_names_an_actual_dialog=refusal,
                                               failure_stage="preflight_blocking_dialog", operation=op), True))
            results = {}
            R.run_rows(it, [row], table["states"], results)
            self.assertEqual(results[op], result)
            self.assertEqual(it.recipe_call.call_count, 2 if after else 1)
            if result == "pass":
                it.by_menu.assert_called_with(["cancel"])

    def test_library_rows_check_disk_identity_and_inventory_not_shape(self):
        rows = {r["op"]: r for r in R.read_table()["recipes"]}
        it = R.Live.__new__(R.Live)
        with tempfile.TemporaryDirectory() as folder:
            first, second = Path(folder) / "user", Path(folder) / "app"
            for root in (first, second):
                (root / "Bass/Punchy Bottom.patch").mkdir(parents=True)
            (second / "Bass/Other.patch").mkdir()
            (second / "Keyboard/Acoustic Piano/Keys.patch").mkdir(parents=True)
            with patch.object(R, "PATCH_ROOTS", (first, second)):
                seen = it.read_patch_inventory()
                self.assertEqual(seen, dict(count=3, categories={"Bass":["Other", "Punchy Bottom"], "Acoustic Piano":["Keys"]}))
                expect = rows["tracks.scan_library"]["expect"]
                root = dict(candidatePatchCount=3, skippedDirectoryCount=0,
                            presetsByCategory={"Bass": ["Punchy Bottom", "Other"], "Acoustic Piano":["Keys"]})
                for change in ({}, dict(candidatePatchCount=4), dict(presetsByCategory={"Bass":["Punchy Bottom","Other"]}), dict(skippedDirectoryCount=1),
                               dict(presetsByCategory={"Bass": ["Other", "Fake"]})):
                    reply = dict(source="disk", root={**root, **change})
                    self.assertEqual(bool(R.unmet(expect, seen, seen, reply)), bool(change))
                path = it.read_bass_patch()
                expect = rows["tracks.resolve_path"]["expect"]
                reply = dict(exists=True, kind="leaf", loadable=True, source="disk", matchedPath=path)
                self.assertFalse(R.unmet(expect, path, path, reply))
                self.assertTrue(R.unmet(expect, path, path, dict(reply, matchedPath="Bass/Other")))
                self.assertTrue(R.unmet(expect, path, path, dict(reply, loadable=False)))
                for root in (first, second):
                    (root / "Bass/Punchy Bottom.patch").rmdir()
                with self.assertRaises(RuntimeError):
                    it.read_bass_patch()

    def test_preset_inventory_separates_user_and_factory_and_rejects_missing_files(self):
        expect = next(r["expect"] for r in R.read_table()["recipes"] if r["op"] == "tracks.scan_plugin_presets")
        with tempfile.TemporaryDirectory() as folder:
            factory, user = Path(folder) / "factory", Path(folder) / "user"
            for root in (factory, user):
                (root / "Compressor/Drums").mkdir(parents=True)
                (root / "Compressor/Drums/Test.pst").touch()
            with patch.object(R, "PRESET_ROOTS", (factory, user)):
                seen = R.Live.__new__(R.Live).read_compressor_presets()
                reply = dict(state="A", source="disk", complete=True, plugin="Compressor", preset_count=2,
                             factory_presets=[dict(name="Test", category="Drums", folder=str(factory / "Compressor"))],
                             user_presets=[dict(name="Test", category="Drums", folder=str(user / "Compressor"))])
                self.assertFalse(R.unmet(expect, seen, seen, reply))
                for change in (dict(user_presets=[]), dict(factory_presets=reply["user_presets"]),
                               dict(complete=False), dict(preset_count=1)):
                    self.assertTrue(R.unmet(expect, seen, seen, {**reply, **change}))

    def test_input_bus_change_needs_native_effect_inverse_and_stale_snapshot(self):
        op = "mixer.set_input_bus_verified"
        table = R.read_table()
        row, = [r for r in table["recipes"] if r["op"] == op]
        five, six = (dict(kind="bus", number=n) for n in (5, 6))
        for after, restored, error, result in (
                (six, five, "stale_snapshot", "pass"), (five, five, "stale_snapshot", "fail"),
                (six, six, "stale_snapshot", "fail"), (six, five, "invalid_params", "fail")):
            it = R.Live.__new__(R.Live)
            it.behind = it.typing = False
            it.pinned_document = None
            it.names = dict(strip0=Mock(side_effect=["first", "inverse", "negative"]))
            it.note, it.overlays, it.cleanup = Mock(), Mock(return_value=[]), Mock()
            it.whole = Mock(return_value=dict(tracks=[], regions=[], mixer=True))
            it.prepare_bus_input = Mock()
            it.read = Mock(side_effect=[[], five, five, five])
            it.settle = Mock(side_effect=[after, restored])
            it.recipe_call = Mock(side_effect=[(dict(state="A", before=five, after=six, changed=True), False),
                                               (dict(state="A", after=five), False)])
            it.call = Mock(return_value=(dict(error=error, write_attempted=False), True))
            it.edit_undo = Mock(return_value=True)
            results = {}
            R.run_rows(it, [row], table["states"], results)
            self.assertEqual(results[op], result)
            if result == "pass":
                it.prepare_bus_input.assert_called_once()
                self.assertEqual(it.recipe_call.call_args.args[1], dict(target_ref="inverse", destination=five,
                                                                       expected_current=six, replace_existing=True))
                self.assertEqual(it.call.call_args.args[1]["target_ref"], "negative")
                it.edit_undo.assert_called_once_with("input_setup", [], limit=4)

    def test_implicit_midi_setup_changes_only_its_dependents(self):
        table = R.read_table()
        rows = table["recipes"]
        first = R.recipe_fingerprints(rows, table["states"])
        table["states"]["midi_port"].append({"call": "system.health"})
        second = R.recipe_fingerprints(rows, table["states"])
        self.assertNotEqual(first["midi.send_note"], second["midi.send_note"])
        self.assertEqual(first["edit.copy"], second["edit.copy"])

    @patch.object(R, "MODAL_PROBES", R.MODAL_PROBES - R.EDIT_DIALOG)  # simulate a table with only the original parser negatives
    def test_resume_selects_missing_and_changed_rows_in_one_session(self):
        table = R.read_table()
        ops = ["edit.split", "edit.copy", "edit.paste", "project.inspect_session"]
        with tempfile.TemporaryDirectory() as folder, patch.object(R, "read_table", return_value=table):
            root = Path(folder)
            args = SimpleNamespace(out=root / "first", binary=__file__, only=",".join(ops[:3]),
                                   release=False, locale="ko-KR", resume=root, behind=False, typing=False)
            def session(args, out, rows, states, report):
                report["locale"] = args.locale
                report["results"].update({r["op"]: "parser only" if R.parser_only(r) else "pass" for r in rows})
                return True

            with patch.object(R, "session", side_effect=session) as start:
                self.assertEqual(R.live(args), 1)
                args.only = ",".join(ops)
                args.out = root / "second"
                table["states"]["region_cut_here"][1]["params"]["position"] = "2.1.1.1"
                self.assertEqual(R.live(args), 1)
                report = json.loads((args.out / "results.json").read_text())
                self.assertEqual(report["selected"], ["edit.split", "project.inspect_session"])
                self.assertEqual(start.call_count, 2)
                args.out = root / "third"
                args.only = "edit.split,edit.copy,project.inspect_session"
                self.assertEqual(R.live(args), 0)
                self.assertFalse(args.out.exists())
                self.assertEqual(start.call_count, 2)
                table["recipes"][4]["expect"]["changed"] = True
                self.assertEqual(R.live(args), 0)
                self.assertEqual(json.loads((args.out / "results.json").read_text())["selected"], ["edit.copy"])

    def test_resume_never_reuses_uncertain_evidence(self):
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            op = "edit.copy"
            args = SimpleNamespace(out=root / "seed", binary=__file__, only=op, release=False,
                                   resume=root, locale="ko-KR", behind=False, typing=False)
            def session(args, out, rows, states, report):
                report["locale"] = "ko-KR"
                report["results"][op] = "pass"
                return True

            with patch.object(R, "session", side_effect=session):
                self.assertEqual(R.live(args), 0)
            path = args.out / "results.json"
            original = json.loads(path.read_text())
            for i, change in enumerate([dict(complete=False), dict(error="timeout"), dict(sha256="other"),
                                        dict(locale="en-US"), dict(results={op: "fail"}),
                                        dict(fingerprints={}), dict(results={op: "parser only"})]):
                path.write_text(json.dumps({**original, **change}))
                with self.subTest(change=change), patch.object(R, "session", side_effect=session) as start:
                    args.out = root / str(i)
                    self.assertEqual(R.live(args), 0)
                    start.assert_called_once()
                    (args.out / "results.json").unlink()
            path.write_text(json.dumps(original))
            args.behind = True
            with patch.object(R, "session", side_effect=session) as start:
                self.assertEqual(R.live(args), 0)
                start.assert_called_once()

    def test_report_requires_exact_issues_and_successful_transport(self):
        expected = {"ok": False, "issues": ["missing_project"]}
        self.assertEqual(R.report_errors(expected, expected, False), [])
        self.assertTrue(R.report_errors(expected, expected, True))
        for changed in ({"ok": 0}, {"issues": []}, {"issues": ["missing_project", "other"]}):
            self.assertTrue(R.report_errors(expected, dict(expected, **changed), False))

    def test_input_leaf_requires_matching_bus_numbers(self):
        reader = Dumped([])
        self.assertTrue(reader.input_bus_leaf("Bus 5  (버스 5) ← Audio", 5))
        self.assertFalse(reader.input_bus_leaf("Bus 5  (버스 6)", 5))
        self.assertFalse(reader.input_bus_leaf("Bus 15", 5))

    def test_master_measurement_returns_only_a_borrowed_mixer_even_on_error(self):
        for visible in (False, True):
            live = R.Live.__new__(R.Live)
            live.ax, live.owned_mixer = Mock(), False
            live.pane = Mock(return_value="button")
            live.get = Mock(return_value=0)
            live.read_mixer_visible = Mock(side_effect=lambda: visible or live.owned_mixer)
            live.settle = Mock(side_effect=[True, False, True, False])
            live.strips = Mock(side_effect=[[dict(sliders=1, output=None, volume="-6.0 dB")], RuntimeError("AX")])
            self.assertEqual(live.read_master(), -6.0)
            self.assertFalse(live.owned_mixer)
            with self.assertRaisesRegex(RuntimeError, "AX"):
                live.read_master()
            self.assertFalse(live.owned_mixer)
            self.assertEqual(live.ax.perform.call_count, 0 if visible else 4)

    def test_sort_cleanup_restores_original_selection_only_on_the_original_rail(self):
        start = dict(tracks=["a", "b", "c", "d"], regions=["r"], mixer=True,
                     tracks_selected=[2], regions_selected=[0])
        end = dict(start, tracks_selected=[3], regions_selected=[])
        live = Mock()
        live.whole.return_value = start
        R.Live.restore_sort_selection(live, start, end, {})
        live.steps.assert_called_once_with([{"call": "tracks.select", "params": {"index": 2}}], {})
        live.restore_selection.assert_called_once_with(start)
        live.reset_mock()
        for changed in (dict(tracks=list("dcba")), dict(mixer=False), dict(regions=[])):
            with self.assertRaises(RuntimeError):
                R.Live.restore_sort_selection(live, start, dict(end, **changed), {})
        live.steps.assert_not_called()
        live.whole.return_value = end
        with self.assertRaisesRegex(RuntimeError, "selection not restored"):
            R.Live.restore_sort_selection(live, start, end, {})

    def test_unproved_pair_never_uses_matching_name_and_ordinal(self):
        live = Mock(names={"track0": "오디오 1"})
        live.call.return_value = ({"strips": {"rows": [{"name": "오디오 1", "mixer_strip_ref": "mix"}]},
                                   "associations": {"coverage": "unavailable", "rows": []}}, False)
        with patch.object(R.time, "sleep"), self.assertRaisesRegex(RuntimeError, "no uniquely associated"):
            R.Live.reference(live, 0)

    def test_reference_uses_assignment_and_ordinal_from_the_same_read(self):
        live = Mock(names={"track0": "Audio 1"})
        strips = {"rows": [{"name": "Audio 1", "mixer_strip_ref": "mix_1",
                            "send_slots": [{"state": "occupied_unknown_destination", "ordinal": 1}]}]}
        def snapshot(index):
            return {"strips": strips, "associations": {"coverage": "partial",
                    "rows": [{"track_index": index, "mixer_strip_ref": "mix_1"}]}}, False
        live.call.side_effect = [snapshot(3), snapshot(0)]
        with patch.object(R.time, "sleep"):
            self.assertEqual(R.Live.reference(live, 0), "mix_1")
        self.assertEqual(R.Live.send_ordinal(live), 1)
        self.assertEqual([c.args[0] for c in live.call.call_args_list], ["project.inspect_session"] * 2)

    def test_threshold_requires_both_selection_samples(self):
        before = dict(tracks_selected=[3], regions_selected=[])
        after = dict(tracks_selected=[0], regions_selected=[])
        reply = dict(target_identity=dict(track_index=0), observed_track_selection=dict(before=[3], after=[0]))
        self.assertEqual(R.effect_view(before, after, "threshold_selects_audio_1", reply), after)
        reply["observed_track_selection"]["before"] = [1]
        self.assertEqual(R.effect_view(before, after, "threshold_selects_audio_1", reply), before)

    def test_compressor_reports_both_selections(self):
        before = dict(tracks_selected=[2], regions_selected=[0], regions=[["MIDI", "help"]])
        after = dict(before, tracks_selected=[0], regions_selected=[])
        reply = dict(target_identity=dict(track_index=0), observed_track_selection=dict(before=[2], after=[0]))
        self.assertNotEqual(R.effect_view(before, after, "threshold_selects_audio_1", reply), after)
        reply["observed_region_selection"] = dict(regions_before=1, regions_after=1, selected_names_before=["MIDI"],
                                                  selected_names_after=[], selected_tracks_before=[3], selected_tracks_after=[])
        self.assertEqual(R.effect_view(before, after, "threshold_selects_audio_1", reply), after)
        reply["observed_region_selection"]["selected_tracks_before"] = [2]
        self.assertNotEqual(R.effect_view(before, after, "threshold_selects_audio_1", reply), after)

    def test_insert_requires_selection_disclosure_and_preserves_every_other_field(self):
        before = dict(tracks_selected=[3], regions_selected=[0], regions=[["MIDI", "help"]], mixer=True)
        after = dict(before, tracks_selected=[0], regions_selected=[])
        trace = dict(track_select_verified=True, requested_track=0)
        reply = dict(select_trace=trace)
        unselected = dict(before, regions_selected=[])
        self.assertEqual(R.effect_view(unselected, after, "insert_selects_audio_1", reply), after)
        self.assertEqual(R.effect_view(unselected, after, "insert_selects_audio_1", {}), unselected)
        self.assertEqual(R.effect_view(before, after, "insert_selects_audio_1", reply), before)
        reply["observed_region_selection"] = dict(regions_before=1, regions_after=1, selected_names_before=["MIDI"],
                                                  selected_names_after=[], selected_tracks_before=[3], selected_tracks_after=[])
        self.assertEqual(R.effect_view(before, dict(after, mixer=False), "insert_selects_audio_1", reply), after)

    def test_region_deselection_requires_two_matching_observations(self):
        start = dict(regions=[["MIDI", "help"]], regions_selected=[0])
        after = dict(start, regions_selected=[])
        evidence = dict(regions_before=1, regions_after=1, selected_names_before=["MIDI"],
                        selected_names_after=[], selected_tracks_before=[3], selected_tracks_after=[])
        def expected(fields):
            return R.effect_view(start, after, "clear_only_region", dict(observed_region_selection=fields))
        self.assertEqual(expected(evidence), after)
        for key in evidence:
            self.assertEqual(expected({k: v for k, v in evidence.items() if k != key}), start)

    def test_send_mode_requires_one_checked_mode_and_preserves_other_marks(self):
        self.assertEqual(R.checked_send_mode(["포스트 페이더", "Bus 5"]), {"mode": "post_fader", "other": ["Bus 5"]})
        self.assertEqual(R.checked_send_mode(["推子前"])["mode"], "pre_fader")
        self.assertEqual(R.checked_send_mode(["Post-balance"])["mode"], "post_pan")
        for marks in ([], ["Post Pan", "Pre Fader"], ["Bus 5"]):
            with self.assertRaises(RuntimeError):
                R.checked_send_mode(marks)

    def test_import_requires_a_fresh_save_even_before_edited_mark(self):
        it = Mock(copy=Path("/tmp/Recipes.logicx"), sequence_needs_save=True)
        it.get.return_value = False
        it.call.return_value = (dict(verified=True, document_path=str(it.copy), unsaved_changes=False,
                                     verify_source="file_mtime"), False)
        R.Live.save_rail(it)
        R.Live.save_rail(it)
        it.call.assert_called_once_with("project.save", {"path": str(it.copy)})
        it.sequence_needs_save = True
        it.call.return_value = (dict(verified=True, document_path="/tmp/Other.logicx"), False)
        with self.assertRaises(RuntimeError):
            R.Live.save_rail(it)

    def test_compact_read_uses_original_slider_scale_even_on_failure(self):
        live = Mock(original_zoom=0.8)
        live.snapshot.side_effect = RuntimeError("unreadable header")
        with self.assertRaises(RuntimeError):
            R.Live.whole(live)
        self.assertEqual([c.args for c in live.vertical_zoom.call_args_list], [(0.8,), (0.0,)])

    def test_pending_creation_needs_single_matching_path_for_cleanup(self):
        live = Mock(created_document=None)
        live.read_document_count.return_value = 1
        reply = dict(phase="created_project_window_pending", state="B", operation="project.new",
                     write_attempted=True, observed_document_path="/Music/Untitled.logicx")
        live.osa.return_value = "/Music/Other.logicx"
        R.Live.remember_created_document(live, reply, True)
        self.assertIsNone(live.created_document)
        live.osa.return_value = reply["observed_document_path"]
        R.Live.remember_created_document(live, reply, True)
        self.assertEqual(live.created_document, live.osa.return_value)

    def test_external_document_must_be_exact_created_project_and_alone(self):
        live = Mock(out=Path("/tmp/run"), created_document="/Music/Untitled.logicx")
        live.read_document_count.return_value = 1
        for paths in ["/Music/Other.logicx", "/tmp/run-other/X.logicx", "/Music/Untitled.logicx, /tmp/run/X.logicx"]:
            live.osa.return_value = paths
            with self.assertRaises(RuntimeError):
                R.Live.close_own(live)
        self.assertFalse(any(c.args == ("close every document saving no",) for c in live.osa.call_args_list))


    def test_empty_and_unknown_selections_never_start_a_session(self):
        rows = R.read_table()["recipes"]
        for only in ("", " ", "edit.undo,typo"):
            with self.assertRaises(SystemExit):
                R.select_rows(rows, only, False)
    def test_release_skips_only_after_reading_both_inputs(self):
        args = SimpleNamespace(only=None, release=True)
        rows = {r["op"]: r for r in R.read_table()["recipes"]}
        with tempfile.TemporaryDirectory() as folder, patch.object(R, "session") as session:
            path = Path(folder) / "list.json"
            with patch.object(R, "LIST", path):
                for contents in (None, "{", '{"schema":1,"entries":{}}', '{"schema":1,"entries":[{}]}'):
                    if contents is not None:
                        path.write_text(contents)
                    self.assertEqual(R.live(args), 1)
                path.write_text(json.dumps(dict(schema=1, entries=[dict(operation="edit.copy")])))
                with patch.object(R, "read_table", return_value=dict(states={}, recipes=[rows["edit.cut"], rows["edit.copy"]])):
                    self.assertEqual(R.live(args), 0)
                self.assertEqual(R.select_rows([rows["edit.copy"], rows["edit.undo"]], None, True), [rows["edit.undo"]])
                for contents in ("", '// recipes:begin\n#"""{"states":{},"recipes":[]}"""#\n// recipes:end'):
                    table = Path(folder) / "table.swift"
                    table.write_text(contents)
                    with patch.object(R, "TABLE", table):
                        self.assertEqual(R.live(args), 1)
            session.assert_not_called()

    @patch.object(R, "MODAL_PROBES", R.MODAL_PROBES - R.EDIT_DIALOG)  # simulate a table with only the original parser negatives
    def test_parser_refusal_does_not_pass_or_hide_an_operation_result(self):
        rows = {r["op"]: r for r in R.read_table()["recipes"]}
        it, results = Mock(), {}
        it.row.return_value = [], [], None, None
        self.assertTrue(R.run_rows(it, [rows["edit.undo"], rows["edit.copy"]], {}, results))
        self.assertEqual(results, {"edit.undo": "parser only", "edit.copy": "pass"})
        it.row.return_value = ["missing strict parameter refusal"], [], None, None
        R.run_rows(it, [rows["edit.undo"]], {}, results)
        self.assertEqual(results["edit.undo"], "fail")

    @patch.object(R, "MODAL_PROBES", R.MODAL_PROBES - R.EDIT_DIALOG)  # simulate a table with only the original parser negatives
    def test_broken_project_exception_and_timeout_leave_a_complete_accounting(self):
        for problem in (([], ["tracks"], [], []), RuntimeError("broken"), SystemExit("alarm")):
            with self.subTest(problem=problem), tempfile.TemporaryDirectory() as folder:
                args = SimpleNamespace(out=folder, binary=__file__, only="edit.copy,edit.paste", release=False)
                it = Mock()
                it.row.side_effect = [problem, ([], [], [], [])]

                def session(args, out, rows, states, report):
                    report["locale"] = "en-US"
                    return R.run_rows(it, rows, states, report["results"])

                with patch.object(R, "session", session):
                    self.assertEqual(R.live(args), 1)
                report = json.loads((Path(folder) / "results.json").read_text())
                self.assertEqual(report["sha256"], R.sha256(__file__))
                interrupted = isinstance(problem, SystemExit)
                self.assertEqual(report["complete"], not interrupted)
                self.assertNotEqual(report["results"]["edit.copy"], "pass")
                self.assertEqual(report["results"]["edit.paste"], "not run" if interrupted else "parser only")
                self.assertEqual(it.row.call_count, 1 if interrupted else 2)
                self.assertEqual(it.cleanup.call_count, it.row.call_count)
                self.assertEqual(it.recover.call_count, 0 if interrupted else 1)

    def test_cleanup_cancels_nested_ui_and_preserves_existing_windows(self):
        it = Mock(owned_mixer=False)
        it.overlays.side_effect = [["menu", "sheet", "dialog", "old"], ["sheet", "dialog", "old"],
                                   ["dialog", "old"], ["old"]]
        it.get.side_effect = lambda e, key: {"AXRole": "AXMenu" if e == "menu" else "AXWindow",
                                             "AXCancelButton": e + "-cancel"}.get(key)
        it.dismiss.side_effect = lambda e: R.Live.dismiss(it, e)
        it.ax.perform.return_value = 0
        with patch.object(R.time, "sleep"):
            R.Live.cleanup(it, ["old"])
        self.assertEqual([c.args for c in it.ax.perform.call_args_list],
                         [("menu", "AXCancel"), ("sheet-cancel", "AXPress"), ("dialog-cancel", "AXPress")])

    def test_popup_without_ax_menu_is_closed_only_for_its_owner(self):
        it, quartz = Mock(), Mock()
        owned, old = ("popup", 123, 5), ("popup", 123, 3)
        it.overlays.side_effect = [[owned, old], [old]]
        it.popup_windows.return_value = [owned, old]
        it.front.return_value = "com.apple.logic10"
        with patch.dict(R.sys.modules, {"Quartz": quartz}), patch.object(R.time, "sleep"):
            R.Live.cleanup(it, [old])
        self.assertEqual([c.args[0] for c in quartz.CGEventPostToPid.call_args_list], [123, 123])

    def test_cleanup_exception_cannot_pass_or_stop_the_next_row(self):
        it, results = Mock(), {}
        it.row.side_effect = [([], [], None, None), ([], [], None, None)]
        it.cleanup.side_effect = [RuntimeError("open sheet"), None, None]
        rows = {r["op"]: r for r in R.read_table()["recipes"]}
        R.run_rows(it, [rows["system.dialog_state"], rows["edit.copy"]], {}, results)
        self.assertEqual(results, {"system.dialog_state": "fail", "edit.copy": "pass"})
        it.recover.assert_called_once()

    def test_only_a_reported_single_deselection_is_accounted_for(self):
        prior = dict(regions=["one"], regions_selected=[0], tracks_selected=[3])
        now = dict(prior, regions_selected=[])
        reply = dict(state="B", reason="readback_mismatch", verified=False, selected_before=1,
                     selected_after=0, regions_before=1, regions_after=1)
        self.assertEqual(R.effect_view(prior, now, "deselect_only_region", reply), now)
        for field in reply:
            partial = dict(reply)
            del partial[field]
            self.assertNotEqual(R.effect_view(prior, now, "deselect_only_region", partial), now)
        self.assertNotEqual(R.effect_view(prior, now, "deselect_only_region", reply), dict(now, tracks_selected=[1]))

    def test_drummer_cannot_hide_an_edit_to_an_existing_region(self):
        start = dict(regions=[["old"]], regions_selected=[0])
        after = dict(regions=[["new"], ["old"]], regions_selected=[0], tracks_selected=[3])
        reply = dict(observed_region_selection=dict(regions_before=1, regions_after=2, selected_names_before=["old"],
                                                   selected_names_after=["new"], selected_tracks_after=[3]), observed_track_index=3)
        effect = "selected_session_player_region"
        self.assertEqual(R.effect_view(start, after, effect, reply)["regions"], after["regions"])
        for bad in (dict(after, regions=["new", "edited"]), dict(after, regions_selected=[1]),
                    dict(after, regions=["new", "extra", "old"])):
            self.assertEqual(R.effect_view(start, bad, effect, reply), start)
        self.assertEqual(R.effect_view(start, after, effect, {}), start)

    def test_recording_snapshot_reads_the_live_checkbox(self):
        live = Mock(apart=False, labels=json.loads(R.LEDGER.read_text())["labels"])
        live.headers.return_value, live.regions.return_value = ["header"], []
        live.ax.children.return_value = ["name", "box"]
        fields = {"name": {"AXRole": "AXTextField", "AXDescription": "instrument"},
                  "box": {"AXRole": "AXCheckBox", "AXDescription": "녹음 중 녹음 활성화", "AXValue": 1},
                  "header": {"AXSelected": True}}
        live.get.side_effect = lambda node, key: fields[node].get(key)
        self.assertEqual(R.Live.snapshot(live)["tracks"][0]["armed"], 1)
        fields["box"]["AXDescription"] += " extra"
        self.assertNotIn("armed", R.Live.snapshot(live)["tracks"][0])

    def test_record_accounts_for_only_the_selected_tracks_arm_bit(self):
        before = dict(tracks=[dict(armed=0, mute=0) for _ in range(4)], tracks_selected=[3])
        after = dict(before, tracks=before["tracks"][:3] + [dict(armed=1, mute=0)])
        reply = {"observed_record_arm": {"track": 3, "before": False, "after": True}}
        expected = R.effect_view(before, after, "arm_selected_track_3", reply)
        self.assertEqual(expected, after)
        self.assertNotEqual(R.effect_view(before, after, "arm_selected_track_3", {}), after)
        after["tracks"][3]["mute"] = 1
        self.assertNotEqual(expected, after)

    def test_marker_name_cell_is_read_once_and_partial_tables_are_retried(self):
        it = Mock()
        it.app.return_value = "app"
        it.ax.walk.return_value = [("table", 0)]
        it.get.side_effect = lambda obj, key: {"app": ["window"], "table": {
            "AXRole": "AXTable", "AXRows": ["one", "two"]}.get(key), "name": "Marker"}[obj]
        cells = [0, 1, "cell", 3]
        it.ax.children.side_effect = [cells, ["name"], cells, [], cells, ["name"], cells, ["name"]]
        self.assertEqual(R.Live.read_marker_window(it), [])
        self.assertEqual(R.Live.read_marker_window(it), ["Marker", "Marker"])

    def test_marker_count_does_not_call_delete(self):
        it = Mock()
        it.read_markers.return_value = ["same", "same", "last"]
        self.assertEqual(R.Live.read_marker_count(it), 3)
        it.call.assert_not_called()

    def test_live_menu_titles_identify_each_locale(self):
        it = Mock()
        it.get.side_effect = lambda obj, key: obj
        for loc in R.LOCALES:
            it.ax.children.return_value = [k.title for k in R.census_menus(loc).kids]
            self.assertEqual(R.Live.locale(it), loc)
        it.ax.children.return_value = []
        with self.assertRaises(RuntimeError):
            R.Live.locale(it)

    def test_threshold_uses_named_insert_in_reverse_ax_order_and_closes_on_error(self):
        for value in (40, "bad"):
            live = Mock(names={"track0": "Audio 1"})
            live.strip.return_value = {"name": "Audio 1"}
            live.mixer_area.return_value = "area"
            live.app.return_value = "app"
            children = {"area": ["strip"], "strip": ["comp", "eq"], "comp": ["open"], "eq": ["other"]}
            live.ax.children.side_effect = children.get
            live.ax.walk.return_value = [("threshold", 1)]
            windows = ["original"]
            def press(button, action):
                self.assertEqual(action, "AXPress")
                if button == "open":
                    windows.append("editor")
                else:
                    self.assertEqual(button, "close")
                    windows.remove("editor")
            live.ax.perform.side_effect = press
            roles = dict(strip="AXLayoutItem", comp="AXGroup", eq="AXGroup", open="AXButton",
                         other="AXButton", threshold="AXSlider")
            descriptions = dict(comp="Compressor", eq="Channel EQ", threshold="Threshold")
            live.get.side_effect = lambda e, k: {"AXRole": roles.get(e), "AXDescription": descriptions.get(e),
                "AXWindows": windows, "AXCloseButton": "close", "AXValue": value}.get(k)
            if value == "bad":
                with self.assertRaises(ValueError):
                    R.Live.read_threshold(live)
            else:
                self.assertEqual(R.Live.read_threshold(live), value)
            self.assertEqual(windows, ["original"])

    def test_missing_readers_never_prepare_the_plugin(self):
        self.assertFalse([r for r in R.read_table()["recipes"] if R.missing_reader(r)])
        rows = [dict(op="plugins.get_param_verified", read="missing_reader")]
        it, results = Mock(), {}
        R.run_rows(it, rows, {}, results)
        self.assertEqual(results, {"plugins.get_param_verified": "no reader"})
        it.row.assert_not_called()

    def test_preservation_is_scoped_to_the_effect(self):
        a, b = dict(name="A", mute=False), dict(name="B", mute=False)
        view = dict(tracks=[a, b], regions_selected=[0], tracks_selected=[1])
        row = dict(op="tracks.select", read="tracks_selected", undo=[])
        self.assertFalse(R.changed(view, dict(view, tracks_selected=[0]), row))
        self.assertTrue(R.changed(view, dict(view, regions_selected=[1]), row))
        moved = dict(view, tracks=[a, dict(b, mute=True)])
        self.assertTrue(R.changed(view, moved, dict(row, moves=["mute:0"])))
        self.assertFalse(R.changed(view, moved, dict(row, moves=["mute:1"])))
        create = dict(op="tracks.create_audio", read="tracks", undo="edit")
        self.assertTrue(R.changed(view, dict(view, tracks=[a, dict(b, name="C"), {}]), create))
        self.assertFalse(R.changed(view, dict(view, tracks=[a, {}, b]), create))
        self.assertTrue(R.changed(view, moved, dict(row, read="tracks")))

    def test_empty_saga_requires_a_non_error_validation_report(self):
        rows = {r["op"]: r for r in R.read_table()["recipes"]}
        it = Mock(behind=False, typing=False, pinned_document=None, names={"saga_steps": [], "saga_key": "test"})
        it.read.return_value = it.settle.return_value = []
        it.whole.return_value = {}
        it.recipe_call.return_value = (dict(ok=True, writes_performed=0), False)
        report = dict(ok=False, issues=[dict(code="empty_plan")], writes_performed=0)
        row = rows["system.saga_preflight"]
        it.call.return_value = (report, False)
        self.assertEqual(R.Live.row(it, row, {})[:2], ([], []))
        for reply, refused in [(report, True), ({}, False), (dict(report, ok=True), False),
                               (dict(report, ok=0), False), (dict(report, writes_performed=1), False),
                               (dict(report, issues=[dict(code="other")]), False)]:
            it.call.return_value = (reply, refused)
            self.assertTrue(any("report" in w for w in R.Live.row(it, row, {})[0]))
        self.assertNotIn("report", rows["system.saga_execute"]["refuse"])

    def test_refusal_cannot_move_selection(self):
        it = Mock(behind=False, typing=False, pinned_document=None, names={})
        it.read.return_value = it.settle.return_value = True
        it.recipe_call.return_value = ({}, False)
        it.call.return_value = ({}, True)
        view = {"tracks_selected": [0]}
        it.whole.side_effect = [view] * 5 + [{"tracks_selected": [1]}, view]
        row = dict(op="project.is_running", read="logic_running", expect={"is": True},
                   undo=[], refuse={"params": {}})
        _, lost, *_ = R.Live.row(it, row, {})
        self.assertIn("refusal changed state", lost)

    def mixer_ops(self):
        return {
            "mixer." + name + "_verified" for name in (
                "get_output", "set_output", "get_input_bus", "set_send_output", "get_send_destination",
                "get_send_bypass", "set_send_bypass", "set_send_level", "set_send_mode",
                "ensure_aux_bus", "remove_aux_bus")}

    def test_ten_locale_promotions_run_again_at_release(self):
        expected = self.mixer_ops()
        rows = R.read_table()["recipes"]
        with patch.object(R, "LIST", self.promoted_list()):
            selected = {r["op"] for r in R.select_rows(rows, None, True)}
        self.assertTrue(expected <= selected, expected - selected)

    def test_association_proofs_follow_swift_producer(self):
        with tempfile.TemporaryDirectory() as folder, patch.object(R, "REPO", Path(folder)):
            producer = R.REPO / "Sources/LogicProMCP/Channels/AccessibilityChannel+SelectionAssociation.swift"
            producer.parent.mkdir(parents=True)
            producer.write_text('''var source = "default"
                // source: "retired"
                let source = held
                    ? "first"
                    : "second"
                Pair(track: track, strip: strip, source: "third", reason: "unproven")
            ''')
            self.assertEqual(R.association_sources(), {"default", "first", "second", "third"})
            producer.write_text('// source: "retired"')
            with self.assertRaises(ValueError):
                R.association_sources()

    def test_population_requires_indexed_selection_physical_pairs_and_sources(self):
        seen = dict(names=["A","B"], selected=[1], strips=["B","A"], pairs=[1,0])
        reply = dict(sources=dict(tracks="ax_request_read", strips="ax_request_read", expected_count="project_file"),
                     tracks=dict(rows=[dict(track_index=i, row=i, name=n, is_selected=i==1, track_ref=n)
                                       for i,n in enumerate(seen["names"])]),
                     strips=dict(rows=[dict(strip_index=i, name=n, mixer_strip_ref="m"+n)
                                       for i,n in enumerate(seen["strips"])]),
                     associations=dict(rows=[dict(track_index=i, track_ref=n, mixer_strip_ref="m"+n,
                                                   source=sorted(R.association_sources())[0])
                                             for i,n in enumerate(seen["names"])]))
        row, = R.select_rows(R.read_table()["recipes"], "project.inspect_session", False)
        self.assertFalse(R.unmet(row["expect"], seen, seen, reply))
        for source in R.association_sources():
            for link in reply["associations"]["rows"]:
                link["source"] = source
            self.assertFalse(R.unmet(row["expect"], seen, seen, reply))
        with patch.object(R, "association_sources", return_value={"new_proof"}):
            self.assertTrue(R.unmet(row["expect"], seen, seen, reply))
            changed = json.loads(json.dumps(reply))
            for link in changed["associations"]["rows"]:
                link["source"] = "new_proof"
            self.assertFalse(R.unmet(row["expect"], seen, seen, changed))
        for field, key, value in (("tracks","is_selected",None), ("tracks","track_index",1),
                                  ("associations","mixer_strip_ref","mB"), ("associations","source","name")):
            bad = json.loads(json.dumps(reply))
            bad[field]["rows"][0][key] = value
            self.assertTrue(R.unmet(row["expect"], seen, seen, bad))
        for update in (dict(associations=dict(rows=[])), dict(sources={})):
            self.assertTrue(R.unmet(row["expect"], seen, seen, dict(reply, **update)))

    @patch.object(R, "MODAL_PROBES", R.MODAL_PROBES - R.EDIT_DIALOG)  # simulate a table with only the original parser negatives
    def test_only_complete_same_binary_results_can_cut_the_list(self):
        unread = patch.object(R, "missing_reader", lambda row: row["op"] == "plugins.get_param_verified" and "threshold")
        with unread, tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            ledger = root / R.LIST.name
            md = root / "NOT_QUALIFIED_ON_LOGIC13.md"
            for source in (R.LIST, R.LIST.with_name(md.name), R.REPO / "README.md"):
                (root / source.name).write_bytes(source.read_bytes())
            digest = R.sha256(__file__)
            op = "audio.analyze_file"
            # Keep this promotion test independent of which operations have
            # already qualified. Seed only the temporary copy, preserving the
            # list size that the copied README independently checks.
            data = json.loads(ledger.read_text())
            if not any(entry["operation"] == op for entry in data["entries"]):
                data["entries"][0]["operation"] = op
                ledger.write_text(json.dumps(data))
            results = {op: "pass", "plugins.get_param_verified": "pass",
                       "edit.undo": "pass", "edit.paste": "parser only"}
            for loc in R.LOCALES:
                path = root / loc / "results.json"
                path.parent.mkdir()
                report = dict(sha256=digest, locale=loc, complete=True, selected=list(results), results=results)
                path.write_text(json.dumps(report))
            self.assertFalse(R.eligible(root, digest))
            table = R.read_table()
            keys = R.recipe_fingerprints(table["recipes"], table["states"])
            report.update(mode="front", fingerprints={k:keys[k] for k in results})
            for loc in R.LOCALES:
                (root / loc / "results.json").write_text(json.dumps(dict(report, locale=loc)))
            for change in (dict(complete=False), dict(sha256="other"), dict(locale=R.LOCALES[0]),
                           dict(results=dict(results, **{op: "fail"})),
                           dict(results=dict(results, **{op: "not run"}))):
                path.write_text(json.dumps(dict(report, **change)))
                self.assertFalse(R.eligible(root, digest))
            path.write_text(json.dumps(dict(report, results={})))
            with self.assertRaises(ValueError):
                R.eligible(root, digest)
            path.write_text(json.dumps(report))
            self.assertEqual(R.eligible(root, digest), {op})
            original = json.loads(ledger.read_text())
            original["entries"] = [e for e in original["entries"] if e["operation"] != op]
            with patch.object(R, "LIST", ledger), patch.object(R, "REPO", root):
                R.promote(root, __file__)
            self.assertEqual(json.loads(ledger.read_text()), original)
            self.assertNotIn(f"`{op}`", md.read_text())
            self.assertIn(f"Listed operations: {len(original['entries'])}", md.read_text())
            self.assertIn(f"{len(original['entries'])} of the ", (root / "README.md").read_text())

    def test_the_table_agrees_with_the_documents_and_the_menu_censuses(self):
        self.assertEqual(R.check(R.LEDGER), 0)

    def test_a_midi_file_is_read_with_running_status_and_skipped_metadata(self):
        track = (b"\x00\xff\x03\x02ab" b"\x00\x90\x3c\x64" b"\x83\x60\x3c\x00" b"\x00\x40\x50" b"\x81\x70\x80\x40\x00" b"\x00\xff\x2f\x00")
        data = b"MThd" + struct.pack(">IHHH", 6, 0, 1, 480) + b"MTrk" + struct.pack(">I", len(track)) + track
        with tempfile.TemporaryDirectory() as folder:
            path = Path(folder) / "a.mid"
            path.write_bytes(data)
            self.assertEqual(R.smf(path), [[0.0, 60, 100, 1.0], [1.0, 64, 80, 0.5]])

    def test_reply_pitches_uses_length_not_controller_number_or_localized_status(self):
        rows = [{"Num": {"slider_value": 110}, "Length/Info": {}, "Status": {"value_description": "컨트롤"}},
                *[{"Num": {"slider_value": pitch}, "Length/Info": {"group_slider_values": [0, 0, 3, 48]}}
                  for pitch in (64, 60)]]
        after = [[0, 60, 100, 1], [1, 64, 90, 1]]
        self.assertEqual(R.unmet({"reply_pitches": True}, None, after, {"raw_rows": rows}), [])
        rows[1]["Length/Info"] = {}
        self.assertEqual(R.unmet({"reply_pitches": True}, None, after, {"raw_rows": rows}), ["reply_pitches"])

    def test_an_answer_that_says_something_else_than_the_reading_is_no_proof(self):
        bus = {"kind": "bus", "number": 5}
        self.assertEqual(R.unmet({"agrees": "current"}, None, bus, {"current": {**bus, "name": "Bus 5"}}), [])
        self.assertEqual(R.unmet({"agrees": "current"}, None, bus, {"current": {"kind": "bus", "number": 6}}), ["agrees"])
        self.assertEqual(R.unmet({"agrees": "current"}, None, bus, {}), ["agrees"])
        self.assertEqual(R.unmet({"reply_has_all": True}, None, [], {"names": []}), ["reply_has_all"])

    def test_a_strip_is_read_the_same_in_korean_and_in_english(self):
        dumps = json.loads(DUMPS.read_text())["dumps"]
        for locale in ("ko-KR", "en-US"):
            empty, sent, other = [Dumped(d["elements"]).strip(d["elements"][0]) for d in dumps if d["locale"] == locale][:3]
            self.assertEqual((empty["name"], empty["output"], empty["sends"]), ("Audio 1", {"kind": "stereo_output"}, []))
            self.assertEqual(sent["sends"], [[{"kind": "bus", "number": 256}, False]])
            self.assertEqual(sent["levels"], ["-\u221e"])
            self.assertEqual(other["inserts"], [["E-Piano", False]])

    def test_the_release_run_leaves_the_gate_its_own_rows(self):
        rows = {r["op"]: r for r in R.read_table()["recipes"]}
        for op in ("edit.cut", "edit.redo", "tracks.select"):
            self.assertFalse(R.released(rows[op]), op)
        for op in ("edit.copy", "midi.send_note", "edit.undo", "tracks.stack"):
            self.assertTrue(R.released(rows[op]), op)


class ChordReadingTests(unittest.TestCase):
    def test_group_members_have_independent_positions(self):
        labels = json.loads(R.LEDGER.read_text())["labels"]
        desc = "코드 그룹 c major, d major/f sharp"
        help_text = "코드 그룹은 3 마디 에서 시작하여 4 마디 , c major 3 마디 , d major/f sharp 3 마디 3 비트 에서 끝납니다."
        rows = R.chord_rows(labels, desc, help_text)
        self.assertEqual(rows, [[3, 1, "c major"], [3, 3, "d major/f sharp"]])
        for bad in ("", "2 디비전", "3 비트 2 디비전"):
            with self.assertRaises(ValueError):
                R.chord_rows(labels, desc, help_text.split("d major")[0] + bad)
        with self.assertRaises(ValueError):
            R.chord_rows(labels, desc, help_text.replace("3 비트", "3 비트 2 디비전"))
        self.assertEqual(R.chord_rows(labels, "Chord group c major", "3 bars to 4 bars"), [[3, 1, "c major"]])

    def test_undo_extension_is_part_of_next_chord(self):
        labels = json.loads(R.LEDGER.read_text())["labels"]
        name = "e minor sharp 9/g sharp"
        desc = "chord group c major, " + name
        help_text = f"Chord group starts at 3 bars and ends at 4 bars , c major 3 bars , {name} 3 bars 3 beats . Chord."
        self.assertEqual(R.chord_rows(labels, desc, help_text), [[3, 1, "c major"], [3, 3, name]])
        for bad in (help_text.replace("3 bars ,", "3 bars 2 divisions ,"), help_text.replace("9/", "7/")):
            with self.assertRaises(ValueError):
                R.chord_rows(labels, desc, bad)

    def test_read_requires_same_positions_and_names(self):
        rows = [[3, 3, "d major/f sharp"]]
        chord = dict(start_bar=3, start_beat=3, start_position="3.3", name=rows[0][2])
        for beat in (1, 3):
            reply = dict(chords=[dict(chord, start_beat=beat)], count=1)
            self.assertEqual(bool(R.unmet({"chord_reply": True}, rows, rows, reply)), beat != 3)


class ReviewTests(unittest.TestCase):
    def test_no_close_with_an_unsaved_document(self):
        import probe_1723 as g
        it = Mock(pinned_document="/a.logicx")
        it.osa.return_value = "/a.logicx, missing value"
        with self.assertRaises(RuntimeError):
            g.close_pinned(it, Path("/a.logicx"))
        self.assertFalse(any("close" in str(c) for c in it.osa.call_args_list))
        it.osa.side_effect = ["/a.logicx", "1", "", "0"]
        g.close_pinned(it, Path("/a.logicx"))
        self.assertIn('whose path is "/a.logicx"', str(it.osa.call_args_list[-2]))

    def test_menu_reads_group_members_and_checks_confirmed_bass(self):
        import probe_menu_interruptions as menu
        it = menu.LiveMenu.__new__(menu.LiveMenu)
        it.ax, it.chord_lane, it.note = Mock(), Mock(return_value="lane"), Mock()
        it.labels = menu.LABELS
        it.ax.f = {"AXUIElementCopyAttributeValue": lambda *_: (0, ["group"])}
        attrs = dict(AXRole="AXGroup", AXDescription="chord group c major, d major/f sharp",
                     AXHelp="c major 3 bars, d major/f sharp 3 bars 3 beats")
        it.get = lambda e,k: attrs[k]
        rows = it.read_chords()
        self.assertEqual(rows, [[3, 1, "c major"], [3, 3, "d major/f sharp"]])
        reply = dict(cancel_received="after_change", created_at_bar=3, created_at_beat=3,
                     steps_confirmed=["create", "root", "quality", "bass"], observed_at_bar=["d major/f sharp"])
        for name in ("d major", "d major/f", "d minor/f sharp", "c major/f sharp"):
            self.assertFalse(menu.agrees("edit.write_chord", rows[:1], rows[:1]+[[3,3,name]],
                                         dict(reply, observed_at_bar=[name])))
        self.assertFalse(menu.agrees("edit.write_chord", rows[:1], rows[1:], reply))
        self.assertFalse(menu.agrees("edit.write_chord", rows[:1], rows+rows[1:], reply))
        partial = dict(reply, steps_confirmed=["create", "root"], observed_at_bar=["d major"])
        self.assertTrue(menu.agrees("edit.write_chord", rows[:1], rows[:1]+[[3,3,"d major"]], partial))

    def test_chord_lane_waits_only_until_shown_then_closed(self):
        it = R.Live.__new__(R.Live)
        it.chord_track = Mock(side_effect=[None, "lane", "lane", None])
        it.press_menu, it.note, it.ax = Mock(), Mock(), Mock()
        it.ax.f = {"AXUIElementCopyAttributeValue": lambda *_: (0, [])}
        with patch.object(R.time, "sleep") as sleep:
            self.assertEqual(it.read_chords(), [])
            sleep.assert_not_called()
        self.assertEqual(it.press_menu.call_count, 2)

    def test_chord_members_and_menu(self):
        import probe_menu_interruptions as menu
        rows = [[3, 1, "c major"], [3, 3, "d major/f sharp"]]
        reply = dict(cancel_received="after_change", created_at_bar=3, created_at_beat=3,
                     steps_confirmed=["create", "root", "quality", "bass"], observed_at_bar=["d major/f sharp"])
        self.assertTrue(menu.agrees("edit.write_chord", rows[:1], rows, reply))
        self.assertFalse(menu.agrees("edit.write_chord", rows[:1], rows,
                                     dict(reply, steps_confirmed=["root", "quality", "bass"])))
        for field in ("created_at_beat", "steps_confirmed"):
            incomplete = {k: v for k, v in reply.items() if k != field}
            self.assertFalse(menu.agrees("edit.write_chord", rows[:1], rows, incomplete))
        self.assertFalse(menu.agrees("edit.write_chord", rows[:1], rows, dict(reply, state="A", steps_confirmed=["create", "root"])))
        self.assertFalse(menu.agrees("edit.write_chord", rows[:1], rows[:1]+[[3,2,rows[1][2]]], reply))
        it = R.Live.__new__(R.Live)
        it.labels = json.loads(R.LEDGER.read_text())["labels"]
        it.chord_track, it.note, it.ax = Mock(return_value="lane"), Mock(), Mock()
        it.ax.f = {"AXUIElementCopyAttributeValue": lambda *_: (0, ["group"])}
        attrs = dict(AXRole="AXGroup", AXDescription="chord group c major, d major/f sharp",
                     AXHelp="c major 3 bars, d major/f sharp 3 bars 3 beats")
        it.get = lambda e,k: attrs[k]
        self.assertEqual(it.read_chords(), rows)
        self.assertEqual(it.chord_members, [r[2] for r in rows])
        self.assertEqual(len(it.chord_descriptions), 1)
        attrs["AXDescription"] = "unknown"
        with self.assertRaises(ValueError):
            it.read_chords()

    def test_chord_receipt_requires_verified_ax_member(self):
        import probe_1588 as p
        rows = [[3, 1, "c major"], [3, 3, "e minor"]]
        target = dict(bar=3, beat=3)
        reply = dict(target, observed="e minor", verified=True, success=True)
        self.assertTrue(p.chord_receipt(target, reply, rows))
        for key, bad in (("bar", 4), ("beat", 1), ("observed", "c major"), ("verified", False), ("success", False)):
            self.assertFalse(p.chord_receipt(target, dict(reply, **{key: bad}), rows))
            self.assertFalse(p.chord_receipt(target, {k:v for k,v in reply.items() if k != key}, rows))
        self.assertFalse(p.chord_receipt(target, reply, rows + rows[1:]))

    def test_chord_context_includes_subdivision_tick_and_stop(self):
        import probe_1588 as p
        it = Mock()
        it.read_stopped_position.side_effect = [[1,2,2,120,False], [1,2,1,1,False], ValueError("playing")]
        self.assertNotEqual(p.chord_context(it), p.chord_context(it))
        with self.assertRaises(ValueError):
            p.chord_context(it)

    def test_chord_popover_button_dump(self):
        from probe_1588 import editor_buttons
        it = Mock()
        tree = {"window": ["pop"], "pop": ["root", "bass"], "root": [], "bass": []}
        it.ax.children.side_effect = tree.get
        roles = dict(window="AXWindow", pop="AXPopover", root="AXButton", bass="AXButton")
        it.get.side_effect = lambda e, k: dict(AXRole=roles[e], AXDescription=e, AXValue="D" if e == "root" else None).get(k)
        it.ax.frame.return_value = (0, 1, 316, 551)
        rows = editor_buttons(it, "window")
        self.assertEqual([r["description"] for r in rows], ["root", "bass"])
        self.assertEqual(rows[0]["value"], "D")
        self.assertEqual(rows[1]["frame"], (0, 1, 316, 551))

    def test_rename_reply(self):
        import probe_1588 as p
        target = dict(track=3, start_bar=1, current_name="old", name="new")
        reply = dict(track=3, start_bar=1, current_name="old", requested="new", observed="new")
        self.assertTrue(p.rename_matches(target, reply, "new"))
        for key in ("track", "start_bar", "observed"):
            self.assertFalse(p.rename_matches(target, {**reply, key: "wrong"}, "new"))


    def test_gain_checks_each_display_and_saved_word(self):
        import probe_1723 as g
        words = [(38400, 0, 1 << 30), (42240, 0, 1 << 29)]
        lane = dict(plugin="Gain", slot=1, parameter_number=4, parameter="Gain", unit="dB", point_count=2,
                    points=[dict(tick=38400, bar=1, raw=.5, value=-10), dict(tick=42240, bar=2, raw=.25, value=-20)])
        g.verify_lane(lane, words, [-100, -200], [-100, -200])
        for bad in (dict(lane, unit="0_to_1"), dict(lane, points=lane["points"][::-1])):
            with self.assertRaises(ValueError):
                g.verify_lane(bad, words, [-100, -200], [-100, -200])
        with self.assertRaises(ValueError):
            g.verify_lane(lane, words, [-100, -100], [-100, -200])

    def test_transient_warning_or_write_invalidates_edit(self):
        from probe_884 import safe_samples
        clear = (0, 0, ("read",), False)
        self.assertTrue(safe_samples([clear, clear]))
        for bad in [(1, 0, ("read",), False), (0, 0, ("write",), False), (0, 0, (), True), (None, 0, (), False)]:
            self.assertFalse(safe_samples([clear, bad, clear]))
        self.assertFalse(safe_samples([]))

    def test_fade_reference_appends_oscillator_after_preset_effects(self):
        import probe_884 as p
        with tempfile.TemporaryDirectory() as folder:
            it = Mock(copy=Path(folder) / "Source.logicx")
            it.read_logic_version.return_value = "13.0"
            with patch.object(p, "saved", return_value={p.TRACK: {}}), \
                    patch.object(p, "opened") as opened, \
                    patch.object(p, "monitored_edit", side_effect=RuntimeError("captured setup")) as edit:
                with self.assertRaisesRegex(RuntimeError, "captured setup"):
                    p.measure(it, [])
                opened.assert_called_once_with(it, it.copy)
                tone, first, rest = edit.call_args.args[3]
                self.assertEqual(tone, dict(field="plugin_insert", channel="Inst 2", value="Test Oscillator"))
                self.assertEqual([first["field"], rest["field"]], ["import_midi", "import_midi"])

    def test_fade_diagnostic_seeks_with_transport_stopped(self):
        import probe_884 as p
        it, stopped, faders = Mock(), Mock(), Mock()
        with patch.object(p, "seek") as seek:
            p.trace_faders(it, stopped, faders)
            self.assertEqual([c.args[1:] for c in seek.call_args_list],
                             [(1, 1), (8, 3), (9, 4), (10, 4), (1, 1)])
            self.assertEqual(faders.call_count, 5)
            stopped.side_effect = RuntimeError("playing")
            with self.assertRaisesRegex(RuntimeError, "playing"):
                p.trace_faders(it, stopped, faders)
            self.assertEqual(seek.call_count, 5)

    def test_two_point_cycle_reports_silent_lead_and_held_tail(self):
        from probe_884 import fade_reading
        reference = [7000] * 800
        faded = [0] * 600 + reference[600:]
        result = fade_reading(reference, faded)
        self.assertEqual(result["early_ratio"], [0, 0])
        self.assertEqual(result["tail_ratio"], [1, 1])
        self.assertEqual(result["first_audible_seconds"], 15)
        self.assertEqual(result["flat_tail_pairs"], 199)
        self.assertIsNone(fade_reading([0] * 800, faded)["early_ratio"])

    def test_donor_requires_output_folder_and_falling_audio(self):
        from measure_884_two_points import donor_pair, falling
        from probe_884 import VOLUME
        events = [(38400, 0, 90, "50000000009600000000005a07000000"), (48000, 0, 0, "5000000080bb00000000000007000000")]
        lane = {VOLUME: [(38400, 0, 90 << 24), (48000, 0, 0)]}
        self.assertTrue(donor_pair({80: lane}, 80, events))
        self.assertFalse(donor_pair({232: lane}, 80, events))
        self.assertFalse(donor_pair({80: lane}, 80, events + [events[-1]]))
        self.assertTrue(falling([1, .8, .5, .2, 0]))
        self.assertFalse(falling([1]*5))
        self.assertFalse(falling([1]*4 + [0]))

    def test_native_donor_keeps_all_bytes_and_excludes_relative_volume(self):
        from measure_884_two_points import volume_records
        def block(tag, payload, kind=0):
            return struct.pack("<4s10xII6xI4x", tag, kind, 7, len(payload)) + payload
        first = bytes.fromhex("50000000009600000000005a07000001")
        last = bytes.fromhex("50000000809d00000000003c07000081")
        relative = bytes.fromhex("50800000009600000000004007000000")
        metadata = block(b"vEuA", bytes(52), 80)
        data = bytes(24) + block(b"qSvE", first + relative + last) + metadata
        self.assertEqual(volume_records(data), ([(38400, 0, 90, first.hex()), (40320, 0, 60, last.hex())],
                                                [metadata.hex()]))
        with self.assertRaises(ValueError):
            volume_records(data[:-1])

    def test_modified_line_truncates_the_negative_delta(self):
        from probe_884 import line_bytes
        rows = line_bytes(64)
        self.assertEqual(rows[2], struct.pack("<HHIIB2xB", 80, 0, 67215, (64 << 24) - 1677721, 7, 0x40))
        self.assertEqual(rows[-1], struct.pack("<HHIIB2xB", 80, 0, 76800, 0, 7, 0xa1))

    def test_inverse_binds_original_digest_before_rebinding(self):
        import probe_884 as p
        from hashlib import sha256
        with tempfile.TemporaryDirectory() as root:
            original = Path(root) / "original"
            restored = Path(root) / "restored"
            for path in (original, restored):
                (path / p.DATA).parent.mkdir(parents=True)
                (path / p.DATA).write_bytes(path.name.encode())
            ref = lambda path: f"offline_{sha256(path.name.encode()).hexdigest()}_{p.TRACK}"
            inverse = dict(target_ref=ref(original), field="automation_set")
            self.assertIs(p.bound_inverse(inverse, original, original), inverse)
            self.assertEqual(p.bound_inverse(inverse, original, restored)["target_ref"], ref(restored))
            for path in (original, restored):
                with self.assertRaises(ValueError):
                    p.bound_inverse(dict(inverse, target_ref=ref(restored)), original, path)

    def test_gain_preserves_event_kinds_and_unrelated_lanes(self):
        from probe_1723 import check_trim_bytes
        a, b = bytes(16), bytes(8) + bytes([1]) + bytes(7)
        gain = (81, 4)
        old = {88: {gain: [a, a], (82, 0): [a]}}
        changed = {88: {gain: [b, a], (82, 0): [a]}}
        check_trim_bytes(old, changed, [88], gain, [True, False])
        for key, i in ((gain, 0), (gain, 1), ((82, 0), 0)):
            row = changed[88][key][i]
            changed[88][key][i] = row[:-1] + bytes([161])
            with self.assertRaises(ValueError):
                check_trim_bytes(old, changed, [88], gain, [True, False])
            changed[88][key][i] = row

    def test_automation_fade_must_pass_both_bounces(self):
        import probe_884 as p
        ref = [20000]*800
        glide = ref[:600] + [20000*((200-i)/200)**2 for i in range(200)]
        for takes in ((glide, ref), (ref, glide), (glide, glide)):
            passed = []
            with patch.object(p, "render", side_effect=takes) as render:
                if ref in takes:
                    with self.assertRaises(ValueError):
                        p.score_bounces(Mock(), "fade", ref, "Dense", passed)
                    self.assertNotIn("automation-fade", passed)
                else:
                    p.score_bounces(Mock(), "fade", ref, "Dense", passed)
                    self.assertIn("automation-fade", passed)
                self.assertTrue(render.call_args.kwargs["rewind"])

    def test_line_read_requires_two_visible_nodes_and_separate_start(self):
        import probe_884 as p
        it = Mock()
        points = [dict(tick=p.START, raw=90, value=0, interpolation="line"), dict(tick=p.END, raw=0, value="-inf")]
        lane = dict(parameter="volume", unit="dB", point_count=2, points=points,
                    start_point=dict(tick=p.ORIGIN, raw=90, value=0))
        row = dict(channel="Inst 2", track_object=p.TRACK, source="track", lanes=[lane], target_ref="ref")
        it.call.return_value = (dict(project=dict(automation=[row])), False)
        p.read_pair(it, "pair")
        for change in (dict(points=points+[points[1]]), dict(point_count=642),
                       dict(points=[dict(points[0], interpolation="step"), points[1]]),
                       dict(start_point=dict(tick=p.ORIGIN, raw=0, value="-inf"))):
            row["lanes"] = [dict(lane, **change)]
            with self.assertRaises(ValueError):
                p.read_pair(it, "pair")

    def test_fade_copy_checks_one_edit_and_all_saved_lanes(self):
        import probe_884 as p
        before = {p.TRACK: {}, 99: {"pan": []}}
        dense = [bytes.fromhex("50000000009600000000005a07000000")] + [
            struct.pack("<HHIIB2xB", 80, 0, p.START + i*15, (640-i)*2359296, 7,
                        0xa1 if i in (0, 640) else 0x40) for i in range(641)]
        receipt = dict(channel="Inst 2", parameter="volume", tick=p.ORIGIN, unit="dB", raw=90, value=0)
        with patch.object(p, "monitored_edit", return_value=("dense", {"added_points": [receipt]})) as edit, \
                patch.object(p, "check_source"), patch.object(p, "saved") as read:
            it = Mock()
            read.return_value = {**before, p.TRACK: {p.VOLUME: dense}}
            self.assertEqual(p.fade_copy(it, "source", before), "dense")
            edit.assert_called_once_with(it, "source", "Dense", [dict(field="automation_fade",
                channel="Inst 2", parameter="volume", from_tick=67200, to_tick=76800,
                from_value=0, to_value="-inf")])
            for wrong in ([row[:15]+bytes(1) for row in dense], dense[1:], dense[:-1], dense[:3]+dense[4:], dense[:3]+[dense[2]]+dense[4:]):
                read.return_value = {**before, p.TRACK: {p.VOLUME: wrong}}
                with self.assertRaises(ValueError):
                    p.fade_copy(it, "source", before)
            read.return_value = {p.TRACK: {p.VOLUME: dense}}
            with self.assertRaises(ValueError):
                p.fade_copy(it, "source", before)

    def test_continuity_requires_both_bounces_of_the_verified_pair(self):
        import probe_884 as p
        ref = [20000]*800
        held = ref[:-1] + [18600]
        glide = ref[:600] + [20000*((200-i)/200)**2 for i in range(200)]
        lane = p.line_bytes(90)
        stepped = ref[:600] + [20000*((90-i*91//200)/90)**2 for i in range(200)]
        for takes in ((held, glide), (glide, held), (stepped, stepped), (glide, glide)):
            passed = []
            with patch.object(p, "check_source"), patch.object(p, "saved", return_value={p.TRACK:{p.VOLUME:lane}}), \
                    patch.object(p, "render", side_effect=[ref, *takes]) as render:
                if held in takes or stepped in takes:
                    with self.assertRaisesRegex(ValueError, "plateau"):
                        p.score_pair(Mock(), "source", "pair", passed)
                    self.assertNotIn("continuous-fade", passed)
                else:
                    p.score_pair(Mock(), "source", "pair", passed)
                    self.assertIn("continuous-fade", passed)
                self.assertEqual([call.args[1] for call in render.call_args_list], ["source", "pair", "pair"])
                self.assertTrue(render.call_args.kwargs["rewind"])
        with patch.object(p, "check_source"), patch.object(p, "saved", return_value={
                p.TRACK:{p.VOLUME:lane[:2]+[lane[1]]+lane[2:]}}):
            with self.assertRaises(ValueError):
                p.score_pair(Mock(), "source", "pair", [])

    def test_repeated_three_window_steps_are_not_continuous(self):
        from probe_884 import envelope
        ref = [1000] * 800
        steps = ref[:600] + [1000 * (1 - .015 * (i // 3)) for i in range(200)]
        self.assertFalse(envelope(ref, steps, range(90, -1, -1)))

    def test_fade_counts_sub_sample_changes_as_equal(self):
        from probe_884 import envelope
        raw = range(90, -1, -1)
        ref = [5820] * 800
        ref[718:720] = [5821.415107818009, 5818.82405091001]
        ratios = [1.] * 600 + [((200-i)/200)**2 for i in range(200)]
        ratios[718:720] = [0.16901381871333931, 0.16901435850438298]
        def check():
            return envelope(ref, [r*a for r, a in zip(ratios, ref)], raw)
        self.assertTrue(check())
        ratios[720] = ratios[719] - .75/ref[720]
        self.assertTrue(check())
        ratios[721] = ratios[720] - .75/ref[721]
        self.assertFalse(check())

    def test_squared_fader_steps_and_smoothed_fade(self):
        from probe_884 import envelope
        raw = list(range(90, -1, -1))
        ref = [20000] * 800
        tail = [20000 * (raw[i*91//200]/90)**2 for i in range(200)]
        stepped = ref[:600] + tail
        smooth = ref[:600] + [(a+b)/2 for a, b in zip(tail, tail[1:]+[0])]
        for take in (stepped, smooth):
            reading = {}
            self.assertTrue(envelope(ref, take, raw, reading))
            self.assertAlmostEqual(reading["max_drop"], 1.1*(1-(89/90)**2))
            self.assertEqual(len(reading["ratios"]), 800)
        self.assertFalse(envelope(ref, ref[:-1]+[18600], raw))
        for reason, value in (("drop", 20000*(88/90)**2), ("rise", 20001.01)):
            bad = stepped.copy()
            bad[603] = value
            reading = {}
            self.assertFalse(envelope(ref, bad, raw, reading))
            self.assertIn(reason, reading["failure"])
            self.assertIn("window 603", reading["failure"])
            self.assertEqual(reading["ratios"][603], value/20000)
            self.assertEqual(len(reading["ratios"]), 800)

    def test_fader_step_plateaus_and_neighbour_limits(self):
        from probe_884 import envelope
        ref = [20000] * 800
        raw = range(90, -1, -1)
        marks = [(600, 1), (601, 1), (602, .985009), (700, .251135),
                 (780, .010248), (799, .000226)]
        fade = ref[:600] + [20000 * (a + (b-a)*(i-start)/(end-start))
                            for (start, a), (end, b) in zip(marks, marks[1:])
                            for i in range(start, end)] + [4.52]
        self.assertTrue(envelope(ref, fade, raw))
        for length in (3, 4):
            flat = fade.copy()
            flat[750:750+length] = [fade[750]] * length
            self.assertEqual(envelope(ref, flat, raw), length == 3)
        fade[602] = fade[601] - 20000 * .020265
        self.assertTrue(envelope(ref, fade, raw))

    def test_quarter_second_plateaus(self):
        from probe_884 import envelope
        raw = range(90, -1, -1)
        ref = [1000]*800
        steps = ref[:600] + [1000*(20-i//10)/20 for i in range(200)]
        self.assertFalse(envelope(ref, steps, raw))
        self.assertTrue(envelope(ref, ref[:600]+[1000*(200-i)/200 for i in range(200)], raw))


class AutomationProbeTests(unittest.TestCase):
    def test_offline_timeout_samples_only_the_waiting_probe_server(self):
        import probe_884 as p
        import queue
        it = Mock(out=Path("/tmp/run"), copy=Path("/tmp/run/copies/Source.logicx"))
        it.server.pid = 789
        it.server.poll.return_value = None
        with patch.object(p, "ThreadPoolExecutor") as pool, patch("subprocess.run") as sample, \
                patch.object(p, "saved", return_value={p.TRACK: {}}):
            pending = pool.return_value.__enter__.return_value.submit.return_value
            pending.done.return_value = True
            pending.result.side_effect = queue.Empty()
            with self.assertRaisesRegex(RuntimeError, "Empty"):
                p.monitored_edit(it, it.copy, "Tone", [])
            sample.assert_called_once()
            self.assertEqual(sample.call_args.args[0][1], "789")

    def test_failed_change_reports_last_window_and_saved_volume(self):
        import probe_884 as p
        it = Mock()
        it.copy = Path("/tmp/run/copies/Source.logicx")
        it.ax.f = {"AXUIElementCopyAttributeValue": Mock(return_value=(0, ["window"]))}
        it.get.return_value = ["window"]
        seen = [["Change.logicx - Tracks", "AXStandardWindow", "file:///Change.logicx/", False]]
        pending = Mock()
        pending.done.side_effect = [False, True]
        pending.result.side_effect = RuntimeError("save refused")
        it.window.side_effect = RuntimeError("closed")
        it.osa.return_value = "0"
        with patch.object(p, "ThreadPoolExecutor") as pool, patch.object(p, "snapshot", return_value=seen), \
                patch.object(p, "saved", return_value={p.TRACK: {p.VOLUME: [(67200, 0, 64 << 24)]}}) as read:
            pool.return_value.__enter__.return_value.submit.return_value = pending
            with self.assertRaisesRegex(RuntimeError, r"save refused.*Change.logicx - Tracks.*1073741824"):
                p.monitored_edit(it, it.copy, "Change", [])
            read.assert_called_once_with(it.copy.parent / "Change.logicx")

    def test_only_a_confirmed_close_can_interrupt_a_strip_scan(self):
        from probe_884 import closing_scan
        modes = ("read", "read", None, None, None, None)
        sample = (0, 0, modes, False)
        self.assertTrue(closing_scan(sample, 4, True, [], "0"))
        for args in [(3, True, [], "0"), (4, False, [], "0"), (4, True, None, "0"),
                     (4, True, ["open"], "0"), (4, True, [], "1"), (4, True, [], "")]:
            self.assertFalse(closing_scan(sample, *args))
        for bad in [(1, 0, modes, False), (0, 1, modes, False), (0, 0, modes, True),
                    (0, 0, ("read", "write", *modes[2:]), False)]:
            self.assertFalse(closing_scan(bad, 4, True, [], "0"))

    def test_automation_monitor_uses_group_context_and_rejects_partial_reads(self):
        from probe_884 import strip_mode
        labels = json.loads(R.LEDGER.read_text())["labels"]
        group = ["Read, automation enabled", ["automation", "list"]]
        for groups, expected in [([group], "read"), ([group, group], None), ([], None),
                                 ([["Read", ["open", "list"]]], None),
                                 ([["Read, Write", ["automation"]]], None),
                                 ([["Write, automation enabled", ["automation"]]], "write")]:
            self.assertEqual(strip_mode(labels, groups), expected)

    def test_bounce_uses_both_regions_and_the_exact_cycle(self):
        import probe_884 as p
        it = Mock()
        it.locale.return_value = "en-US"
        it.labels = json.loads(R.LEDGER.read_text())["labels"]
        it.regions.return_value = ["first", "rest"]
        it.settle.return_value = 2
        it.window.return_value = "window"
        children = {"bar": ["Navigate"], "Navigate": ["menu"],
                    "menu": ["Set Locators by Selection and Enable Cycle"],
                    "window": ["toolbar"], "toolbar": ["views", "transport", "customize"],
                    "views": ["Mixer"], "transport": ["Cycle"], "customize": ["Cycle"]}
        roles = {"toolbar": "AXToolbar", "views": "AXGroup", "transport": "AXGroup", "customize": "AXPopover"}
        it.ax.children.side_effect = lambda e: children.get(e, [])
        it.get.side_effect = lambda e,k: {"AXTitle": e, "AXMenuBar": "bar", "AXSelected": True,
                                         "AXEnabled": True, "AXRole": roles.get(e, "AXCheckBox"),
                                         "AXIdentifier": "controlBar/" + str(e).lower() + "Button",
                                         "AXDescription": e, "AXValue": 1}.get(k)
        it.ax.perform.return_value = 0
        it.L.control_bar_boxes.return_value = [("Mixer", 1, "button")]
        p.select_cycle(it)
        it.ax.perform.assert_called_once_with("Set Locators by Selection and Enable Cycle", "AXPress")
        children["transport"] = []
        with self.assertRaises(RuntimeError):
            p.confirm_cycle(it)
        children["transport"] = ["Cycle", "Cycle"]
        with self.assertRaises(RuntimeError):
            p.confirm_cycle(it)
        it.regions.return_value = ["first"]
        with self.assertRaises(RuntimeError):
            p.select_cycle(it)
        it.ax.perform.assert_called_once()

    def test_gain_selection_requires_the_requested_header(self):
        import probe_1723 as g
        it = Mock()
        it.read_tracks_selected.return_value = [2]
        it.read_tracks.return_value = ["Audio 1", "Audio 2"]
        it.settle.return_value = [1]
        g.select_gain_track(it, 1, "Audio 2")
        it.call.assert_called_once_with("tracks.select", {"index": 1})
        it.settle.return_value = [0]
        with self.assertRaises(RuntimeError):
            g.select_gain_track(it, 1, "Audio 2")
        it.settle.return_value = [1]
        with self.assertRaises(RuntimeError):
            g.select_gain_track(it, 1, "Audio 1")

    def test_gain_retries_only_a_swallowed_open(self):
        import probe_1723 as g
        for opens_on in (1, 2, 3):
            it = Mock(labels=json.loads(R.LEDGER.read_text())["labels"])
            it.get.side_effect = lambda e,k: {"AXEnabled": False, "AXRole": "AXButton", "AXDescription": "open",
                                             "AXFrontmost": True, "AXTitle": e}.get(k)
            it.read_tracks_selected.return_value = [0]
            it.ax.perform.return_value = 0
            def current(_):
                return ["Tracks", "Audio 1"] if it.ax.perform.call_count >= opens_on else ["Tracks"]
            with patch.object(g, "windows", side_effect=current), patch.object(g, "retry_gain", return_value=True), \
                    patch.object(g.time, "monotonic", side_effect=range(100)), patch.object(g, "gain_button", return_value="button"):
                if opens_on == 3:
                    with self.assertRaisesRegex(RuntimeError, "Gain editor"):
                        g.press_gain(it, "Audio 1", 0)
                else:
                    self.assertEqual(g.press_gain(it, "Audio 1", 0), ("Audio 1", "Audio 1"))
            self.assertEqual(it.ax.perform.call_count, min(2, opens_on))
            it.ax.perform.assert_called_with("button", "AXPress")

    def test_gain_will_not_press_a_list_button(self):
        import probe_1723 as g
        it = Mock(labels=json.loads(R.LEDGER.read_text())["labels"])
        it.get.side_effect = lambda e,k: {"AXRole": "AXButton", "AXDescription": "list", "AXEnabled": False}.get(k)
        it.read_tracks_selected.return_value = [0]
        with patch.object(g, "windows", return_value=["Tracks"]), patch.object(g, "gain_button", return_value="button"):
            with self.assertRaisesRegex(RuntimeError, "opener changed"):
                g.press_gain(it, "Audio 1", 0)
        it.ax.perform.assert_not_called()

    def test_gain_retry_requires_unchanged_sole_project_and_no_sheet(self):
        from probe_1723 import retry_gain
        it = Mock()
        it.window.return_value = "project"
        it.overlays.return_value = []
        it.get.side_effect = lambda e, k: it.get.return_value if k == "AXWindows" else 0
        it.get.return_value = ["project"]
        self.assertTrue(retry_gain(it, ["project"]))
        for changed in (["other"], ["project", "editor"]):
            it.get.return_value = changed
            self.assertFalse(retry_gain(it, ["project"]))
        it.get.return_value = ["project"]
        it.overlays.return_value = ["sheet"]
        self.assertFalse(retry_gain(it, ["project"]))
        it.overlays.return_value = []
        it.get.side_effect = lambda e, k: ["project"] if k == "AXWindows" else None
        self.assertFalse(retry_gain(it, ["project"]))

    def test_gain_uses_top_slot_even_when_a_second_gain_is_listed_first(self):
        import probe_1723 as gain
        slots = [(90, "Gain", "third"), (50, "Compressor", "second"), (10, "Gain", "first")]
        self.assertEqual(gain.gain_opener(slots, 1), "first")
        for bad in ([], slots[1:], slots + [(10, "Gain", "duplicate")],
                    [(50, "Gain", "first"), *slots[:2]]):
            with self.assertRaisesRegex(RuntimeError, "inserts"):
                gain.gain_opener(bad, 1)

    def test_missing_editor_reports_window_and_failed_line(self):
        import probe_1723 as gain
        try:
            gain.only([], "Gain editor", ["Scale.logicx"])
        except RuntimeError as exc:
            self.assertRegex(gain.failure(exc), r"probe_1723.py:\d+.*Gain editor.*Scale.logicx")
        else:
            self.fail("missing editor accepted")


    def test_a_held_value_and_a_silent_reference_are_not_a_continuous_fade(self):
        from probe_884 import envelope
        raw = range(90, -1, -1)
        reference = [20000] * 800
        fade = reference[:600] + [20000 * ((200-i)/200)**2 for i in range(200)]
        self.assertTrue(envelope(reference, fade, raw))
        self.assertFalse(envelope(reference, reference[:-1] + [0], raw))
        self.assertFalse(envelope(reference, [10000] * 600 + fade[600:], raw))
        self.assertFalse(envelope([0] * 800, [0] * 800, raw))
        self.assertFalse(envelope(reference, fade[:650] + [0] * 150, raw))


    def test_conflicting_gain_displays_or_mismatched_saved_words_fail(self):
        import probe_1723 as gain
        values = [0.25, 0.5, 0.75]
        points = [(42240 + i * 3840, 0, int(v * 2**31)) for i, v in enumerate(values)]
        self.assertTrue(gain.stable(points, values, [-20, 0, 20, -20, 0, 20]))
        self.assertFalse(gain.stable(points, values, [0, -356, -53, 0, -356, -53]))
        self.assertFalse(gain.stable(points, values, [-20, 0, 20, -20, 1, 20]))
        self.assertFalse(gain.stable(points[::-1], values, [-20, 0, 20, -20, 0, 20]))


if __name__ == "__main__":
    unittest.main()
