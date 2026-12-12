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
spec, why = nav.open_spec({"id": "s", "surface": "x", "open": [{"label": "nope"}, {"shortcut": {"char": "N", "mods": 2}}]}, CENSUS, LABELS)
case("the next strategy resolves to an exact menu item",
     spec and spec["open"]["kind"] == "menu-shortcut" and spec["open"]["path"] == ROWS[0]["path"], (spec, why))
ambiguous = dict(CENSUS, census=ROWS + [dict(ROWS[0], path="another command")])
case("a duplicate shortcut is never pressed", nav.open_spec(
    {"id": "duplicate", "surface": "x", "open": [{"shortcut": {"char": "n", "mods": 2}}]},
    ambiguous, LABELS)[0] is None)
spec, why = nav.open_spec({"id": "s", "surface": "x", "open": [{"label": "nope"}]}, CENSUS, LABELS)
case("no strategy resolving is UNRESOLVED, with the reason", spec is None and why, why)

# ---- the way back ------------------------------------------------------------------------------------
fixture = Path(tempfile.mkdtemp()) / "P.logicx"
(fixture / "Alternatives").mkdir(parents=True)
(fixture / "Alternatives/x").write_text("a", encoding="utf-8")


def fake_run(module, after_windows, touch, opened=True, probe_restored=True):
    """Run one step with fakes: `windows` answers `[before, after]` in turn; `touch` moves the project."""
    answers = [[{"title": "main"}]] + (after_windows if after_windows and isinstance(after_windows[0], list)
                                       else [after_windows])
    module.windows = lambda _binary: answers.pop(0) if len(answers) > 1 else answers[0]
    module.sleep = lambda _s: None

    def runner(_cmd, **_kw):
        if touch:
            (fixture / "Alternatives/x").write_text("changed", encoding="utf-8")
            os.utime(fixture / "Alternatives/x", None)
        body = {"opened": opened, "restored": probe_restored, "census": [{"surface": "s", "path": "p", "role": "r", "title": "t"}],
                "closed_by": ["AXCancelButton"]}
        return types.SimpleNamespace(stdout=json.dumps(body), stderr="", returncode=0)
    with tempfile.TemporaryDirectory() as scratch:
        return module.run_step("bin", {"surface": "s"}, scratch, str(fixture), runner)


good = fake_run(nav, [{"title": "main"}], touch=False)
case("a step that restores the windows and leaves the project alone is restored",
     good["restored"] and good["project_untouched"], good)
left = fake_run(nav, [{"title": "main"}, {"title": "sheet"}], touch=False)
case("a window left open is NOT restored", left["restored"] is False, left)
late = fake_run(nav, [[{"title": "main"}, {"title": "sheet"}], [{"title": "main"}]], touch=False)
case("a sheet that closes late, within the bounded settle, is restored", late["restored"] is True, late)
moved = fake_run(nav, [{"title": "main"}], touch=True)
case("a project whose modification time moved is flagged", moved["project_untouched"] is False, moved)
case("the probe's own `restored: false` is believed", fake_run(nav, [{"title": "main"}], False, probe_restored=False)["restored"] is False)

m = mutated('    result["restored"] = bool(result.get("restored")) and after_windows == before_windows\n',
            '    result["restored"] = bool(result.get("restored"))\n', "mut_nav_windows")
case("MUTANT: trusting the probe alone misses a window left open", fake_run(m, [{"title": "main"}, {"title": "sheet"}], False)["restored"] is True)
m = mutated('    result["project_untouched"] = after_mtime == before_mtime\n', '    result["project_untouched"] = True\n', "mut_nav_mtime")
case("MUTANT: ignoring the modification time misses a touched project", fake_run(m, [{"title": "main"}], True)["project_untouched"] is True)

# a run stops at the first step that was not undone, and keeps nothing from it
plan = {"steps": [{"id": "a", "surface": "s", "open": [{"shortcut": {"char": "A", "mods": 0}}]},
                  {"id": "b", "surface": "s", "open": [{"shortcut": {"char": "B", "mods": 0}}]}]}
calls = []


def stepper(module, results):
    seq = list(results)

    def one(_binary, spec, _scratch, _fixture=None, _runner=None):
        calls.append(spec["open"]["char"])
        return seq.pop(0)
    module.run_step = one


bad = {"census": [{"path": "x"}], "restored": False, "project_untouched": True, "opened": True}
fine = {"census": [{"path": "y"}], "restored": True, "project_untouched": True, "opened": True}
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
valid = dict(fine, census=[{"surface": "s", "role": "AXButton", "path": "p"}])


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
