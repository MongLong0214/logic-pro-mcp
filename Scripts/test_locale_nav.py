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
                               "provenance": {"저장": {"locale": "ko-KR"}}}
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
partial = projected(unresolved, [valid])
case("an unresolved menu path cannot count", evidence.navigation_gaps(partial, unresolved, CENSUS, LABELS) == ["b"])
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
case("no step carries a localised string", all(not any(ord(c) > 0x2FF for c in json.dumps(s)) for s in plan_json["steps"]))

# Resolve a menu and a key equivalent against the actual label projection in each supported locale.
# The openers below are fixtures. They do not claim that a probe reached a window on this release.
projection = json.loads((HERE.parent / "docs/locale/ui-labels.json").read_text(encoding="utf-8"))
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
    ref = dict(id=record, host=CENSUS["host"], surface="project.lifecycle", evidence=[rel])
    Path(temp, record + ".json").write_text(json.dumps(ref), encoding="utf-8")
    package = dict(surface="project.lifecycle", role="AXRadioButton", title="패키지")
    imported = dict(surface="project.lifecycle", role="AXButton", title="열기")
    wanted = dict(identity=dict(witnesses=[package]))
    previous = None
    for opened in (True, False):
        steps = [dict(id="save_as", status="OPENED" if opened else "HOLD", target=wanted),
                 dict(id="midi_import", status="OPENED")]
        rows = [imported, package] if opened else [imported]
        payload = dict(kind="navigation", host=ref["host"], steps=steps, census=rows)
        capture.write_text(evidence.dumps(payload), encoding="utf-8")
        digest = ledger.record_facts(record, temp)["sha256"]
        words = ledger.record_strings(record, temp)
        case("only an observed Save control supports its citation",
             guard.sighting(ref, package["title"], package["role"], "title") == opened)
        case("a failed sibling cannot rebind an observed label", (package["title"] in words) == opened)
        case("the successful sibling remains observable",
             guard.sighting(ref, imported["title"], "AXButton", "title") and imported["title"] in words)
        case("the full replacement changes its binding", digest != previous)
        previous = digest
    payload["steps"][0]["status"] = "UNRESOLVED"
    capture.write_text(evidence.dumps(payload), encoding="utf-8")
    case("the header still participates in the digest", ledger.record_facts(record, temp)["sha256"] != previous)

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
measured = evidence.surface_identity(by_id["save_as"], english, promoted)
case("a measured canonical title resolves after promotion", measured and measured.get("title") == "Save", measured)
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

# These are the menu leaves and identifying rows of the November 18 and 20
# captures at 025150fd. A repeat campaign prunes those files before checks.
# Only the key equivalent is simulated here: older captures did not include it.
samples = json.loads((OBS / "tests/navigation-menu-fixtures.json").read_text(encoding="utf-8"))
canon = load(HERE / "logic_canon.py", "menu_marker_canon")
case("the fixtures cover the supported locales", set(samples) == set(projection["supported_locales"]))
for locale, sample in samples.items():
    captured = dict(host={"locale": locale}, census=sample["menu"])
    rows = evidence.menu_rows(captured)
    title = plan_json["menu_titles"]["newTracksMenuItem"][locale]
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
         ok and not rows_missing and statuses[0]["status"] == "UNRESOLVED"
         and evidence.navigation_gaps(dict(steps=statuses, census=[]), steps, missing_menu, projection) == ["new_tracks"])
    track["shortcut"] = None
    save_row.update(shortcut="N", modifiers=2)
    calls.clear()
    refuse = load(NAV, "reassigned")
    stepper(refuse, [fine])
    reassigned = dict(plan_json, steps=[by_id["new_tracks"]])
    result, reports, ok = refuse.run(locale, reassigned, captured, projection, "bin", "scratch", out=lambda _l: None)
    case(f"{locale} reassigned shortcut never presses Save As",
         ok and calls == [] and result == [] and reports[0]["status"] == "UNRESOLVED")
    step, why = evidence.open_spec(by_id["step_input_keyboard"], captured, projection)
    case(f"{locale} selects the keyboard item under Window",
         step and evidence.fold(evidence._titles(step["open"]["path"])[0])
         in evidence.label_strings(projection, "windowMenuBar"), why)


def matches_archive(target, rows, shown, methods):
    # The historical keyboard title belongs to this project, even if a current
    # campaign hands its checks a different disposable project.
    with patch.dict(os.environ, LPM_LOCALE_FIXTURE="Different.logicx"):
        return evidence.matched_surface(target, rows, shown, methods, fixture=evidence.fixture_identity("QualFixtureR11"))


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
        entry = dict(kind="navigation", host=host, census=rows, steps=reports)
        evidence.retain_live_navigation(root, entry, menu, projection)
        incoming.write_text(json.dumps(entry), encoding="utf-8")
        with patch.object(records, "canon_blocks", return_value=({}, [], [])), patch("builtins.print"):
            result = records.main(incoming, root, True, "2026-11-18")
        case("the three recognized file panels can be filed", result == 0)
        raw_path = folder / "2026-11-18-ko-KR-navigation.census.jsonl"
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
             gaps == ["save_as"] and records.verify_capture(root, capture) is None)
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
            if cancel:
                closer = ["CancelButton(AXWindow)"]
                case("only one named and enabled Cancel can be used", accepted(batch, closer)
                     and not accepted(batch + cancel, closer)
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
    target, _ = evidence.open_spec(keyboard, menu, projection)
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
         records.verify_capture(repo, doc) is None)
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
            return evidence.navigation_gaps(item, dict(steps=[keyboard]), menu, projection) == []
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


tables = load(HERE / "logic_ui_labels.py", "bounce_projections")
for loc, titles in bounce_paths.items():
    case(f"{loc} menu paths are reachable from the bounce helper",
         all(title.lower() in choices for title, choices in zip(titles, (
             tables.FILE_MENU_BAR_ITEM, tables.BOUNCE_DIALOG_KEYWORDS, tables.BOUNCE_PROJECT_OR_SECTION))))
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
