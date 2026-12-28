#!/usr/bin/env python3
"""The navigation census: how it finds a menu item, and that a step it cannot undo stops everything.

Nothing here touches Logic. `nav-census.py` takes the probe's two reads (the window set and the result of a
step) and the project's modification time as functions, so the way back is exercised with fakes:

    resolve    a step names a label, an identifier or a key equivalent; it resolves against the LOCALE's own menu
               rows, to exactly one path, or it is reported UNRESOLVED
    restore    a step whose window set differs afterwards, or whose project moved, stops the run and files nothing
    filing     the rows file as a `navigation` census under the surface their step named; evidence is JSON Lines

Each refusal is shown with a MUTANT: the source with the line that enforces it neutralised, run through the same
scenario, which must then go wrong.
"""
import importlib.util
import json
import os
import sys
import tempfile
import types
from pathlib import Path
from unittest.mock import patch

HERE = Path(__file__).resolve().parent
OBS = HERE / "observations"
NAV = OBS / "nav-census.py"
ran, failures = [0], []


def case(name, condition, detail=""):
    ran[0] += 1
    if not condition:
        failures.append(f"{name}: {detail}")


def load(path, name, source=None):
    spec = importlib.util.spec_from_file_location(name, path)
    module = importlib.util.module_from_spec(spec)
    sys.modules[name] = module
    if source is None:
        spec.loader.exec_module(module)
    else:
        module.__file__ = str(path)
        exec(compile(source, str(path), "exec"), module.__dict__)
    return module


def mutated(old, new, name):
    text = NAV.read_text(encoding="utf-8")
    if text.count(old) != 1:
        raise SystemExit(f"mutant {name}: {old[:70]!r} occurs {text.count(old)} time(s), not once")
    return load(NAV, name, text.replace(old, new))


nav = load(NAV, "nav_under_test")
records = load(OBS / "locale_campaign_records.py", "nav_records")

ROWS = [
    {"surface": "arrange.menus", "role": "AXMenuItem", "title": "별도 저장…", "identifier": "globalMenuItemCall:",
     "path": "AXMenuBar/AXMenuBarItem[파일]/AXMenu/AXMenuItem[별도 저장…]"},
    {"surface": "arrange.menus", "role": "AXMenuItem", "title": "할당 편집…", "identifier": "showWindow:",
     "path": "AXMenuBar/AXMenuBarItem[Logic Pro]/AXMenu/AXMenuItem[키 명령]/AXMenu/AXMenuItem[할당 편집…]"},
    {"surface": "arrange.menus", "role": "AXMenuItem", "title": "MIDI 파일…", "identifier": None,
     "path": "AXMenuBar/AXMenuBarItem[파일]/AXMenu/AXMenuItem[가져오기]/AXMenu/AXMenuItem[MIDI 파일…]"},
    {"surface": "arrange.menus", "role": "AXMenuItem", "title": "MIDI 파일…", "identifier": None,
     "path": "AXMenuBar/AXMenuBarItem[파일]/AXMenu/AXMenuItem[내보내기]/AXMenu/AXMenuItem[MIDI 파일…]"},
]
for row, key, mods in zip(ROWS, ("N", "A", "B"), (2, 0, 0)):
    row.update(shortcut=key, modifiers=mods)
CENSUS = {"census": ROWS, "host": {"locale": "ko-KR"}}
LABELS = {"labels": {"saveAsMenuItem": {"canonical": "Save As…", "variants": ["별도 저장…", "Speichern unter …"]},
                     "midiFileMenuItem": {"canonical": "MIDI File…", "variants": ["MIDI 파일…"]},
                     "importMenuItem": {"canonical": "Import", "variants": ["가져오기"]}}}

EXPECTED = {"role": "AXWindow", "subrole": "AXDialog", "title": "saveTitle"}
LABELS["labels"]["saveTitle"] = {"canonical": "Save", "variants": ["저장"],
                               "roles": ["AXWindow"], "coverage": {"ko-KR": "measured"},
                               "provenance": {"저장": {"locale": "ko-KR", "record": "fixture",
                                                     "role": "AXWindow", "attribute": "title"}}}
APPEARED = {"role": "AXWindow", "subrole": "AXDialog", "title": "저장"}

# ---- resolving ---------------------------------------------------------------------------------------
path, why = nav.resolve({"label": "saveAsMenuItem"}, CENSUS, LABELS)
case("a label resolves through the locale's own strings", path and path.endswith("AXMenuItem[별도 저장…]"), (path, why))
path, why = nav.resolve({"identifier": "showWindow:"}, CENSUS, LABELS)
case("a menu identifier resolves, and a no-break space in the path survives", path and "Logic Pro" in path, (path, why))
path, why = nav.resolve({"label": "midiFileMenuItem"}, CENSUS, LABELS)
case("a label that matches two menu items is NOT guessed", path is None and "2 menu items" in why, (path, why))
path, why = nav.resolve({"label": "midiFileMenuItem", "under": "importMenuItem"}, CENSUS, LABELS)
case("`under` names the parent menu and makes it one", path and "[가져오기]" in path, (path, why))
case("a label with no set is refused", nav.resolve({"label": "nope"}, CENSUS, LABELS)[0] is None)
case("an ellipsis spelt three dots is the same title", nav.fold("Save As...") == nav.fold("Save As…"))
spec, why = nav.open_spec({"id": "s", "surface": "x", "identity": EXPECTED, "open": [{"label": "nope"}, {"label": "saveAsMenuItem", "shortcut": {"char": "N", "mods": 2}}]}, CENSUS, LABELS)
case("the next strategy resolves to an exact menu item",
     spec and spec["open"]["kind"] == "menu-shortcut" and spec["open"]["path"] == ROWS[0]["path"], (spec, why))
for strategy in [{"label": "saveAsMenuItem"}, {"label": "saveAsMenuItem", "shortcut": {"char": "N", "mods": 2}}]:
    step = {"id": "s", "surface": "x", "identity": EXPECTED, "open": [strategy]}
    selected, why = nav.open_spec(step, CENSUS, LABELS)
    case("the resolved command retains the measured selector " + str(strategy),
         selected and selected["open"].get("identifier") == ROWS[0]["identifier"], (selected, why))
    duplicate = dict(CENSUS, census=ROWS + [dict(ROWS[0], identifier="anotherAction:")])
    specific = dict(step, open=[dict(strategy, identifier=ROWS[0]["identifier"])])
    case("a competing selector at the same path blocks selection " + str(strategy),
         nav.open_spec(specific, duplicate, LABELS)[0] is None)
ambiguous = dict(CENSUS, census=ROWS + [dict(ROWS[0], path="another command")])
case("a duplicate shortcut is never pressed", nav.open_spec(
    {"id": "duplicate", "surface": "x", "identity": EXPECTED, "open": [{"label": "saveAsMenuItem", "shortcut": {"char": "n", "mods": 2}}]},
    ambiguous, LABELS)[0] is None)
spec, why = nav.open_spec({"id": "s", "surface": "x", "identity": EXPECTED, "open": [{"label": "nope"}]}, CENSUS, LABELS)
case("no strategy resolving is UNRESOLVED, with the reason", spec is None and why, why)

# ---- the way back ------------------------------------------------------------------------------------
fixture = Path(tempfile.mkdtemp()) / "P.logicx"
(fixture / "Alternatives").mkdir(parents=True)
(fixture / "Alternatives/x").write_text("a", encoding="utf-8")


MAIN = {"role": "AXWindow", "subrole": "AXStandardWindow", "title": "main"}


def fake_run(module, after_windows, touch, opened=True, probe_restored=True):
    """Run one step with fakes: `windows` answers `[before, after]` in turn; `touch` moves the project."""
    answers = [[MAIN]] + (after_windows if after_windows and isinstance(after_windows[0], list)
                                       else [after_windows])
    module.windows = lambda _binary: answers.pop(0) if len(answers) > 1 else answers[0]
    module.sleep = lambda _s: None

    def runner(_cmd, **_kw):
        if touch:
            (fixture / "Alternatives/x").write_text("changed", encoding="utf-8")
            os.utime(fixture / "Alternatives/x", None)
        body = {"opened": opened, "restored": probe_restored, "census": [{"surface": "s", "path": "p", "role": "r", "title": "t"}],
                "closed_by": ["AXCancelButton"], "before": [MAIN], "after": [MAIN]}
        return types.SimpleNamespace(stdout=json.dumps(body), stderr="", returncode=0)
    with tempfile.TemporaryDirectory() as scratch:
        return module.run_step("bin", {"surface": "s"}, scratch, str(fixture), runner)


good = fake_run(nav, [MAIN], touch=False)
case("a step that restores the windows and leaves the project alone is restored",
     good["restored"] and good["project_untouched"], good)
left = fake_run(nav, [MAIN, {"title": "sheet"}], touch=False)
case("a window left open is NOT restored", left["restored"] is False, left)
late = fake_run(nav, [[MAIN, {"title": "sheet"}], [MAIN]], touch=False)
case("never forget an extra window after the probe finished", late["restored"] is False, late)
moved = fake_run(nav, [MAIN], touch=True)
case("a project whose modification time moved is flagged", moved["project_untouched"] is False, moved)
case("the probe's own `restored: false` is believed", fake_run(nav, [MAIN], False, probe_restored=False)["restored"] is False)

m = mutated(' and after_windows == before_windows)\n', ')\n', "mut_nav_windows")
case("MUTANT: trusting the probe alone misses a window left open", fake_run(m, [MAIN, {"title": "sheet"}], False)["restored"] is True)
m = mutated('    result["project_untouched"] = after_mtime == before_mtime\n', '    result["project_untouched"] = True\n', "mut_nav_mtime")
case("MUTANT: ignoring the modification time misses a touched project", fake_run(m, [MAIN], True)["project_untouched"] is True)

# a run stops at the first step that was not undone, and keeps nothing from it
plan = {"steps": [{"id": "a", "surface": "s", "identity": EXPECTED, "open": [{"identifier": "showWindow:", "shortcut": {"char": "A", "mods": 0}}]},
                  {"id": "b", "surface": "s", "identity": EXPECTED, "open": [{"label": "midiFileMenuItem", "under": "importMenuItem", "shortcut": {"char": "B", "mods": 0}}]}]}
calls = []


def stepper(module, results):
    seq = list(results)

    def one(_binary, spec, _scratch, _fixture=None, _runner=None):
        calls.append(spec["open"]["char"])
        return seq.pop(0)
    module.run_step = one


fine = {"census": [dict(APPEARED, surface="s", path="AXWindow[저장]")], "restored": True,
        "project_untouched": True, "opened": True, "appeared": [APPEARED], "closed_by": ["AXCancelButton(AXWindow)"]}
bad = dict(fine, restored=False)
nav2 = load(NAV, "nav_run_a")
stepper(nav2, [bad, fine])
rows, reports, ok = nav2.run("ko-KR", plan, CENSUS, LABELS, "bin", "scratch", out=lambda _l: None)
case("an unrestored step stops the run: the second step never runs and no row is kept",
     ok is False and calls == ["A"] and rows == [] and reports[0]["status"] == "NOT RESTORED", (ok, calls, rows))
m = mutated('        if not (result["restored"] and result["project_untouched"]):\n', "        if False:\n", "mut_nav_stop")
calls.clear()
stepper(m, [bad, fine])
rows, reports, ok = m.run("ko-KR", plan, CENSUS, LABELS, "bin", "scratch", out=lambda _l: None)
case("MUTANT: without the stop a run goes on past a window it could not close", ok is True and calls == ["A", "B"])

# The evidence must say which step supplied each row, even with two dialogs on the same surface.
evidence = load(HERE / "census_evidence.py", "navigation_evidence")
valid = fine
with patch.object(nav, "run_step", return_value=dict(fine, gaps=["element #4, AXHelp, AX error -25200"])):
    lines = []
    observed, _, ok = nav.run("ko-KR", plan, CENSUS, LABELS, "bin", "scratch", out=lines.append)
    case("element gaps and exact cleanup are logged without dropping healthy rows",
         ok and len(observed) == 2 and any("element #4, AXHelp, AX error -25200" in line for line in lines)
         and any("closed_by" in line and "restored=True" in line for line in lines))

# Display text is quoted by both Swift producers. Only real AX edges may
# introduce another surface, even when a title looks like a path component.
for display, encoded in [("Mix [final]", "Mix %5Bfinal%5D"), ("Group/AXSheet", "Group%2FAXSheet"),
                         ("Mix]/AXWindow[bad", "Mix%5D%2FAXWindow%5Bbad"), ("A/B", "A/B"),
                         ("{tag} %2F", "%7Btag%7D %252F"), ("a\nb", "a%0Ab")]:
    menu_path = f"AXMenuBar/AXMenuBarItem[File]/AXMenu/AXMenuItem[{encoded}]"
    leaf = dict(surface="arrange.menus", path=menu_path, role="AXMenuItem", title=display)
    window = dict(surface="arrange.window", path=f"AXWindow[{encoded}]", role="AXWindow", title=display)
    group = dict(surface="arrange.window", path=f"{window['path']}/AXGroup[{encoded}]",
                 role="AXGroup", description=display)
    evidence.verify_menu_source(dict(census=[leaf, window, group]))
    case("menu and window display text round trip without extra components",
         evidence.path_text(display) == encoded and evidence._titles(menu_path) == ["File", display]
         and evidence._path_roles(group) == ["AXWindow", "AXGroup"]
         and records._segments(group["path"]) == [display.casefold(), display.casefold()], display)
    try:
        evidence.verify_menu_source(dict(census=[leaf, window, dict(group, path=window["path"] + "/AXSheet/AXGroup")]))
        refused = False
    except ValueError:
        refused = True
    case("a real nested surface is still refused", refused, display)

# The wrapper has already been told that the single matched dialog finished closing.
# A different sheet, even briefly present, is not ours to dismiss or to ignore.
dialog = load(NAV, "unexpected_after")
seen = []
after = [[MAIN], [MAIN, {"role": "AXSheet"}], [MAIN]]
dialog.windows = lambda _b: after.pop(0) if len(after) > 1 else after[0]
dialog.sleep = lambda _n: None


def opened_once(argv, **_kw):
    seen.append(argv)
    body = dict(fine, before=[MAIN], after=[MAIN])
    return types.SimpleNamespace(stdout=json.dumps(body), stderr="", returncode=0)


with tempfile.TemporaryDirectory() as scratch:
    rows, reports, ok = dialog.run("ko-KR", plan, CENSUS, LABELS, "bin", scratch, fixture=str(fixture),
                                   out=lambda _l: None, runner=opened_once)
case("a transient extra sheet stops the entire run without accepting a row", not ok and not rows and len(seen) == 1)
case("a named Cocoa cancel is not a generic close action", not evidence.matched_surface(
    {"identity": dict(APPEARED)}, fine["census"], [APPEARED], ["CancelButton(AXWindow)"]))


def projected(steps, results):
    nav3 = load(NAV, "nav_reports")
    stepper(nav3, results)
    rows, reports, ok = nav3.run("ko-KR", steps, CENSUS, LABELS, "bin", "scratch", out=lambda _l: None)
    assert ok
    return evidence.loads(evidence.dumps({"host": CENSUS["host"], "kind": "navigation",
                                          "steps": reports, "census": rows}))


full = projected(plan, [valid, valid])
case("two restored steps each prove their own read", evidence.navigation_gaps(full, plan, CENSUS, LABELS) == [])
for missed in (dict(valid, opened=False), dict(valid, census=[]), dict(valid, error="action failed")):
    partial = projected(plan, [valid, missed])
    case("a missed step preserves only the other step's valid rows and prevents PASS",
         len(partial["census"]) == 1 and evidence.navigation_gaps(partial, plan, CENSUS, LABELS) == ["b"], partial)
unresolved = {"steps": [plan["steps"][0], dict(plan["steps"][1], open=[{"label": "noSuchLabel"}])]}
with patch.object(nav, "run_step") as execute:
    rows, reports, ok = nav.run("ko-KR", unresolved, CENSUS, LABELS, "bin", "scratch", out=lambda _: None)
    case("a late unresolved path blocks the entire plan", not ok and not rows and not execute.called
         and reports[0]["id"] == "b")
changed_menu = dict(CENSUS, census=[dict(row, path="changed") for row in ROWS])
try:
    evidence.navigation_gaps(full, plan, changed_menu, LABELS)
    refused = False
except ValueError:
    refused = True
case("a shortcut resolving to a different item invalidates the earlier report", refused)
for strategy in ([{"shortcut": {"char": "C", "mods": 0}}],
                 [{"label": "noSuchLabel"}, *plan["steps"][0]["open"]]):
    changed = {"steps": [dict(plan["steps"][0], open=strategy), plan["steps"][1]]}
    try:
        evidence.navigation_gaps(full, changed, CENSUS, LABELS)
        refused = False
    except ValueError:
        refused = True
    case("changing only the opener invalidates a saved result, even with the same fallback", refused)
for mutation in (lambda d: d["steps"].pop(), lambda d: d["census"].reverse(),
                 lambda d: d["steps"][0]["target"]["open"].update(char="Z"),
                 lambda d: d["steps"][0].update(restored=False), lambda d: d["steps"][0].update(project_untouched=False),
                 lambda d: d["steps"][0].update(rows=True), lambda d: d["census"][0].update(surface="other")):
    broken = evidence.loads(evidence.dumps(full))
    mutation(broken)
    try:
        evidence.navigation_gaps(broken, plan, CENSUS, LABELS)
        refused = False
    except ValueError:
        refused = True
    case("the filed step reports must match the plan, restoration, and raw rows", refused, broken)

for name, mutate in (
        ("unrelated alert", lambda b: b["census"][0].update(subrole="AXSystemDialog")),
        ("wrong locale", lambda b: b["census"][0].update(title="Save", path="AXWindow[Save]")),
        ("different path", lambda b: b["census"][0].update(path="AXWindow[other]")),
        ("second sheet", lambda b: b["steps"][0].update(appeared=[APPEARED, dict(role="AXSheet")])),
        ("another window", lambda b: b["steps"][0].update(appeared=[dict(APPEARED, title="other")])),
        ("missing close", lambda b: b["steps"][0].update(closed_by=[])),
        ("global cancellation", lambda b: b["steps"][0].update(closed_by=["AXCancel(menu)"])),
        ("double close", lambda b: b["steps"][0]["closed_by"].append("AXCloseButton(AXWindow)"))):
    broken = evidence.loads(evidence.dumps(full))
    mutate(broken)
    try:
        evidence.navigation_gaps(broken, plan, CENSUS, LABELS)
        refused = False
    except ValueError:
        refused = True
    case(f"reject the wrong surface even after restoration ({name})", refused)

# ---- filing ------------------------------------------------------------------------------------------
nav_row = {"surface": "project.lifecycle", "path": "AXWindow[저장]/AXButton", "role": "AXButton", "title": "취소",
           "description": None, "help": None, "value": None, "identifier": "CancelButton"}
window_row = dict(nav_row, surface="arrange.window")
case("a navigated row names its own surface", records.classify(nav_row, "ko-KR") == "project.lifecycle")
case("a main-window row is still placed by area", records.classify(window_row, "ko-KR") is None
     or records.classify(window_row, "ko-KR") != "project.lifecycle")
plan_json = json.loads((OBS / "nav-plan.json").read_text(encoding="utf-8"))
case("every step names a surface the taxonomy knows",
     all(f"`{s['surface']}`" in (HERE.parent / "docs/observations/SURFACES.md").read_text(encoding="utf-8") for s in plan_json["steps"]),
     [s["surface"] for s in plan_json["steps"]])

for requested in ({"absent"}, {"save_as", "absent"}, {"save_as", ""}):
    with patch.object(nav, "open_spec", return_value=(None, "missing")) as resolution:
        try:
            nav.run("ko-KR", plan_json, {}, {}, "unused", "unused", only=requested, out=lambda _: None)
            refused = False
        except ValueError:
            refused = True
        case("unknown selectors fail before resolving any item", refused and not resolution.called, requested)
for selector in ("save_as,misspelled", "absent", "save_as,", ""):
    with patch("builtins.print"):
        result = nav.main(["ko-KR", "--list", "--steps", selector])
    case("invalid selectors fail before listing, locking or driving", result == 2, selector)
with patch("builtins.print") as listed:
    result = nav.main(["ko-KR", "--list", "--steps", "save_as"])
case("a valid subset lists exactly the chosen step", result == 0 and listed.call_count == 1
     and "save_as" in listed.call_args.args[0])

# Resolve a menu and a key equivalent against the actual label projection in each supported locale.
# The openers below are fixtures. They do not claim that a probe reached a window on this release.
projection = json.loads((HERE.parent / "docs/locale/ui-labels.json").read_text(encoding="utf-8"))
def label_references(plan, labels):
    # New Tracks and Key Commands get its localized command from the plan. Its per-language
    # spellings are checked against the pinned strings and menu fixtures below.
    commands = plan["menu_titles"]
    if set(commands) != {"newTracksMenuItem", "keyCommandsMenu", "editAssignmentsMenuItem"} or any(
            set(values) != set(labels["supported_locales"]) for values in commands.values()):
        return False
    names = labels["labels"]
    for step in plan["steps"]:
        for strategy in step["open"]:
            for key in ("label", "under", "bar"):
                if key in strategy and strategy[key] not in names and not (
                        key in ("label", "under") and strategy[key] in commands):
                    return False
        surface = step["identity"]
        for pattern in [surface, surface.get("control", {}), surface.get("cancel", {}),
                        *surface.get("witnesses", [])]:
            for key in ("title", "description", "value", "title_prefix", "title_suffix"):
                if key in pattern and pattern[key] not in names:
                    return False
    return True


case("all translated fields refer to the ledger or pinned menu table", label_references(plan_json, projection))
for role, key, literal in (("identity", "title", "대화상자"), ("control", "title", "Create"),
                           ("open", "under", "Fichier"), ("witness", "title", "폴더")):
    invalid = json.loads(json.dumps(plan_json))
    save = next(s for s in invalid["steps"] if s["id"] == "save_as")
    target = {"identity": save["identity"], "control": save["identity"]["control"],
              "open": save["open"][0], "witness": save["identity"]["witnesses"][0]}[role]
    target[key] = literal
    case(f"a literal in {role} cannot replace a reference", not label_references(invalid, projection))

by_id = {s["id"]: s for s in plan_json["steps"]}
case("do not actuate a New Tracks shortcut reassigned to Save As",
     nav.open_spec(by_id["new_tracks"], CENSUS, projection)[0] is None)
# Expected controls on a failed sibling are not observations, even on the same surface and date.
guard = load(HERE / "check-locale-labels-json.py", "nav_label_guard")
ledger = load(HERE / "locale_labels.py", "nav_label_ledger")
with tempfile.TemporaryDirectory() as temp, patch.object(guard, "OBS", temp):
    record = "2026-11-18-ko-KR-project-lifecycle-navigated-census"
    rel = "evidence/2026-11-18-ko-KR-navigation.census.jsonl"
    capture = Path(temp, rel)
    capture.parent.mkdir()
    ref = dict(id=record, schema=3, date="2026-11-18", host=CENSUS["host"], surface="project.lifecycle", evidence=[rel])
    filed = Path(temp, record + ".json")
    package = dict(surface="project.lifecycle", role="AXRadioButton", title="패키지")
    imported = dict(surface="project.lifecycle", role="AXButton", title="열기")
    wanted = dict(identity=dict(witnesses=[package]))
    previous = None
    for opened in (True, False):
        steps = [dict(id="save_as", status="OPENED" if opened else "HOLD", target=wanted),
                 dict(id="midi_import", status="OPENED")]
        rows = [imported, package] if opened else [imported]
        ref["observations"] = records.observations(ref["surface"], rows)
        filed.write_text(json.dumps(ref), encoding="utf-8")
        sibling = dict(imported, title="다른 창", surface="project.export")
        payload = dict(kind="navigation", host=ref["host"], steps=steps, census=rows + [sibling])
        capture.write_text(evidence.dumps(payload), encoding="utf-8")
        digest = ledger.record_facts(record, temp)["sha256"]
        words = ledger.record_strings(record, temp)
        case("only an observed Save control supports its citation",
             guard.sighting(ref, package["title"], package["role"], "title") == opened)
        case("a failed sibling cannot rebind an observed label", (package["title"] in words) == opened)
        case("the successful sibling remains observable",
             guard.sighting(ref, imported["title"], "AXButton", "title") and imported["title"] in words)
        case("a sibling surface cannot back a label", sibling["title"] not in words
             and not guard.sighting(ref, sibling["title"], sibling["role"], "title"))
        case("the full replacement changes its binding", digest != previous)
        previous = digest
    payload["steps"][0]["status"] = "UNRESOLVED"
    capture.write_text(evidence.dumps(payload), encoding="utf-8")
    case("the header still participates in the digest", ledger.record_facts(record, temp)["sha256"] != previous)

    for changed in (dict(ref, observations=ref["observations"] + [package]), dict(ref, surface="project.export"),
                    dict(ref, date="2026-11-17"), dict(ref, host=dict(ref["host"], locale="it-IT"))):
        filed.write_text(json.dumps(changed))
        case("invalid census summaries cannot supply inline or real labels",
             not guard.sighting(changed, package["title"], package["role"], "title")
             and not guard.sighting(changed, imported["title"], imported["role"], "title")
             and not ledger.record_strings(record, temp))
    stripped = dict(ref, evidence=[], observations=[package])
    filed.write_text(json.dumps(stripped))
    case("dropping both summaries and evidence cannot turn a generated ID into a handwritten reading",
         not guard.sighting(stripped, package["title"], package["role"], "title")
         and not ledger.record_strings(record, temp))
    filed.write_text(json.dumps(dict(stripped, id="manual")))
    case("renaming the file does not change a record's identity",
         guard._record(record) is None and not ledger.record_strings(record, temp))
    # Handwritten probes may also use a descriptive name ending in -census.
    handwritten = dict(id="manual", host=ref["host"], observations=[package])
    Path(temp, "manual.json").write_text(json.dumps(handwritten))
    case("a hand-written observation still carries its own measurements",
         guard.sighting(handwritten, package["title"], package["role"], "title")
         and package["title"] in ledger.record_strings("manual", temp))

    handwritten["id"] = "2026-11-18-ko-KR-control-surface-setup-install-item-census"
    case("a historical probe's descriptive suffix is not a generated surface ID",
         guard.sighting(handwritten, package["title"], package["role"], "title"))

    # Some historical .census.json observations predate the row envelope.
    prior = capture.with_suffix(".json")
    prior.write_text(json.dumps({"window": {"title": "선택"}}), encoding="utf-8")
    case("a historical observation without a census header keeps its readings",
         evidence.readings(prior)["window"]["title"] == "선택")
    for malformed in (dict(payload, census=None), dict(steps=steps), dict(kind="navigation", target=wanted)):
        prior.write_text(json.dumps(malformed), encoding="utf-8")
        try:
            evidence.readings(prior)
            refused = False
        except ValueError:
            refused = True
        case("a malformed capture never falls back to header evidence", refused)

# Exercise a real promotion even when the checked-in language already has a measurement.
promoted = json.loads(json.dumps(projection))
save_title = promoted["labels"]["savePanelWindowTitle"]
english = {"host": {"locale": "en-US"}}
save_title["coverage"]["en-US"] = "derived"
save_title.setdefault("coverage_records", {}).pop("en-US", None)
save_title.setdefault("coverage_derived", {})["en-US"] = "niblabels:en:ships_up_to_case:Save"
derived = evidence.surface_identity(by_id["save_as"], english, promoted)
case("a derived English title resolves before promotion", derived and derived.get("title") == "Save", derived)
del save_title["coverage_derived"]["en-US"]
save_title["coverage"]["en-US"] = "measured"
save_title["coverage_records"]["en-US"] = "verified-census"
save_title.setdefault("coverage_roles", {})["en-US"] = "AXWindow"
save_title.setdefault("coverage_attributes", {})["en-US"] = "title"
measured = evidence.surface_identity(by_id["save_as"], english, promoted)
case("a measured canonical title resolves after promotion", measured and measured.get("title") == "Save", measured)
# The measured field, its element and the panel all matter, even when the text is identical.
mismatched = json.loads(json.dumps(promoted))
mismatched["labels"]["savePanelFolderRadio"]["evidence_scope"]["surfaces"] = ["project.export"]
case("canonical Folder scoped to export cannot identify Save As",
     evidence.surface_identity(by_id["save_as"], english, mismatched) is None)
for field, wrong in (("coverage_roles", "AXMenuItem"), ("coverage_attributes", "help")):
    mismatched = json.loads(json.dumps(promoted))
    mismatched["labels"]["savePanelFolderRadio"][field]["en-US"] = wrong
    case(f"canonical Folder rejects {wrong} evidence",
         evidence.surface_identity(by_id["save_as"], english, mismatched) is None)
for field, wrong in (("role", "AXMenuItem"), ("attribute", "description")):
    mismatched = json.loads(json.dumps(promoted))
    mismatched["labels"]["savePanelFolderRadio"]["provenance"]["폴더"][field] = wrong
    case(f"localized Folder rejects {wrong} evidence",
         evidence.surface_identity(by_id["save_as"], CENSUS, mismatched) is None)

with tempfile.TemporaryDirectory() as temp:
    proposer = load(OBS / "locale-propose.py", "control_proposals")
    directory = Path(temp)
    labels_path = directory / "ui-labels.json"
    capture = directory / "readings.json"
    host = dict(locale="en-US", app="Logic Pro", version="fixture", build="test", os="fixture")
    for key, desired, wrong in (
        ("savePanelFolderRadio", dict(surface="project.lifecycle", role="AXRadioButton", title="Folder",
                                      path="AXWindow/AXRadioButton{_NS:8}"),
         dict(surface="arrange.menus", role="AXMenuItem", title="Folder", path="AXMenuBar/AXMenuItem[Folder]")),
        ("stemExportDismissButton", dict(surface="project.export", role="AXButton", title="Cancel",
                                         path="AXWindow/AXButton{CancelButton}"),
         dict(surface="project.lifecycle", role="AXButton", title="Cancel", path="AXWindow/AXButton{CancelButton}")),
    ):
        entry = json.loads(json.dumps(projection["labels"][key]))
        entry["coverage"]["en-US"] = "unmeasured"
        entry["coverage_records"].pop("en-US", None)
        for row in (wrong, dict(desired, path="AXWindow/AXButton{Other}"),
                    dict(desired, title=None, help=desired["title"]), desired):
            labels_path.write_text(json.dumps({"labels": {key: entry}}))
            raw = dict(host=host, census=[row])
            capture.write_text(json.dumps(raw))
            proposals = proposer.main(capture, labels_path)[2]
            case(f"{key} proposes only the named title on its panel", (key in proposals) == (row == desired), row)
            # Recheck stale proposals created before the declaration was narrowed.
            rec = dict(id="record", host=host, surface=row["surface"], observations=[row])
            (directory / "record.json").write_text(json.dumps(rec))
            hit = dict(row, string=desired["title"], attribute="title" if row.get("title") else "help",
                       match="exact", observed=desired["title"])
            with patch.object(proposer._GUARD, "OBS", temp):
                proposer.apply(labels_path, raw, {key: [hit]}, {row["surface"]: "record"})
            current = json.loads(labels_path.read_text())["labels"][key]
            case(f"{key} rejects stale proposals from another source",
                 (current["coverage"]["en-US"] == "measured") == (row == desired), row)

# A structural AXMenu may have no title, an empty title, or the same title as its parent.
for intermediate in ("AXMenu[]", "AXMenu[Import]"):
    raw = ROWS[2]["path"].replace("/AXMenu/AXMenuItem[MIDI", "/" + intermediate + "/AXMenuItem[MIDI")
    resolved, _ = evidence.resolve({"label": "midiFileMenuItem", "under": "importMenuItem"},
                                   dict(CENSUS, census=[dict(ROWS[2], path=raw)]), LABELS)
    case("a menu container does not displace the real parent", resolved == raw)
for dynamic in ("makeKeyAndOrderFront:", "_openRecentDocument:"):
    collision = dict(ROWS[0], identifier=dynamic)
    for shortcut in (False, True):
        strategy = {"label": "saveAsMenuItem"}
        if shortcut:
            strategy["shortcut"] = {"char": "N", "mods": 2}
        case("a document name cannot supply a command or key equivalent", not evidence.open_spec(
            {"surface": "x", "identity": EXPECTED, "open": [strategy]},
            dict(CENSUS, census=[collision]), LABELS)[0])

# A private container can also have ordinary-looking descendants. A
# command must come from the same public tree as the labels used to find it.
parent = dict(ROWS[0], identifier="_recentItemRequested:", title="Recent",
              path="AXMenuBar/AXMenuBarItem[File]/AXMenu/AXMenuItem[Recent]")
child = dict(ROWS[0], path=parent["path"] + "/AXMenu/AXMenuItem[" + ROWS[0]["title"] + "]")
for rows in ([parent, child], [dict(ROWS[0], identifier="_recentItemRequested:")]):
    case("a dynamic menu and its descendants cannot supply a command",
         evidence.resolve({"label": "saveAsMenuItem"}, dict(CENSUS, census=rows), LABELS)[0] is None)

# These are the menu leaves and identifying rows of the November 18 and 20
# captures at 025150fd. A repeat campaign prunes those files before checks.
# Only the key equivalent is simulated here: older captures did not include it.
setup = by_id["control_surface_setup"]
for locale, group, names in (("ko-KR", "컨트롤 서피스", ["설정…"] * 2),
                             ("ja-JP", "コントロールサーフェス", ["設定…"] * 2),
                             ("zh-CN", "控制表面", ["设定…", "设置…"]),
                             ("zh-TW", "控制表面", ["設定⋯"] * 2),
                             ("en-US", "Control Surfaces", ["Setup…"])):
    prefix = f"AXMenuBar/AXMenuBarItem[Logic Pro]/AXMenu/AXMenuItem[{group}]"
    siblings = [dict(surface="arrange.menus", role="AXMenuItem", title=name, identifier="globalMenuItemCall:",
                     path=prefix + f"/AXMenu/AXMenuItem[{name}]") for name in names]
    unrelated = dict(siblings[0], path=siblings[0]["path"].replace(group, "Other"))
    for items, valid in ((siblings + [unrelated], True), ([unrelated], False), (siblings * 3, False)):
        spec, why = evidence.open_spec(setup, dict(host=dict(locale=locale), census=items), projection)
        case(f"{locale} requires the Control Surfaces parent and only its known siblings",
             bool(spec) == valid and (not valid or (spec["open"]["path"].startswith(prefix)
             and (len(names) == 1 or spec["open"]["setupTitles"] == names))), why)

samples = json.loads((OBS / "tests/navigation-menu-fixtures.json").read_text(encoding="utf-8"))
canon = load(HERE / "logic_canon.py", "menu_marker_canon")
case("the fixtures cover the supported locales", set(samples) == set(projection["supported_locales"]))
for locale, sample in samples.items():
    captured = dict(host={"locale": locale}, census=sample["menu"])
    rows = evidence.menu_rows(captured)
    titles = plan_json["menu_titles"]
    parent = titles["keyCommandsMenu"][locale]
    leaf = titles["editAssignmentsMenuItem"][locale]
    if locale == "en-US":
        case("the 13.0 submenu and 13.0.1 Localizable.strings title", (parent, leaf) == ("Key Commands", "Edit Assignments…"))
    prefix = f"AXMenuBar/AXMenuBarItem[Logic Pro]/AXMenu/AXMenuItem[{parent}]"
    item = dict(surface="arrange.menus", role="AXMenuItem", title=parent, path=prefix)
    empty = dict(item, path=prefix + "/AXMenu/AXMenuItem", title=None, enabled=False, identifier="globalMenuItemCall:")
    full = dict(empty, title=leaf, enabled=True, path=empty["path"] + f"[{leaf}]")
    for children, valid in (([empty], True), ([full], True), ([], False), ([full, full], False)):
        target, why = evidence.open_spec(by_id["key_commands"], dict(captured, census=[item, *children]), projection, titles)
        case(f"{locale} binds only one Key Commands action", bool(target) == valid, why)
    case(f"{locale} Key Commands parent is in the shipped strings",
         canon.presence("strings", locale.replace("-", "_") if locale.startswith("zh-") else locale.split("-")[0],
                        parent) == canon.SHIPS)
    title = titles["newTracksMenuItem"][locale]
    shipped = locale.replace("-", "_") if locale.startswith("zh-") else locale.split("-")[0]
    case(f"{locale} new tracks command is in the pinned app strings",
         canon.presence("strings", shipped, title) == canon.SHIPS)
    track, = [r for r in rows if r.get("title") == title and "/AXMenuItem[" in r["path"]
              and len(evidence._titles(r["path"])) == 2]
    track.update(shortcut="N", modifiers=2)
    save, _ = evidence.resolve({"label": "saveAsMenuItem"}, captured, projection)
    save_row, = [r for r in rows if r["path"] == save]
    for name, kind, selected in (("save_as", "menu-path", save_row), ("new_tracks", "menu-shortcut", track)):
        target, reason = evidence.open_spec(by_id[name], captured, projection, plan_json["menu_titles"])
        case(f"{locale} resolves the {kind} on its own exact menu path",
             target and target["open"]["kind"] == kind and target["open"]["path"] == selected["path"], reason)
        if not target:
            continue
        expected = target["identity"]
        key = dict(role=expected["role"], subrole=expected["subrole"], title=expected.get("title", ""))
        path = key["role"] + (f"[{key['title']}]" if key["title"] else "")
        root = {k: v for k, v in expected.items() if k not in ("control", "witnesses")}
        child = dict(expected["control"], surface=target["surface"], path=path + "/" + expected["control"]["role"])
        witnesses = [dict(w, surface=target["surface"], path=path + "/" + w["role"])
                     for w in expected.get("witnesses", [])]
        if name == "save_as":
            witnesses.append(dict(surface=target["surface"], path=path + "/AXButton", role="AXButton",
                                  identifier="CancelButton", enabled=True))
        batch = [dict(root, surface=target["surface"], path=path), child, *witnesses]
        close = [f"AXCancelButton({key['role']})"]
        case(f"{locale} accepts the matched {name} root and controls",
             evidence.matched_surface(target, batch, [key], close))
        for problem, children in (("absent", []), ("duplicate", [child, child]),
                                  ("unrelated", [dict(child, path="AXWindow[other]/AXButton")]),
                                  ("nested", [dict(child, path=path + "/AXSheet/AXButton")])):
            case(f"{locale} rejects {problem} control in {name}",
                 not evidence.matched_surface(target, [batch[0], *children, *witnesses], [key], close))
        if witnesses:
            case(f"{locale} rejects a generic filename panel",
                 not evidence.matched_surface(target, batch[:2], [key], close))
    missing_menu = dict(captured, census=[r for r in captured["census"] if r is not track])
    steps = dict(plan_json, steps=[by_id["new_tracks"]])
    rows_missing, statuses, ok = nav.run(locale, steps, missing_menu, projection, "bin", "scratch", out=lambda _l: None)
    case(f"{locale} records a gap instead of guessing a missing action",
         not ok and not rows_missing and statuses[0]["status"] == "UNRESOLVED"
         and evidence.navigation_gaps(dict(steps=statuses, census=[]), steps, missing_menu, projection) == ["new_tracks"])
    track["shortcut"] = None
    save_row.update(shortcut="N", modifiers=2)
    calls.clear()
    refuse = load(NAV, "reassigned")
    stepper(refuse, [fine])
    reassigned = dict(plan_json, steps=[by_id["new_tracks"]])
    result, reports, ok = refuse.run(locale, reassigned, captured, projection, "bin", "scratch", out=lambda _l: None)
    case(f"{locale} reassigned shortcut never presses Save As",
         not ok and calls == [] and result == [] and reports[0]["status"] == "UNRESOLVED")
    step, why = evidence.open_spec(by_id["step_input_keyboard"], captured, projection)
    case(f"{locale} selects the keyboard item under Window",
         step and evidence.fold(evidence._titles(step["open"]["path"])[0])
         in evidence.label_strings(projection, "windowMenuBar"), why)


def matches_archive(target, rows, shown, methods):
    # The historical keyboard title belongs to this project, even if a current
    # campaign hands its checks a different disposable project.
    with patch.dict(os.environ, LPM_LOCALE_FIXTURE="Different.logicx"):
        return evidence.matched_surface(target, rows, shown, methods, fixture=evidence.fixture_identity("QualFixtureR11"))


# Private dynamic rows must not be learned from raw input or survive in any filed object.
with tempfile.TemporaryDirectory() as temp:
    root = Path(temp)
    (root / ".git").mkdir()
    (root / "docs/observations/evidence").mkdir(parents=True)
    host = dict(app="Logic Pro", version="fixture", build="test", locale="ko-KR", process="vnode-v1:" + "9" * 64)
    data = dict(kind="navigation-free", host=host, census=[dict(ROWS[0]),
                dict(surface="arrange.window", role="AXWindow", path="AXWindow", identifier="fixture")])
    for i, selector in enumerate(("_openRecentDocument:", "makeKeyAndOrderFront:")):
        value = f"Private-document-{i}"
        data["census"].append(dict(ROWS[0], identifier=selector, title=value,
                                   path=f"AXMenuBar/AXMenuBarItem[File]/AXMenu/AXMenuItem[{value}]"))
    path = root / "raw.json"
    labels_path = root / "labels.json"
    labels_path.write_text(json.dumps({"labels": {"demoMenuItem": dict(canonical=ROWS[0]["title"],
        variants=["Private-document-0", "Private-document-1"], roles=["AXMenuItem"], match="exact")}}))
    path.write_text(json.dumps(data))
    proposer = load(OBS / "locale-propose.py", "menu_proposal")
    def menu_values(path):
        return [h["string"] for h in proposer.main(path, labels_path)[2]["demoMenuItem"]]
    case("proposal excludes dynamic document entries before filing", menu_values(path) == [ROWS[0]["title"]])
    # Regeneration examines every evidence reference, including handwritten
    # JSON documents. Only a real census can supply a projected label.
    regen = load(OBS / "locale-regenerate.py", "menu_regenerate")
    note = root / "note.json"
    for other in ({"window": {"title": "Private-document-0"}}, [], {"host": host, "census": None}):
        note.write_text(json.dumps(other))
        origin, projected = regen._evidence_census({"evidence": [note.name, path.name]}, temp)
        case("regeneration skips non-census evidence and uses the public rows",
             origin == str(path) and projected is not None and "Private-document-" not in json.dumps(projected))
    evidence.retain_live_menu(root, data)
    extra = dict(ROWS[0], title="Private-after-retention", identifier="_openRecentDocument:",
                 path="AXMenuBar/AXMenuBarItem[File]/AXMenu/AXMenuItem[Private-after-retention]")
    tampered = dict(data, census=data["census"] + [extra])
    path.write_text(json.dumps(tampered))
    with patch.object(records, "canon_blocks", return_value=({}, [], [])), patch("builtins.print"):
        refused = records.main(path, root, True, canon=object())
    case("replay rejects unmeasured rows even when publication would hide them",
         refused == 1 and not list((root / "docs/observations").rglob("*.json*")))
    path.write_text(json.dumps(data))
    with patch.object(records, "canon_blocks", return_value=({}, [], [])), patch("builtins.print"):
        filed = records.main(path, root, True, canon=object())
    case("a menu with recent and open documents can be recorded safely", filed == 0)
    files = list((root / "docs/observations").rglob("*.json*"))
    case("dynamic document names stay out of both records and evidence",
         len(files) == 2 and all("Private-document-" not in file.read_text() for file in files))
    for file in files:
        if file.suffix == ".jsonl":
            case("the published menu alone yields the same safe proposals", menu_values(file) == [ROWS[0]["title"]])

# A location named after an export setting must not become evidence, even after filing.
proposer = load(OBS / "locale-propose.py", "panel_proposal")
with tempfile.TemporaryDirectory() as temp:
    root = Path(temp)
    docs = root / "docs"
    folder = docs / "observations/evidence"
    folder.mkdir(parents=True)
    (docs / "locale").mkdir()
    labels_path = docs / "locale/ui-labels.json"
    labels_path.write_text(json.dumps(projection), encoding="utf-8")
    (root / ".git").mkdir()
    host = dict(app="Logic Pro", version="fixture", build="test", locale="ko-KR", process="vnode-v1:" + "a" * 64)
    options = "oneFilePerTrackPopupValue"
    panel_plan = dict(steps=[by_id[k] for k in ("save_as", "import_midi_file", "export_all_tracks_as_audio_files")])
    dialogs = samples["ko-KR"]["dialogs"]
    old = [dialogs[0], dialogs[1], dialogs[-1]]
    choice = next(r["value"] for r in old[-1] if r.get("identifier") == "_NS:317")
    prefix = "AXMenuBar/AXMenuBarItem[파일]/AXMenu/AXMenuItem[내보내기]/AXMenu/AXMenuItem"
    title = "모든 트랙을 오디오 파일로…"
    menu = dict(kind="navigation-free", host=host, census=[
        dict(ROWS[0], identifier="saveDocumentAs:"), dict(ROWS[2], identifier="globalMenuItemCall:"),
        dict(ROWS[3], title=title, identifier="globalMenuItemCall:", path=prefix + "[" + title + "]"),
        dict(surface="arrange.window", role="AXWindow", path="AXWindow", identifier="project")])
    (folder / "2026-11-18-ko-KR-navigation-free.census.jsonl").write_text(evidence.dumps(menu), encoding="utf-8")
    evidence.retain_live_menu(root, menu)
    for exact in (False, True):
        responses = []
        for i, original in enumerate(old):
            rows = [dict(r, surface=original[0]["surface"]) for r in original]
            for item in rows:
                if item.get("identifier") == "where popup":
                    item["value"] = choice
                if item.get("identifier") == "_NS:317" and not exact:
                    item["value"] = "Different option"
            current = rows[0]
            for role, ident in (("AXTextField", "saveAsNameTextField" if i == 0 else "Search"),
                                ("AXPopUpButton", "where popup")):
                control = next((r for r in rows if r.get("identifier") == ident), None)
                if control is None:
                    control = dict(role=role, surface=current["surface"], identifier=ident,
                                   path=current["path"] + "/" + role + "{" + ident + "}")
                    rows.append(control)
                if i != 2 or role != "AXPopUpButton":
                    control["value"] = f"Private-{i}-{ident}"
            if i == 2:
                old_path = current["path"]
                current["title"] = "Private-2-title"
                for child in rows:
                    child["path"] = "AXWindow[Private-2-title]" + child["path"][len(old_path):]
            current["description"] = f"Private-{i}-folder"
            rows.append(dict(surface=current["surface"], role="AXButton", title=f"Private-{i}-filename",
                             path=current["path"] + f"/AXButton[Private-{i}-path]"))
            shown = {k: current.get(k) or "" for k in ("role", "subrole", "title")}
            responses.append(dict(census=rows, appeared=[shown], closed_by=["AXCancelButton(AXWindow)"],
                                  opened=True, restored=True, project_untouched=True))
        raw = dict(kind="navigation", host=host, census=responses[-1]["census"])
        incoming = root / "incoming.json"
        incoming.write_text(json.dumps(raw), encoding="utf-8")
        hits = proposer.main(incoming, labels_path)[2].get(options, [])
        case("only the setting control can back the popup value",
             len(hits) == int(exact) and all(h["path"].endswith("{_NS:317}") for h in hits), hits)
        with patch.object(nav, "run_step", side_effect=responses):
            rows, reports, ok = nav.run("ko-KR", panel_plan, menu, projection, "bin", temp, out=lambda _: None)
        case("all three file panels resolved", ok and len(reports) == 3 and all(r["status"] == "OPENED" for r in reports))
        case("the report keeps only the verified file panel titles",
             [r["appeared"][0]["title"] for r in reports] == [old[0][0]["title"], old[1][0]["title"], ""])
        case("unconstrained export titles cannot survive inside any descendant path",
             "Private-2-title" not in json.dumps(rows))
        entry = dict(kind="navigation", host=host, census=rows, steps=reports)
        day = "2026-11-18" if exact else "2026-11-17"
        with patch.object(evidence, "_capture_time", return_value=day + "T10:00:00+00:00", create=True):
            evidence.retain_live_navigation(root, entry, menu, projection)
        if not exact:
            older = entry
        incoming.write_text(json.dumps(entry), encoding="utf-8")
        with patch.object(records, "canon_blocks", return_value=({}, [], [])), patch("builtins.print"):
            result = records.main(incoming, root, True, day)
        case("the three recognized file panels can be filed", result == 0)
        raw_path = folder / f"{day}-ko-KR-navigation.census.jsonl"
        if result == 0:
            published = [p.read_text(encoding="utf-8") for p in (docs / "observations").rglob("*.json*")]
            for i in range(3):
                case(f"file panel {i} publishes no filename or destination",
                     all(f"Private-{i}-" not in text for text in published))
            hits = proposer.main(raw_path, labels_path)[2].get(options, [])
            case("a location cannot promote a reading after filing", len(hits) == int(exact), hits)
            stored = evidence.load(raw_path)["census"]
            case("the folder value never enters evidence",
                 all(not r.get("value") for r in stored if r.get("identifier") == "where popup"))

    def bytes_filed():
        return {p.relative_to(docs): p.read_bytes() for p in (docs / "observations").rglob("*") if p.is_file()}

    def file_saved(captured, date=None):
        incoming.write_text(json.dumps(captured), encoding="utf-8")
        with patch.object(records, "canon_blocks", return_value=({}, [], [])), patch("builtins.print"):
            return records.main(incoming, root, True, date)

    def retain(steps, filename_day):
        item = dict(kind="navigation", host=host, steps=steps,
                    census=[row for row in rows if row["step"] in {s["id"] for s in steps}])
        with patch.object(evidence, "_capture_time", return_value=filename_day + "T10:00:00+00:00", create=True):
            evidence.retain_live_navigation(root, item, menu, projection)
        return item

    before = bytes_filed()
    case("refiling an older capture keeps its original date and cannot supersede the newer reading",
         file_saved(older) == 0 and bytes_filed() == before)
    case("an explicit date cannot promote an older reading",
         file_saved(older, "2026-11-22") != 0 and bytes_filed() == before)
    subset = retain(reports[:1], "2026-11-18")
    case("same-day Save alone cannot replace the shared evidence of three panels",
         file_saved(subset, "2026-11-18") != 0 and bytes_filed() == before)
    duplicate = retain(reports, "2026-11-18")
    case("identical readings at the same timestamp have independent capture identities",
         duplicate.get("capture") != entry.get("capture"))
    case("an exact retry requires no replacement", file_saved(entry, "2026-11-18") == 0 and bytes_filed() == before)

    # Fault after one file has reached disk. An interrupted publish cannot leave an
    # evidence file or a record behind, and must not touch an earlier publication.
    pending = retain(reports, "2026-11-20")
    link = os.link
    targets = []

    def interrupt(source, destination):
        targets.append(destination)
        if len(targets) == 2:
            raise KeyboardInterrupt
        link(source, destination)

    stopped = False
    with patch.object(os, "link", side_effect=interrupt):
        try:
            file_saved(pending, "2026-11-20")
        except KeyboardInterrupt:
            stopped = True
    case("interrupted filing rolls back only its own files", stopped and len(targets) == 2 and bytes_filed() == before)

    pack = load(OBS / "census_pack.py", "pack_dated_captures")
    tools = (evidence, None, types.SimpleNamespace(declared_logic=lambda _: host, render=json.dumps))
    with patch.object(pack, "_tools", return_value=tools):
        wrong = folder / "2026-11-22-ko-KR-navigation.census.jsonl"
        wrong.write_text(evidence.dumps(older), encoding="utf-8")
        try:
            pack.prune(root, dry_run=True, repoint=True)
            refused = False
        except ValueError:
            refused = True
        case("a misleading filename cannot put an old reading ahead of a new one", refused)
        wrong.unlink()
        removed, _ = pack.prune(root, repoint=True)
        case("prune after older replay keeps the genuine newer measurement",
             any(name.endswith("17-ko-KR-navigation.census.jsonl") for name in removed)
             and raw_path.is_file() and evidence.load(raw_path).get("capture") == entry["capture"])

# Re-file exactly the capture that ran. A later translation can resolve a former
# gap, and a new machine can give the disposable project a different name.
with tempfile.TemporaryDirectory() as temp:
    root = Path(temp)
    (root / ".git").mkdir()
    folder = root / "docs/observations/evidence"
    folder.mkdir(parents=True)
    (root / "docs/locale").mkdir()
    current = root / "docs/locale/ui-labels.json"
    current.write_text(json.dumps(projection), encoding="utf-8")
    original = json.loads(json.dumps(projection))
    original["labels"].pop("savePanelWindowTitle")
    subset = samples["ko-KR"]
    menu = dict(host=host, kind="navigation-free", menu_bar=[],
                census=[*subset["menu"], dict(role="AXWindow", path="AXWindow", surface="arrange.window", identifier="project")])
    steps = [by_id["save_as"], by_id["step_input_keyboard"]]
    saved = steps[0]
    keyboard = steps[1]
    old_target, _ = evidence.open_spec(saved, menu, original)
    new_target, _ = evidence.open_spec(saved, menu, projection)
    case("a translation learned after capture can now resolve the old gap", old_target is None and new_target)
    panel = next(b for b in subset["dialogs"] if b[0]["surface"] == "editor.step")
    rows = [dict(r, step=keyboard["id"], surface="editor.step") for r in panel]
    target, _ = evidence.open_spec(keyboard, menu, original)
    shown = {k: rows[0][k] for k in ("role", "title", "subrole")}
    reports = [dict(id=saved["id"], surface=saved["surface"], rows=0, status="UNRESOLVED", plan=saved, target=None),
               dict(id=keyboard["id"], surface="editor.step", rows=len(rows), status="OPENED",
                    restored=True, project_untouched=True, plan=keyboard, target=target,
                    closed_by=["AXCloseButton(AXWindow)"], appeared=[shown])]
    capture = dict(host=host, kind="navigation", steps=reports, census=rows)
    with patch.dict(os.environ, LPM_LOCALE_FIXTURE="/private/demo/QualFixtureR11.logicx"):
        evidence.retain_live_menu(root, menu)
        evidence.retain_live_navigation(root, capture, menu, original)
    newer = dict(menu, census=menu["census"][-2:])
    (folder / "2026-11-19-ko-KR-navigation-free.census.jsonl").write_text(evidence.dumps(newer), encoding="utf-8")
    with patch.dict(os.environ, LPM_LOCALE_FIXTURE="Another fixture.logicx"):
        gaps = evidence.verify_capture(root, capture, plan_json)
        case("ingestion retains the unresolved step and recognizes the original keyboard",
             gaps == ["save_as"] and records.verify_capture(root, capture) == gaps)
    case("the original disposable path is not stored in the capture receipts",
         not any(b"/private/demo/" in p.read_bytes() for p in (root / ".git").rglob("*.navigation")))

# These historical dialog excerpts supply real descendant paths and controls,
# never live qualification or evidence of a current release.
for locale, sample in samples.items():
    document = dict(host={"locale": locale})
    expected_count = {"en-US": 0, "ko-KR": 7, "zh-CN": 5}.get(locale, 6)
    case(f"{locale} preserves every recorded panel", len(sample["dialogs"]) == expected_count)
    for batch in sample["dialogs"]:
        root = batch[0]
        shown = [{field: root.get(field) or "" for field in ("role", "subrole", "title")}]
        methods = [f"AXCancelButton({root['role']})"]
        identities = {name: evidence.surface_identity(s, document, projection) for name, s in by_id.items()}
        matching = [name for name, identity in identities.items()
                    if identity and matches_archive({"identity": identity}, batch, shown, methods)]
        case(f"{locale} {root['surface']} has a unique measured signature",
             len(matching) == 1 and by_id[matching[0]]["surface"] == root["surface"], matching)
        if len(matching) != 1:
            continue
        target = {"identity": identities[matching[0]]}
        def accepted(modified, closer=methods):
            key = {key: modified[0].get(key) or "" for key in ("role", "subrole", "title")}
            return matches_archive(target, modified, [key], closer)

        name = matching[0]
        if name in ("save_as", "import_midi_file", "export_all_tracks_as_audio_files"):
            case("a file panel cannot use a window close button", not accepted(batch, ["AXCloseButton(AXWindow)"]))
            cancel = [r for r in batch if r.get("identifier") == "CancelButton"]
            for closer in (methods, ["CancelButton(AXWindow)"]):
                case(f"{locale} {name} {closer} requires one enabled Cancel", accepted(batch, closer)
                     and not accepted(batch + cancel, closer)
                     and not accepted([r for r in batch if r not in cancel], closer)
                     and not accepted([dict(r, enabled=False) if r in cancel else r for r in batch], closer))
        if name == "export_all_tracks_as_audio_files":
            value = next(r["value"] for r in batch if r.get("identifier") == "_NS:317")
            collision = [dict(r, value=value) if r.get("identifier") == "where popup" else r for r in batch]
            case("a folder with the option's name does not break export", accepted(collision))
            case("a destination cannot stand in for the per-track control",
                 not accepted([r for r in collision if r.get("identifier") != "_NS:317"]))
        if name in ("control_surface_setup", "go_to_position"):
            case("a title alone does not identify the requested window", not accepted(batch[:1]))
        if name == "step_input_keyboard":
            other = [dict(r, path=r["path"].replace("QualFixtureR11", "Other")) for r in batch]
            other[0]["title"] = other[0]["title"].replace("QualFixtureR11", "Other")
            case("the keyboard belongs to the active fixture", not accepted(other))
            case("a conflicting document cannot own the keyboard",
                 not accepted([dict(batch[0], fixtureDocument=False), *batch[1:]]))

        missing = {"save_as": "AXRadioButton", "step_input_keyboard": "AXCheckBox",
                   "export_all_tracks_as_audio_files": "AXPopUpButton"}.get(matching[0])
        if missing:
            similar = [r for r in batch if r["role"] != missing]
            case(f"{locale} generic {matching[0]} lookalike rejected",
                 not matches_archive(target, similar, shown, methods))

with tempfile.TemporaryDirectory() as temp:
    repo = Path(temp)
    folder = repo / "docs/observations/evidence"
    folder.mkdir(parents=True)
    (repo / "docs/locale").mkdir()
    (repo / "docs/locale/ui-labels.json").write_text(json.dumps(projection), encoding="utf-8")
    menu = dict(CENSUS, host=dict(app="Logic Pro", locale="ko-KR", process="vnode-v1:" + "5" * 64, version="fixture", build="test"),
                kind="navigation-free", census=[*ROWS, {"surface": "arrange.window", "role": "AXWindow", "path": "AXWindow", "identifier": "project"}])
    (folder / "2026-11-18-ko-KR-navigation-free.census.jsonl").write_text(evidence.dumps(menu), encoding="utf-8")
    keyboard = by_id["key_commands"]
    target, _ = evidence.open_spec(keyboard, menu, projection, plan_json["menu_titles"])
    identity = target["identity"]
    title = identity["title_prefix"] + " – U.S. – Edited"
    root = dict(role="AXWindow", subrole="AXStandardWindow", title=title)
    fields = dict(surface=keyboard["surface"], step=keyboard["id"])
    base = "AXWindow[" + title + "]"
    reading = [dict(root, **fields, path=base), dict(fields, path=base + "/AXTextField",
                                                    role="AXTextField", subrole="AXSearchField")]
    report = dict(id=keyboard["id"], surface=keyboard["surface"], rows=2, status="OPENED", restored=True,
                  project_untouched=True, plan=keyboard, target=target, closed_by=["AXCloseButton(AXWindow)"],
                  appeared=[root])
    doc = dict(kind="navigation", host=menu["host"], steps=[report], census=reading)
    (repo / ".git").mkdir()
    for reading_doc in (menu, doc):
        try:
            records.verify_capture(repo, reading_doc)
            fabricated = True
        except ValueError:
            fabricated = False
        case("a matching, correctly formatted launch alone cannot authorize filing", not fabricated)
    evidence.retain_live_menu(repo, menu)
    try:
        records.verify_capture(repo, doc)
        unobserved = True
    except ValueError:
        unobserved = False
    case("a genuine menu does not authorize a fabricated dialog", not unobserved)
    other = dict(menu, host=dict(menu["host"], locale="ja-JP"))
    try:
        evidence.retain_live_menu(repo, other)
        shared = True
    except ValueError:
        shared = False
    case("one launch cannot supply two locale gates", not shared)
    evidence.retain_live_navigation(repo, doc, menu, projection)
    case("a verified subset with a localized title prefix and search field can be filed",
         records.verify_capture(repo, doc) == [])
    changed_labels = repo / "docs/locale/ui-labels.json"
    later = folder / "2026-11-19-ko-KR-navigation-free.census.jsonl"
    for name in ("different projection", "later menu", "different fixture"):
        if name == "different projection":
            changed_labels.write_text('{"labels":{}}', encoding="utf-8")
        if name == "later menu":
            later.write_text(evidence.dumps(dict(menu, census=menu["census"][2:])), encoding="utf-8")
        try:
            with patch.dict(os.environ, LPM_LOCALE_FIXTURE="Different.logicx"):
                records.verify_capture(repo, doc)
            valid = True
        except ValueError:
            valid = False
        case("the saved navigation replays after a " + name, valid)
        changed_labels.write_text(json.dumps(projection), encoding="utf-8")
        later.unlink(missing_ok=True)

    def accepts_batch(rows):
        try:
            item = dict(doc, steps=[dict(report, rows=len(rows))], census=rows)
            return evidence.navigation_gaps(item, dict(plan_json, steps=[keyboard]), menu, projection) == []
        except ValueError:
            return False

    bare = dict(fields, path=base + "/AXGroup", role="AXGroup")
    case("a search field is reported even without text", accepts_batch(reading))
    case("bare structure cannot add a navigated reading", not accepts_batch([*reading, bare]))
    case("a nested object cannot supply a reading", not accepts_batch([*reading, dict(bare, help=reading[1])]))
    case("a root cannot smuggle a nested reading", not accepts_batch([dict(reading[0], description=bare), *reading[1:]]))
    for leaf in ("AXTable", "AXOutline", "AXBrowser"):
        container = dict(fields, path=base + "/" + leaf, role=leaf, description="List")
        case(f"the probe can report a {leaf} container", accepts_batch([*reading, container]))
        buried = dict(reading[1], path=container["path"] + "/AXRow/AXTextField")
        case(f"the probe never reads inside {leaf}", not accepts_batch([reading[0], buried]))
    for path in (base + "/AXButton", base + "/AXTextField{unclosed",
                 base + "/AXGroup" * (target["depth"] + 1) + "/AXTextField",
                 "AXSheet/AXTextField", base + "/AXPopover/AXTextField"):
        case(f"impossible search witness at {path}", not accepts_batch([reading[0], dict(reading[1], path=path)]))
    edge = base + "/AXGroup" * target["depth"] + "/AXTextField"
    case("a search control at the last visited depth is reachable",
         accepts_batch([reading[0], dict(reading[1], path=edge)]))

    def accepts_inventory(rows):
        try:
            evidence.verify_menu_source(dict(menu, census=rows))
            return True
        except ValueError:
            return False

    inventory = menu["census"]
    case("both inventories together are valid", accepts_inventory(inventory))
    for extra in ({}, {"subrole": "AXSearchField"}, {"description": ROWS[0]}):
        unread = dict(surface="arrange.window", role="AXWindow", path="AXWindow", **extra)
        case("a project inventory needs a string-bearing row", not accepts_inventory([*ROWS, unread]))
    case("the menu tree alone is not a read-only census", not accepts_inventory(inventory[:-1]))
    case("the window alone is not a read-only census", not accepts_inventory(inventory[-1:]))
    for path in ("AXMenuBar/AXMenuBarItem[File]/AXSheet/AXMenuItem",
                 "AXMenuBar/AXMenuBarItem[File]/AXMenu/AXButton",
                 "AXMenuBar/AXMenuBarItem[File]" + "/AXMenu/AXMenuItem" * 4,
                 "AXWindow/AXMenuItem"):
        case(f"impossible menu reading at {path}", not accepts_inventory([*inventory, dict(ROWS[0], path=path)]))
    for path in ("AXWindow/AXButton", "AXWindow" + "/AXGroup" * 9 + "/AXSlider",
                 "AXWindow/AXSheet/AXSlider", "AXMenuBar/AXSlider"):
        case(f"impossible project reading at {path}", not accepts_inventory(
            [*inventory, dict(inventory[-1], path=path, role="AXSlider", title="Slider")]))
    for forged in (dict(menu["host"], app="Other App"), dict(menu["host"], process="5" * 64),
                   dict(menu["host"], process="vnode-v1:" + "4" * 64)):
        for kind in ("navigation-free", "navigation"):
            changed = dict(menu if kind == "navigation-free" else doc, host=forged)
            (folder / "2026-11-18-ko-KR-navigation-free.census.jsonl").write_text(
                evidence.dumps(dict(menu, host=forged)), encoding="utf-8")
            try:
                records.verify_capture(repo, changed)
                valid = True
            except ValueError:
                valid = False
            case("two matching headers alone cannot establish a new launch", not valid)
    (folder / "2026-11-18-ko-KR-navigation-free.census.jsonl").write_text(evidence.dumps(menu), encoding="utf-8")
    for role, path in (("AXSheet", "AXWindow/AXSheet"), ("AXAlert", "AXWindow/AXGroup/AXAlert"),
                       ("AXButton", "AXWindow/AXGroup/AXWindow/AXButton"),
                       ("AXButton", "AXWindow/AXSheet[Panel]/AXButton")):
        try:
            records.verify_capture(repo, dict(menu, census=[*ROWS, dict(surface="arrange.window", role=role, path=path)]))
            valid = True
        except ValueError:
            valid = False
        case("a read-only tree cannot supply a reading from an embedded screen", not valid)
    for problem, item in (("missing report", dict(doc, steps=[])),
                          ("wrong launch", dict(doc, host=dict(doc["host"], process="vnode-v1:" + "6" * 64))),
                          ("wrong role", dict(doc, census=[reading[0], dict(reading[1], subrole="AXOther")])),
                          ("wrong closer", dict(doc, steps=[dict(report, closed_by=["CancelButton(AXWindow)"])])),
                          ("legacy", {k: v for k, v in doc.items() if k != "steps"}),
                          ("masquerading as read-only", dict(doc, kind="navigation-free"))):
        path = repo / "incoming.json"
        path.write_text(json.dumps(item), encoding="utf-8")
        case(f"the writer refuses {problem} before filing",
             records.main(path, repo, write=True) != 0 and len(list(folder.iterdir())) == 1)

case("a missing identity cannot actuate a known opener",
     nav.open_spec(dict(by_id["save_as"], identity={}), CENSUS, projection)[0] is None)
case("an unknown locale cannot borrow the title from another language",
     nav.open_spec(by_id["save_as"], dict(CENSUS, host={"locale": "xx-XX"}), projection)[0] is None)
case("a string masquerading as a true restoration is refused",
     fake_run(nav, [MAIN], False, probe_restored="false")["restored"] is False)
for windows in ([], [MAIN, MAIN], [dict(MAIN, subrole="AXDialog")], [MAIN, {"role": "AXSheet"}]):
    guarded = load(NAV, "baseline_fixture")
    guarded.windows = lambda _path: windows
    presses = []
    try:
        guarded.run_step("bin", {}, str(fixture.parent), str(fixture), runner=lambda *_a, **_k: presses.append(1))
        stopped = False
    except RuntimeError:
        stopped = True
    case("an unsafe initial window set stops before the first press", stopped and not presses)

for wrong in (dict(fine, appeared=[APPEARED, {"role": "AXSheet"}]), dict(fine, closed_by=["AXCancel(menu)"]),
              dict(fine, census=[dict(fine["census"][0], subrole="AXSystemDialog")])):
    probe = load(NAV, "unexpected_surface")
    calls.clear()
    stepper(probe, [wrong, fine])
    rows, reports, ok = probe.run("ko-KR", plan, CENSUS, LABELS, "bin", "scratch", out=lambda _l: None)
    case("an unexpected surface never supplies a row or permits a second step",
         not ok and not rows and calls == ["A"])


# These three names and the selector are the actual File submenu paths of the
# ten navigation-free captures at 2c18b6e7c. The toolbar uses a different Italian name.
bounce_paths = {
    "de-DE": ("Ablage", "Bouncen", "Projekt oder Abschnitt …"),
    "en-US": ("File", "Bounce", "Project or Section…"),
    "es-ES": ("Archivo", "Bounce", "Proyecto o sección…"),
    "fr-FR": ("Fichier", "Bounce", "Projet ou section…"),
    "it-IT": ("File", "Esegui il bounce", "Progetto o sezione…"),
    "ja-JP": ("ファイル", "バウンス", "プロジェクトまたは選択範囲…"),
    "ko-KR": ("파일", "바운스", "프로젝트 또는 섹션…"),
    "pt-BR": ("Arquivo", "Renderizar", "Projeto ou Seção…"),
    "zh-CN": ("文件", "并轨", "项目或部分…"),
    "zh-TW": ("檔案", "併軌", "計畫案或段落⋯"),
}
bounce, = [s for s in plan_json["steps"] if s["id"] == "bounce"]
policy = json.loads((HERE.parent / "docs/locale/ui-labels.json").read_text(encoding="utf-8"))
case("bounce covers each supported locale", set(bounce_paths) == set(policy["supported_locales"]))


def bounce_leaf(bar, parent, title):
    path = f"AXMenuBar/AXMenuBarItem[{bar}]/AXMenu/AXMenuItem[{parent}]/AXMenu/AXMenuItem[{title}]"
    return dict(role="AXMenuItem", surface="arrange.menus", title=title, path=path,
                enabled=True, identifier="globalMenuItemCall:")


for loc, titles in bounce_paths.items():
    case(f"{loc} menu paths are the ones the bounce presses",
         all(title in [policy["labels"][name]["canonical"], *policy["labels"][name]["variants"]]
             for title, name in zip(titles, ("fileMenuBar", "bounceMenuItem", "projectOrSectionMenuItem"))))
    leaf = bounce_leaf(*titles)
    captured = dict(host={"locale": loc}, census=[leaf])
    target, reason = evidence.open_spec(bounce, captured, policy)
    case(f"{loc} binds the File submenu and selector in the live spec",
         target and target["open"] == dict(kind="menu-path", path=leaf["path"], identifier=leaf["identifier"]), reason)

italian = bounce_leaf(*bounce_paths["it-IT"])
for problem, candidates in (
    ("toolbar name", [bounce_leaf("File", "Bounce", italian["title"])]),
    ("different bar", [bounce_leaf("Edit", *bounce_paths["it-IT"][1:])]),
    ("extra submenu", [dict(italian, path=italian["path"].replace("]/AXMenu/", "]/AXMenu/AXMenuItem[X]/AXMenu/", 1))]),
    ("other selector", [dict(italian, identifier="other:")]),
    ("absent selector", [dict(italian, identifier=None)]),
    ("disabled target", [dict(italian, enabled=False)]),
    ("changed leaf", [dict(italian, title="other")]),
    ("ambiguous path", [italian, dict(italian, identifier="other:")]),
    ("duplicated command", [italian, italian]),
    ("another language", [bounce_leaf(*bounce_paths["en-US"])]),
):
    captured = dict(host={"locale": "it-IT"}, census=candidates)
    case(f"bounce rejects {problem}", evidence.open_spec(bounce, captured, policy)[0] is None)

for problem, edits in (("toolbar", dict(role="AXButton")), ("tooltip", dict(attribute="help")),
                       ("another locale", dict(locale="en-US"))):
    changed = json.loads(json.dumps(policy))
    changed["labels"]["bounceMenuItem"]["provenance"][bounce_paths["it-IT"][1]].update(edits)
    captured = dict(host={"locale": "it-IT"}, census=[italian])
    case(f"the Italian menu name cannot come from {problem}",
         evidence.open_spec(bounce, captured, changed)[0] is None)

if failures:
    for line in failures:
        print(f"FAIL {line}")
    sys.exit(1)
print(f"{ran[0]} case(s) pass: a step is found by the locale's own strings and a step that cannot be undone stops the run")
