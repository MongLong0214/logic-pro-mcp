#!/usr/bin/env python3
"""Prove the census tool and the regenerate path, against fixtures. Nothing here touches Logic.

    label-census.py       reads a running Logic (read-only) and files observation records that name the
                          Logic version and build; refuses a census that cannot, and one whose locale it
                          cannot prove
    locale-regenerate.py  feeds those records into the ledger as a diff; refuses a record with no
                          version/build or on another release; never overwrites a changed reading

Each refusal is shown with a MUTANT: the tool's own source with the line that refuses neutralised, run
through the same scenario, which must then go through. A replacement that does not match exactly once
fails the suite.
"""
import ast
import importlib.util
import json
import os
import sys
import tempfile
import types
from pathlib import Path

HERE = Path(__file__).resolve().parent
OBS_TOOLS = HERE / "observations"
CENSUS_PY = OBS_TOOLS / "label-census.py"
REGEN_PY = OBS_TOOLS / "locale-regenerate.py"
RECORDS_PY = OBS_TOOLS / "locale_campaign_records.py"
PROBE = OBS_TOOLS / "locale-census.swift"


def load(path, name):
    spec = importlib.util.spec_from_file_location(name, path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def mutant(path, old, new, name):
    source = Path(path).read_text(encoding="utf-8")
    if source.count(old) != 1:
        raise SystemExit(f"mutant {name}: {old[:60]!r} occurs {source.count(old)} time(s), not once")
    module = types.ModuleType(name)
    module.__file__ = str(path)
    sys.modules[name] = module
    exec(compile(source.replace(old, new), str(path), "exec"), module.__dict__)
    return module


census = load(CENSUS_PY, "label_census")
regen = load(REGEN_PY, "locale_regenerate")
records_mod = load(RECORDS_PY, "locale_campaign_records")
labels = census._labels()
ran, failures = [0], []


def case(name, condition, detail=""):
    ran[0] += 1
    if not condition:
        failures.append(f"{name}: {detail}")


DECLARED = {"app": "Logic Pro", "version": "98.7", "build": "65432"}


def census_doc(version="98.7", build="65432", locale="ko-KR", menu_bar=None, rows=None):
    host = {"app": "Logic Pro", "version": version, "build": build, "locale": locale,
            "os": "macOS 26.3 (25D125)"}
    return {"host": host, "menu_bar": menu_bar or ["Apple", "Logic Pro", "파일", "편집", "트랙", "윈도우", "도움말", "보기"],
            "census": rows if rows is not None else [
                {"surface": "arrange.menus", "path": "AXMenuBar/AXMenuBarItem[편집]", "role": "AXMenuBarItem",
                 "title": "편집", "description": None, "help": None, "value": None, "identifier": None}]}


def repo_with_swift():
    root = Path(tempfile.mkdtemp())
    swift = root / "Sources/LogicProMCP/Accessibility"
    swift.mkdir(parents=True)
    (swift / "AXLocalePolicy.swift").write_text(
        'enum AXLocalePolicy {\n    static let currentLogicVersion = "98.7"\n'
        '    static let currentLogicBuild = "65432"\n}\n', encoding="utf-8")
    (root / "docs/observations").mkdir(parents=True)
    return root


class UnconfirmedCanon:
    """A canon in which every string's 32-bit prefix matches and no string comparison is pinned."""
    SHIPS, ABSENT, UNCONFIRMED = "ships", "absent", "unconfirmed"

    @staticmethod
    def load_manifest():
        return {"sources": {"strings": {"locales": ["ko"]}}}

    @staticmethod
    def presence(_source, _locale, _text):
        return UnconfirmedCanon.UNCONFIRMED

    @staticmethod
    def differs_only_by_decoration(_source, _locale, _text):
        return False


#: Stands in for `Scripts/logic_canon.py` in a fixture repository: records what the printed confirm
#: command hands it, so the test runs that command without Logic and without touching docs/canon.
CONFIRM_STUB = (
    "import json, os, sys\n"
    "out = os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), 'confirmed.json')\n"
    "stdin = []\n"
    "if '--stdin' in sys.argv:\n"
    "    stdin = [line.rstrip('\\n') for line in sys.stdin if line.rstrip('\\n')]\n"
    "if '--stdin-json' in sys.argv:\n"
    "    stdin = [json.loads(line) for line in sys.stdin if line.strip()]\n"
    "json.dump({'argv': sys.argv[1:], 'stdin': stdin}, open(out, 'w', encoding='utf-8'), ensure_ascii=False)\n"
)


def refusal_problems(module):
    """Run the unconfirmed-string refusal through `module`; return what is wrong with it (empty: none).

    The defect this pins: the refusal told the runner to `confirm --stdin < strings.txt` and never
    wrote strings.txt, so a runner following the printed instruction could never get past it.
    """
    import contextlib
    import io
    import shlex
    import shutil
    import subprocess
    repo = repo_with_swift()
    (repo / "Scripts").mkdir()
    (repo / "Scripts/logic_canon.py").write_text(CONFIRM_STUB, encoding="utf-8")
    row = {"surface": "arrange.menus", "path": "AXMenuBar/AXMenuBarItem[편집]", "role": "AXMenuBarItem",
           "description": None, "help": None, "value": None, "identifier": None}
    unplaced = ["편집", "it's  two\tspaced ", "line one\nit's a \\ line two"]
    doc = census_doc(rows=[dict(row, title=t) for t in unplaced])
    path = repo / "census.json"
    path.write_text(json.dumps(doc, ensure_ascii=False), encoding="utf-8")
    out = io.StringIO()
    with contextlib.redirect_stdout(out):
        rc = module.main(str(path), str(repo), True, date="2026-11-17", canon=UnconfirmedCanon)
    text = out.getvalue()
    problems = []
    if rc != 2:
        problems.append(f"exit {rc}, not the refusal's 2: {text}")
    if list((repo / "docs/observations").glob("*.json")):
        problems.append("a refused census filed records")
    listed = repo / "docs/observations/evidence/2026-11-17-ko-KR-navigation-free.unconfirmed.jsonl"
    if not listed.exists():
        problems.append(f"the refusal wrote no strings file at {listed}")
        return problems
    commands = [line.strip() for line in text.splitlines() if line.strip().startswith("python3 ")]
    if len(commands) != 1:
        problems.append(f"the refusal prints {len(commands)} runnable command(s), not one: {text}")
        return problems
    if not commands[0].endswith("< " + shlex.quote(str(listed))):
        problems.append(f"the printed command does not read the strings file: {commands[0]}")
    if "$'" in commands[0] or "\n" in commands[0]:
        problems.append(f"the printed command uses bash-only quoting or spans lines: {commands[0]!r}")
    # POSIX sh, not bash: /bin/sh is dash on Linux (where CI runs) and a bash-in-sh-mode on macOS.
    shells = ["/bin/sh"] + [p for p in ("/bin/dash", shutil.which("dash")) if p and os.path.exists(p)]
    for shell in dict.fromkeys(shells):
        (repo / "confirmed.json").unlink(missing_ok=True)
        ran_ = subprocess.run([shell, "-c", commands[0]], cwd=tempfile.mkdtemp(),
                              capture_output=True, text=True)
        if ran_.returncode != 0:
            problems.append(f"the printed command exits {ran_.returncode} under {shell}: {ran_.stderr.strip()[:300]}")
            continue
        got = json.loads((repo / "confirmed.json").read_text(encoding="utf-8"))
        handed = got["argv"][2:] + got["stdin"]
        if got["argv"][:2] != ["confirm", "--stdin-json"] or sorted(handed) != sorted(unplaced):
            problems.append(f"under {shell} the printed command hands confirm {got}, not exactly the unplaced {unplaced}")
    return problems


def same_day_readings():
    """The same path used to serve different bytes to a still-cited surface."""
    class KnownCanon(UnconfirmedCanon):
        @staticmethod
        def presence(_source, _locale, _text):
            return KnownCanon.SHIPS

    root = repo_with_swift()
    obs = root / "docs/observations"
    day = "2026-11-17"
    ev = load(HERE / "census_evidence.py", "multiple_readings")
    pack = load(OBS_TOOLS / "census_pack.py", "pack_multiple_readings")
    fixture = root / "input.json"
    labels_path = root / "docs/locale/ui-labels.json"
    labels_path.parent.mkdir(exist_ok=True)
    first = dict(role="AXMenuItem", path="AXMenuBar/AXMenuItem[first]", title="first", surface="arrange.menus")
    second = dict(role="AXButton", path="AXWindow/AXButton[second]", title="second",
                  help="Track header", surface="arrange.window")

    def file(rows):
        fixture.write_text(json.dumps(dict(census_doc(rows=rows), kind="navigation-free")), encoding="utf-8")
        rc = records_mod.main(fixture, root, True, day, KnownCanon)
        case("same-day capture accepted", rc == 0, rc)

    file([first, second])
    previous = {p: p.read_bytes() for p in obs.glob("*-census.json")}
    cited = next(p for p in previous if "arrange-track_headers" in p.name)
    bound = obs / json.loads(previous[cited])["evidence"][0]
    raw = bound.read_bytes()
    labels_path.write_text(json.dumps({"labels": {"a": {"coverage": {"ko-KR": "measured"},
                                                        "coverage_records": {"ko-KR": cited.stem},
                                                        "coverage_record_sha256": {"ko-KR":
                                                            labels.record_facts(cited.stem, str(obs))["sha256"]}}}}),
                           encoding="utf-8")
    # Interrupt each link. Neither a later raw file nor a partial record set may become the latest.
    from unittest.mock import patch
    real_link = os.link
    for at in (2, 3):
        linked = []
        def interrupted(src, dst):
            linked.append(dst)
            if len(linked) == at:
                raise OSError("interrupted")
            real_link(src, dst)
        with patch.object(os, "link", interrupted):
            try:
                file([dict(first, title="new reading"), second])
            except OSError as exc:
                case("interruption reaches the caller", str(exc) == "interrupted", exc)
        case("a failed filing leaves the older complete capture selectable",
             len(linked) == at and list((obs / "evidence").glob("*.census.jsonl")) == [bound]
             and set(obs.glob("*-census.json")) == set(previous), linked)

    nav = load(OBS_TOOLS / "nav-census.py", "nav_multiple_readings")
    newest = lambda: nav.newest_census(root, "ko-KR", DECLARED, ev)
    case("navigation can read a complete filing", newest()["census"] == [first, second])
    orphan = bound.with_name(bound.name.replace(day, f"{day}.000001"))
    orphan.write_bytes(raw)
    ledger = labels_path.read_bytes()
    try:
        pack.prune(root, repoint=True)
        refused = False
    except ValueError:
        refused = True
    case("an interrupted prior writer cannot authorize pruning or release a cited cell",
         refused and bound.exists() and cited.exists() and labels_path.read_bytes() == ledger)
    try:
        newest()
        refused = False
    except ValueError:
        refused = True
    case("navigation refuses raw evidence missing its records", refused)
    orphan.unlink()

    # Stop the writer without unwinding its stack after it links a record.
    import subprocess
    child = """
import os, sys
sys.path.insert(0,sys.argv[1])
import locale_campaign_records as r
class Known:
    SHIPS, ABSENT, UNCONFIRMED = 'ships', 'absent', 'unconfirmed'
    load_manifest = staticmethod(lambda: {'sources': {'strings': {'locales': ['ko']}}})
    presence = staticmethod(lambda *a: 'ships')
link = os.link
def stopped(src, dst):
    link(src, dst)
    os._exit(69)
os.link = stopped
r.main(sys.argv[2], sys.argv[3], True, sys.argv[4], Known)
"""
    stopped = subprocess.run([sys.executable, "-B", "-c", child, OBS_TOOLS, fixture, root, day])
    case("a hard stop left just the first new record linked",
         stopped.returncode == 69 and len(list(obs.glob("*-census.json"))) == len(previous) + 1)
    try:
        file([dict(first, title="new reading")])
    except FileExistsError:
        case("a killed writer must not block a changed retry", False)
        return
    case("retry removes only the interrupted writer's record",
         len(list(obs.glob("*-census.json"))) == len(previous) + 1 and len(newest()["census"]) == 1)
    case("a partial rerun leaves the previous raw capture and records intact",
         bound.read_bytes() == raw and all(p.read_bytes() == b for p, b in previous.items()))
    for p in obs.glob("*-census.json"):
        record = json.loads(p.read_text())
        _, strings = ev.record_rows(record, ev.load(obs / record["evidence"][0]), records_mod.classify)
        case("each retained record still resolves to its actual surface and strings",
             record["observations"][1]["strings"] == sorted(strings), p)
    deleted, kept = pack.prune(root)
    case("pruning respects an earlier reading until its binding is released", kept and not deleted and bound.exists())
    deleted, kept = pack.prune(root, repoint=True)
    case("a menu-only capture cannot release a cited track header, even with --repoint",
         kept and not deleted and bound.read_bytes() == raw and cited.is_file()
         and labels_path.read_bytes() == ledger)

    def redundant():
        size = load(HERE / "check-observation-size.py", "size_after_capture")
        with patch.object(size, "_attribute_problems", return_value=[]):
            return [message for message in size.problems(str(root), base=None)[0] if message.startswith("R2 ")]

    case("size guard accepts a predecessor needed by a missing surface", not redundant(), redundant())

    # Race prune and selection precisely between the raw link and its readback.
    blocked = []
    def interleave(src, dst):
        real_link(src, dst)
        if str(dst).endswith(".census.jsonl"):
            for action in (lambda: pack.prune(root, repoint=True), newest):
                try:
                    action()
                except (ValueError, OSError):
                    blocked.append(True)
            regen = load(REGEN_PY, "regeneration_during_filing")
            with patch.object(regen, "regenerate", side_effect=AssertionError("regenerated an uncommitted reading")):
                case("regeneration and preview both reject a capture before successful filing readback",
                     regen.run(["ko-KR", "--apply"], root) == regen.run(["ko-KR"], root) == 2)
            raise OSError("readback unavailable")

    with patch.object(os, "link", interleave):
        try:
            file([dict(first, title="interleaved"), second])
        except OSError as exc:
            case("final readback failed", str(exc) == "readback unavailable", exc)
    case("no reader or pruner uses an unfinished capture",
         len(blocked) == 2 and bound.is_file() and cited.is_file() and labels_path.read_bytes() == ledger)
    file([dict(first, title="complete replacement"), second])
    real_open = open
    def unavailable(path, *args, **kwargs):
        if Path(path) == cited:
            raise OSError("cannot read owner")
        return real_open(path, *args, **kwargs)
    with patch("builtins.open", unavailable):
        try:
            pack.prune(root, repoint=True)
            refused = False
        except OSError:
            refused = True
    case("an unreadable owner stops retirement before any deletion",
         refused and bound.is_file() and cited.is_file() and labels_path.read_bytes() == ledger)
    case("size guard still refuses a verifiably superseded capture", redundant())
    stale = json.loads(ledger)
    stale["labels"]["a"]["coverage_record_sha256"]["ko-KR"] = "0" * 64
    labels_path.write_text(json.dumps(stale))
    try:
        pack.prune(root, repoint=True)
        refused = False
    except ValueError:
        refused = True
    case("a damaged citation cannot be rebound even to identical rows", refused and cited.exists() and bound.exists())
    labels_path.write_bytes(ledger)
    deleted, kept = pack.prune(root, repoint=True)
    entry = json.loads(labels_path.read_text())["labels"]["a"]
    new_id = entry.get("coverage_records", {}).get("ko-KR")
    case("an identical reading keeps its coverage, repointed to the verified replacement",
         deleted and not kept and not bound.exists() and not cited.exists()
         and entry["coverage"]["ko-KR"] == "measured" and new_id and new_id != cited.stem
         and entry["coverage_record_sha256"]["ko-KR"] == labels.record_facts(new_id, str(obs))["sha256"])
    file([dict(first, title="third reading"), second])
    pack.prune(root, repoint=True)
    latest = list((obs / "evidence").glob("*.census.jsonl"))
    case("a third capture after pruning still sorts after the second",
         len(latest) == 1 and ev.load(latest[0])["census"][0]["title"] == "third reading", latest)


    save = dict(role="AXRadioButton", title="Package", path="AXWindow/AXRadioButton",
                step="save_as", surface="project.lifecycle")
    open_file = dict(role="AXButton", title="Import", path="AXWindow/AXButton",
                     step="import_midi_file", surface="project.lifecycle")

    def walked(rows):
        fixture.write_text(json.dumps(dict(census_doc(rows=rows), kind="navigation", menu_bar=[])))
        case("file panel reading", records_mod.main(fixture, root, True, day, KnownCanon) == 0)

    walked([save, open_file])
    owner = next(obs.glob("*-project-lifecycle-navigated-census.json"))
    panels = obs / json.loads(owner.read_bytes())["evidence"][0]
    initial_sha = labels.record_facts(owner.stem, str(obs))["sha256"]
    walked([save])
    deleted, kept = pack.prune(root, repoint=True)
    case("two openers sharing one surface cannot cover each other",
         panels.exists() and owner.exists() and kept and not redundant(), (deleted, kept, redundant()))
    ledger_doc = json.loads(labels_path.read_text())
    ledger_doc["labels"]["b"] = {"provenance": {"Import": dict(
        locale="ko-KR", record=owner.stem, observed="Import", role="AXButton",
        record_sha256=initial_sha)}}
    labels_path.write_text(json.dumps(ledger_doc))
    walked([save, dict(open_file, title="Import 1747")])
    deleted, kept = pack.prune(root, repoint=True)
    case("a changed quote still needs adjudication even when it contains the variant",
         kept and owner.exists() and panels.exists() and json.loads(labels_path.read_text()) == ledger_doc
         and not redundant(), (deleted, kept, redundant()))


def compare_readings():
    class KnownCanon(UnconfirmedCanon):
        @staticmethod
        def presence(_source, _locale, _text):
            return KnownCanon.SHIPS
    root = repo_with_swift()
    obs = root / "docs/observations"
    raw = root / "input.json"
    # The old JSON menu format omitted kind. Early JSONL navigations
    # had no step column, even for a surface with a single opener.
    legacy = repo_with_swift()
    folder = legacy / "docs/observations"
    raw_legacy = legacy / "input.json"
    menu = census_doc()
    raw_legacy.write_text(json.dumps(dict(menu, kind="navigation-free")))
    case("prepare legacy menu", records_mod.main(raw_legacy, legacy, True, "2026-09-05", KnownCanon) == 0)
    path = next(folder.glob("*-arrange-menus-census.json"))
    entry = json.loads(path.read_text())
    entry["schema"] = 2
    entry["evidence"][0] = entry["evidence"][0].removesuffix("l")
    path.write_text(json.dumps(entry))
    (folder / entry["evidence"][0]).write_text(json.dumps(menu))
    case("pinned legacy JSON keeps its menu values", records_mod.saved_strings(
        legacy, "ko-KR", DECLARED, "navigation-free", record_id=path.stem) == {"arrange.menus": {"편집"}})
    legacy_rows = [dict(role="AXWindow", surface="system.midi", title="Panel", path="AXWindow[Panel]")]
    raw_legacy.write_text(json.dumps(dict(census_doc(rows=legacy_rows), kind="navigation", menu_bar=[])))
    case("prepare legacy panel", records_mod.main(raw_legacy, legacy, True, "2026-11-18", KnownCanon) == 0)
    panel = next(folder.glob("*-system-midi-navigated-census.json"))
    setup = dict(id="control_surface_setup", surface="system.midi")
    def read_panel(steps):
        return records_mod.saved_strings(legacy, "ko-KR", DECLARED, "navigation", record_id=panel.stem, steps=steps)
    case("a legacy single opener has one comparison target",
         read_panel([setup]) == {("system.midi", "control_surface_setup"): {"Panel"}})
    for steps in ([dict(setup, id="other")], [setup, dict(setup, id="other")]):
        try:
            read_panel(steps)
        except ValueError:
            continue
        case("historical steps must remain unambiguous", False, steps)

    label = load(CENSUS_PY, "compare_probe")
    nav = load(OBS_TOOLS / "nav-census.py", "compare_nav")
    nav.REPO, nav.FIXTURE = str(root), str(root)
    label.REPO = str(root)
    fixture_labels = census._labels()
    fixture_labels.declared_logic = lambda _path: DECLARED
    fixture_labels.load_json = lambda: {}
    label._labels = lambda: fixture_labels
    lookup = nav._load
    nav._load = lambda name, path: (label if str(path).endswith("label-census.py") else label._labels()
                                    if str(path).endswith("locale_labels.py") else lookup(name, path))
    source = census_doc()
    source["host"]["process"] = "a" * 64
    source["kind"] = "navigation-free"
    source["census"][0]["identifier"] = "open:"
    source["census"][0]["role"] = "AXMenuItem"
    source["census"].append(dict(surface="arrange.window", path="AXWindow", role="AXWindow"))
    window = dict(role="AXWindow", subrole="AXDialog", title="Panel")
    rows = [dict(window, identifier="fixture", path="AXWindow[Panel]", surface="system.midi", step="fixture"),
            dict(role="AXButton", identifier="field", title="first", path="AXWindow[Panel]/AXButton",
                 surface="system.midi", step="fixture")]
    for doc in (source, dict(source, census=rows, kind="navigation", menu_bar=[])):
        raw.write_text(json.dumps(doc), encoding="utf-8")
        case("file comparison input", records_mod.main(raw, root, True, "2026-11-17", KnownCanon) == 0)
    replay = label._read_census(next((obs / "evidence").glob("*-navigation.census.jsonl")))
    case("a navigation replay needs its complete original filing, not a menu bar",
         label.filed_navigation(replay, "ko-KR", root, records_mod)[0] == "ko-KR")
    damaged = dict(replay, census=[rows[0], dict(rows[1], title="substituted")])
    case("a menu-free nav replay with a substituted reading is refused",
         label.filed_navigation(damaged, "ko-KR", root, records_mod)[0] is None)
    stored = {p: p.read_bytes() for p in obs.rglob("*") if p.is_file()}
    plan = {"steps": [dict(id="fixture", surface="system.midi", open=[{"identifier": "open:"}],
                            identity=dict(role="AXWindow", subrole="AXDialog", identifier="fixture",
                                          control=dict(role="AXButton", identifier="field")))]}
    args = types.SimpleNamespace(locale="ko-KR", compare=True, write=False, confirm=False, steps="", record=None)
    nav.compile_probe = lambda _: "fake"
    pressed = []
    label.capture = lambda: fresh
    def step(*_args, **_kwargs):
        pressed.append(os.environ.get("LPM_CENSUS_PROCESS"))
        return dict(opened=True, census=now, restored=True, project_untouched=True, appeared=[window],
                    closed_by=["AXCancelButton(AXWindow)"])
    nav.run_step = step
    import copy
    old = os.environ.get("LPM_CENSUS_PROCESS")
    try:
        for fault, expected in (("none", 0), ("changed", 1), ("build", 2), ("version", 2)):
            fresh, now = copy.deepcopy(source), copy.deepcopy(rows)
            fresh["host"]["process"] = "b" * 64
            if fault in ("build", "version"):
                fresh["host"][fault] = "different"
            if fault == "changed":
                fresh["census"][0]["title"] = now[1]["title"] = "different"
            pressed.clear()
            status = nav._drive(args, plan)
            case(f"navigation compares to the filed reading without another write ({fault})",
                 status == expected and pressed == (["b" * 64] if expected != 2 else []), (status, pressed))
            status = label.compare("ko-KR", DECLARED, label._labels(), dump=False)
            case(f"menu and window comparison checks release and strings ({fault})", status == expected, status)
        # Two recordings of the same surface on the same day. A successful
        # comparison against the second one must not certify the first.
        case("the first comparisons changed no files", stored == {
            p: p.read_bytes() for p in obs.rglob("*") if p.is_file()})
        fresh, now = copy.deepcopy(source), copy.deepcopy(rows)
        fresh["host"]["process"] = "b" * 64
        fresh["census"][0]["title"] = now[1]["title"] = "another reading"
        for doc in (fresh, dict(fresh, census=now, kind="navigation")):
            raw.write_text(json.dumps(doc), encoding="utf-8")
            case("file a different same-day record", records_mod.main(raw, root, True, "2026-11-17", KnownCanon) == 0)
        menus = sorted(obs.glob("*-arrange-menus*-census.json"))
        panels = sorted(obs.glob("*-system-midi*-navigated-census.json"))
        stored = {p: p.read_bytes() for p in obs.rglob("*") if p.is_file()}
        for path in menus + panels:
            command = json.loads(stored[path])["reverify"]["command"]
            case("the command names the exact saved record", command.endswith(" --record " + path.stem), command)
        pressed.clear()
        case("a legacy navigation command cannot silently select a later capture",
             nav._drive(args, plan) == 2 and not pressed)
        case("a legacy menu command refuses an ambiguous recheck",
             label.compare("ko-KR", DECLARED, label._labels(), dump=False) == 2)
        for index, status in enumerate((1, 0)):
            args.record = panels[index].stem
            case("the selected panel record decides the result", nav._drive(args, plan) == status, args.record)
            case("the selected menu record decides the result", label.compare(
                "ko-KR", DECLARED, label._labels(), dump=False, record=menus[index].stem) == status)
        for invalid in ("", "../" + menus[0].stem, "no-such-reading", panels[0].stem):
            case("one menu command cannot borrow another kind of reading", label.compare(
                "ko-KR", DECLARED, label._labels(), dump=False, record=invalid) == 2, invalid)
        for path in (panels[0], menus[0]):
            first = json.loads(stored[path])
            first["host"]["build"] = "other"
            path.write_text(json.dumps(first), encoding="utf-8")
            pressed.clear()
            if path in panels:
                args.record = path.stem
                status = nav._drive(args, plan)
            else:
                status = label.compare("ko-KR", DECLARED, label._labels(), dump=False, record=path.stem)
            case("a later matching build cannot stand in for this record", status == 2 and not pressed)
            path.write_bytes(stored[path])
        args.record = panels[1].stem
        plan["steps"].append(dict(plan["steps"][0], id="different", surface="system.other", open=[]))
        pressed.clear()
        case("no unrelated opener is needed to recheck a single panel",
             nav._drive(args, plan) == 0 and len(pressed) == 1)
        sibling = dict(plan["steps"][0], id="second-dialog")
        shared = {"steps": [plan["steps"][0], sibling]}
        pressed.clear()
        case("a different action sharing a surface is not part of the selected reading",
             nav._drive(args, shared) == 0 and len(pressed) == 1, pressed)
        pressed.clear()
        case("a removed opener cannot be replaced by a sibling",
             nav._drive(args, {"steps": [sibling]}) == 2 and not pressed, pressed)

        # Both dialogs have the same surface. Swapping their titles preserves the union.
        other = [dict(row, step=sibling["id"]) for row in now]
        other[1]["title"] = "other dialog"
        reports = [dict(id=s["id"], surface=s["surface"], plan=s, status="OPENED", rows=2)
                   for s in shared["steps"]]
        raw.write_text(json.dumps(dict(fresh, kind="navigation", census=now + other, steps=reports)))
        case("file two dialogs on one surface", records_mod.main(raw, root, True, "2026-11-18", KnownCanon) == 0)
        args.record = next(obs.glob("2026-11-18-*-system-midi-navigated-census.json")).stem
        stored = {p: p.read_bytes() for p in obs.rglob("*") if p.is_file()}
        changed = copy.deepcopy(shared)
        changed["steps"][1]["open"] = []
        pressed.clear()
        case("a changed action is refused before any dialog opens",
             nav._drive(args, changed) == 2 and not pressed, pressed)
        original = now
        for readings, expected in (([original, other], 0), ([other, original], 1)):
            order = iter(readings)
            def dialog(*a, **kw):
                nonlocal now
                now = next(order)
                return step(*a, **kw)
            nav.run_step = dialog
            status = nav._drive(args, shared)
            case("compare strings separately for each saved opener", status == expected, (status, expected))
    finally:
        if old is None:
            os.environ.pop("LPM_CENSUS_PROCESS", None)
        else:
            os.environ["LPM_CENSUS_PROCESS"] = old
    case("neither comparison changes the filed census", stored == {p: p.read_bytes() for p in obs.rglob("*") if p.is_file()})


def main():
    same_day_readings()
    compare_readings()
    # ---- the census is READ-ONLY: no path to Logic but the probe, and the probe only reads ---------
    tree = ast.parse(CENSUS_PY.read_text(encoding="utf-8"))
    tree.body = [n for n in tree.body if not (isinstance(n, ast.Expr) and isinstance(n.value, ast.Constant))]
    literals = [n.value for n in ast.walk(tree) if isinstance(n, ast.Constant) and isinstance(n.value, str)]
    forbidden = ("osascript", "System Events", "tell application", "defaults write", "AXPress", "open -a")

    def touches_logic(strings):
        return [s for s in strings if any(f.lower() in s.lower() for f in forbidden)]

    case("the census script has no osascript, System Events, defaults-write or press path",
         touches_logic(literals) == [], touches_logic(literals))
    case("MUTANT: the check does see an osascript call when one is added",
         touches_logic(literals + ["osascript -e 'tell application \"Logic Pro\" to quit'"]) != [])
    probe = PROBE.read_text(encoding="utf-8") + (OBS_TOOLS / "locale_probe_identity.swift").read_text(encoding="utf-8")
    writes = [w for w in ("AXUIElementPerformAction", "AXUIElementSetAttributeValue", "CGEventPost",
                          ".post(tap", "NSAppleScript", "Process()") if w in probe]
    case("the probe never presses, sets, posts an event or runs a process", writes == [], writes)

    # ---- what a read-only census can and cannot reach --------------------------------------------
    obs = Path(tempfile.mkdtemp())

    def record(rid, method):
        (obs / f"{rid}.json").write_text(json.dumps({"id": rid, "surface": "arrange.menus",
                                                      "method": method}), encoding="utf-8")

    record("2026-09-05-ko-KR-arrange-menus-census", "Read, never actuated. The menu bar was walked.")
    record("2026-09-15-setup-window", "The Setup window was opened through its menu and each route driven.")
    record("2026-09-16-quiet-reading", "Read the mixer's strip names from a saved snapshot.")
    doc = {"labels": {
        "SeenInCensus": {"provenance": {"x": {"record": "2026-09-05-ko-KR-arrange-menus-census"}}},
        "SeenAfterAnAction": {"coverage_records": {"ko-KR": "2026-09-15-setup-window"}},
        "SeenQuietly": {"coverage_records": {"ko-KR": "2026-09-16-quiet-reading"}},
        "savePanelWindowTitle": {},
        "arrangeWindowTitleSuffix": {},
        "outputPopupBusSubmenuTitle": {},
        "displayModePopupLabel": {},
        "sheetByRole": {"roles": ["AXSheet"]},
        "Gone": {"retired": {"reason": "Logic no longer ships it"}},
    }}
    got = census.reachability(doc, str(obs))
    klass = {n: v["class"] for n, v in got.items()}
    case("a label a navigation-free census sighted is read_only", klass["SeenInCensus"] == "read_only", klass)
    case("a label whose only record acted on Logic needs navigation, and says which record",
         klass["SeenAfterAnAction"] == "needs_navigation"
         and "2026-09-15-setup-window" in got["SeenAfterAnAction"]["reason"], got["SeenAfterAnAction"])
    case("a label whose record states no action stays a candidate for the census to decide",
         klass["SeenQuietly"] == "candidate", klass)
    case("a sheet/dialog/window title that nothing has sighted needs navigation, with the reason",
         klass["savePanelWindowTitle"] == "needs_navigation"
         and "write or a modal" in got["savePanelWindowTitle"]["reason"], got["savePanelWindowTitle"])
    case("a popup's inside needs it opened, but a popup button's own label is on the main window",
         (klass["outputPopupBusSubmenuTitle"], klass["displayModePopupLabel"])
         == ("needs_navigation", "candidate"), klass)
    case("the arrange window's own title is a main-window row, not a secondary window",
         klass["arrangeWindowTitleSuffix"] == "candidate", klass)
    case("a role that exists only inside something opened needs navigation",
         klass["sheetByRole"] == "needs_navigation", klass)
    case("a retired label is excused, with its reason", klass["Gone"] == "retired"
         and got["Gone"]["reason"] == "Logic no longer ships it")
    blind = mutant(CENSUS_PY, "hit = None if name.startswith(\"arrange\") else OPENED_BY_AN_ACTION.search(name)",
                   "hit = None", "label_census_mut_reach")
    case("MUTANT: without the name rule an unreachable label is offered to the census",
         blind.reachability(doc, str(obs))["savePanelWindowTitle"]["class"] == "candidate")

    real = labels.load_json()
    plan = census.plan(real, labels.OBS_DIR)
    names = [item["label"] for group in plan.values() for item in group]
    case("on the real ledger every label is in exactly one class",
         sorted(names) == sorted(real["labels"]) and len(names) == len(set(names)), len(names))
    case("and every label that needs navigation says why",
         all(item["reason"].strip() for item in plan["needs_navigation"]) and plan["needs_navigation"])

    # ---- filing: the record carries the Logic version and build, or nothing is filed --------------
    repo = repo_with_swift()
    rc = census.ingest("ko-KR", census_doc(), str(repo), True, date="2026-11-17", labels_mod=labels,
                       records_mod=records_mod)
    filed = sorted((repo / "docs/observations").glob("2026-11-17-ko-KR-*-census.json"))
    case("a census on a named release files records", rc == 0 and filed, (rc, filed))
    if filed:
        rec = json.loads(filed[0].read_text(encoding="utf-8"))
        case("each record names the Logic version and build the probe read",
             (rec["host"]["version"], rec["host"]["build"], rec["host"]["locale"]) == ("98.7", "65432", "ko-KR"),
             rec["host"])
        schema = load(HERE / "check-observation-records.py", "records_schema_under_test")
        schema.DIR = str(repo / "docs/observations")
        schema.SURFACES_DOC = str(HERE.parent / "docs/observations/SURFACES.md")
        problems = schema.check(str(filed[0]))
        case("and is in the existing observation-record format (the schema guard finds only the "
             "fixture's absent dependency files)",
             all("depends names" in p or "supersedes" in p or "does not exist" in p for p in problems),
             problems)
        case("and its evidence is the census it was filed from",
             rec["evidence"] and (repo / "docs/observations" / rec["evidence"][0]).exists(), rec["evidence"])
    for version, build in (("98.6", "65432"), ("98.7", "65431")):
        wrong = repo_with_swift()
        old = census_doc(version=version, build=build)
        rc = census.ingest("ko-KR", old, str(wrong), True, labels_mod=labels, records_mod=records_mod,
                           require_current=True)
        case(f"the campaign cannot re-file a different release ({version}, {build})",
             rc == 2 and not list((wrong / "docs/observations").glob("*.json")), rc)
    for version, build in (("?", "65432"), ("98.7", "?"), ("", "65432"), (None, None)):
        empty = repo_with_swift()
        rc = census.ingest("ko-KR", census_doc(version=version, build=build), str(empty), True,
                           date="2026-11-17", labels_mod=labels, records_mod=records_mod)
        case(f"a census that cannot name its Logic ({version!r}, {build!r}) is refused and files nothing",
             rc == 2 and not list((empty / "docs/observations").glob("*.json")), rc)
    nogate = mutant(RECORDS_PY, "    why = missing_release(host)\n    if why:", "    why = None\n    if why:",
                    "locale_campaign_records_mut_gate")
    nogate_census = mutant(CENSUS_PY, "    why = records_mod.missing_release(host)\n    if why:",
                           "    why = None\n    if why:", "label_census_mut_gate")
    empty = repo_with_swift()
    rc = nogate_census.ingest("ko-KR", census_doc(version="?", build="?"), str(empty), True,
                              date="2026-11-17", labels_mod=labels, records_mod=nogate)
    case("MUTANT: without the version gate a census of an unknown Logic is filed",
         rc == 0 and list((empty / "docs/observations").glob("*.json")), rc)

    live = census_doc()
    live["host"]["process"] = "a" * 64
    live["census"].append({"surface": "arrange.window", "role": "AXWindow", "path": "AXWindow"})
    census.check_capture(live, DECLARED)
    for bad in (dict(live, host=dict(live["host"], version="13.1")),
                dict(live, host=dict(live["host"], build="1")),
                dict(live, host=dict(live["host"], process="")), dict(live, census=live["census"][:1])):
        try:
            census.check_capture(bad, DECLARED)
            refused = False
        except RuntimeError:
            refused = True
        case("a live census must identify the release and read both surfaces", refused, bad)

    # the locale is proved, not assumed
    bar = {"es-ES": ["Apple", "Logic Pro", "Archivo", "Edición", "Pista", "Navegar", "Grabar", "Mezcla",
                     "Ver", "Ventana", "Ayuda"]}
    unknown = census_doc(locale="unknown", menu_bar=bar["es-ES"])
    ok, why = census.resolve_locale(unknown, "es-ES", labels)
    case("a Spanish menu bar proves es-ES when the probe cannot name it", ok == "es-ES", why)
    refused, why = census.resolve_locale(unknown, "pt-BR", labels)
    case("and does not prove pt-BR, whose corpus shares only some titles", refused is None, why)
    claimed = census_doc(locale="pt-BR", menu_bar=bar["es-ES"])
    case("replay cannot relabel a Spanish bar as Portuguese",
         census.resolve_locale(claimed, "pt-BR", labels)[0] is None)
    case("one title repeated three times is not three locale witnesses",
         census.resolve_locale(census_doc(locale="es-ES", menu_bar=["Edición"] * 3), "es-ES", labels)[0] is None)
    untouched = repo_with_swift()
    rc = census.ingest("pt-BR", claimed, str(untouched), True, labels_mod=labels, records_mod=records_mod)
    case("contradictory replay is refused before filing", rc == 2 and not list(
        (untouched / "docs/observations").glob("*-census.json")), rc)
    weak, why = census.resolve_locale(census_doc(locale="unknown", menu_bar=["Edit"]), "en-US", labels)
    case("a bar that matches too few titles proves nothing", weak is None, why)
    wrong, why = census.resolve_locale(census_doc(locale="ja-JP"), "ko-KR", labels)
    case("a Logic the probe reads as ja-JP is not accepted as ko-KR", wrong is None, why)
    loose = mutant(CENSUS_PY, "if leaders != [requested] or best < 3:", "if False:", "label_census_mut_locale")
    case("MUTANT: without the uniqueness rule a Portuguese request is accepted for a Spanish bar",
         loose.resolve_locale(unknown, "pt-BR", labels)[0] == "pt-BR")

    # ---- a census the committed canon cannot place leaves a runnable confirm behind ---------------
    problems = refusal_problems(records_mod)
    case("a refused census writes the unplaced strings and prints a confirm command that runs and "
         "hands confirm exactly those strings", problems == [], problems)
    # the real `confirm --stdin-json` reader takes exactly what write_unconfirmed writes
    canon_spec = importlib.util.spec_from_file_location("logic_canon_for_census_test", HERE / "logic_canon.py")
    canon_mod = importlib.util.module_from_spec(canon_spec)
    sys.modules[canon_spec.name] = canon_mod
    canon_spec.loader.exec_module(canon_mod)
    awkward = ["편집", "it's  two\tspaced ", "line one\nit's a \\ line two", 'say "hi"\r\nnext']
    listing = Path(tempfile.mkdtemp()) / "strings.jsonl"
    listing.write_text("".join(json.dumps(t, ensure_ascii=False) + "\n" for t in awkward) + "\n", encoding="utf-8")
    with open(listing, encoding="utf-8", newline="") as handle:
        read_back = canon_mod._json_lines(handle)
    case("confirm --stdin-json reads quotes, backslashes and line breaks back exactly",
         read_back == awkward, read_back)
    for n, (name, old, new) in enumerate((
            ("no strings file (the defect)",
             "        path, command = write_unconfirmed(repo, date, locale, [t for _rid, texts in refused for t in texts], kind)",
             "        path, command = unconfirmed_path(repo, date, locale, kind), "
             "\"python3 Scripts/logic_canon.py confirm --stdin < strings.txt\""),
            ("an empty strings file",
             "        handle.writelines(f\"{json.dumps(t, ensure_ascii=False)}\\n\" for t in sorted(set(texts)))",
             "        pass"),
            ("bash-only $'...' quoting for a multi-line string",
             "    command = \" \".join([\"python3\", shlex.quote(tool), \"confirm\", \"--stdin-json\", \"<\", shlex.quote(path)])",
             "    command = \" \".join([\"python3\", shlex.quote(tool), \"confirm\", \"--stdin-json\", "
             "*(\"$'\" + t.replace(\"\\\\\", \"\\\\\\\\\").replace(\"'\", \"\\\\'\").replace(\"\\n\", \"\\\\n\") + \"'\" for t in texts if \"\\n\" in t), "
             "\"<\", shlex.quote(path)])"),
    )):
        broken = mutant(RECORDS_PY, old, new, f"locale_campaign_records_mut_unconfirmed_{n}")
        case(f"MUTANT: with {name} the refusal test goes red", refusal_problems(broken) != [], name)

    # ---- the regenerate path ----------------------------------------------------------------------
    obs2 = Path(tempfile.mkdtemp())
    (obs2 / "evidence").mkdir()

    def rec(rid, host, evidence=True):
        d = {"id": rid, "host": host}
        if evidence:
            d["evidence"] = ["evidence/e.json"]
        (obs2 / f"{rid}.json").write_text(json.dumps(d), encoding="utf-8")

    rec("good", {"locale": "ko-KR", "version": "98.7", "build": "65432"})
    rec("old", {"locale": "ko-KR", "version": "12.3", "build": "6674"})
    rec("nover", {"locale": "ko-KR", "build": "65432"})
    rec("qmark", {"locale": "ko-KR", "version": "?", "build": "?"})
    rec("unbound", {"binding": "unknown", "reason": "history"})
    rec("other", {"locale": "ja-JP", "version": "98.7", "build": "65432"})
    rec("noev", {"locale": "ko-KR", "version": "98.7", "build": "65432"}, evidence=False)
    gate = lambda module, rid: module.gate_record(rid, "ko-KR", DECLARED, str(obs2))
    case("a record on the declared release is accepted", gate(regen, "good")[1] is None)
    for rid, what in (("old", "another release"), ("nover", "no version"), ("qmark", "an unreadable version"),
                      ("unbound", "an explicit unknown binding"), ("other", "another locale"),
                      ("noev", "no evidence census"), ("missing", "no file")):
        record, why = gate(regen, rid)
        case(f"a record with {what} is refused", record is None and why, why)
    for old, name in (('if str(host.get(axis) or "").strip() in ("", "?", "unknown"):', "version"),
                      ('if (host["version"], host["build"]) != (declared["version"], declared["build"]):',
                       "release")):
        weak_gate = mutant(REGEN_PY, old, "if False:", f"locale_regenerate_mut_{name}")
        bad = {"version": "nover", "release": "old"}[name]
        try:
            verdict = weak_gate.gate_record(bad, "ko-KR", DECLARED, str(obs2))[1]
        except KeyError:
            verdict = None          # the rule that named the missing axis is the only thing that did
        case(f"MUTANT: without the {name} check, {bad!r} is not refused for it",
             verdict is None or f"no Logic {name}" not in verdict, verdict)
    case("discovery offers only the records on the declared release",
         regen.discover("ko-KR", DECLARED, str(obs2)) == [], regen.discover("ko-KR", DECLARED, str(obs2)))
    (obs2 / "2026-11-17-ko-KR-arrange-menus-census.json").write_text(json.dumps({
        "id": "x", "host": {"locale": "ko-KR", "version": "98.7", "build": "65432"},
        "evidence": ["evidence/e.json"]}), encoding="utf-8")
    (obs2 / "2026-09-05-ko-KR-arrange-menus-census.json").write_text(json.dumps({
        "id": "y", "host": {"locale": "ko-KR", "version": "12.3", "build": "6674"},
        "evidence": ["evidence/e.json"]}), encoding="utf-8")
    case("discovery skips a census taken on another release",
         regen.discover("ko-KR", DECLARED, str(obs2)) == ["2026-11-17-ko-KR-arrange-menus-census"],
         regen.discover("ko-KR", DECLARED, str(obs2)))

    # a label that changed shows as a diff, and is not written without being named
    old_block = {"locale": "ko-KR", "observed": "열기", "logic_version": "12.3", "logic_build": "6674",
                 "record": "r"}
    gone_block = dict(old_block, observed="없어짐")
    labs = {
        "Same": {"canonical": "Open", "variants": ["열기"], "match": "exact",
                 "provenance": {"열기": old_block}, "coverage": {"ko-KR": "measured"}},
        "Moved": {"canonical": "Save", "variants": ["저장"], "match": "exact",
                  "provenance": {"저장": dict(old_block, observed="저장")}, "coverage": {"ko-KR": "measured"}},
        "Dropped": {"canonical": "Gone", "variants": ["없어짐"], "match": "exact",
                    "provenance": {"없어짐": gone_block}, "coverage": {"ko-KR": "measured"}},
        "First": {"canonical": "Close", "variants": ["닫기"], "match": "exact", "coverage": {"ko-KR": "derived"}},
        "Already": {"canonical": "Undo", "variants": ["실행 취소"], "match": "exact",
                    "provenance": {"실행 취소": dict(old_block, observed="실행 취소", logic_version="98.7",
                                                  logic_build="65432")}, "coverage": {"ko-KR": "measured"}},
        "Tmpl": {"canonical": "Undo %@", "variants": ["%@ 실행 취소"], "match": "template",
                 "coverage": {"ko-KR": "derived"}},
    }
    hits = {"Same": [{"string": "열기", "observed": "열기"}],
            "Moved": [{"string": "저장", "observed": "저장…"}],
            "First": [{"string": "닫기", "observed": "닫기"}],
            "Already": [{"string": "실행 취소", "observed": "실행 취소"}],
            "Tmpl": [{"string": "%@ 실행 취소", "observed": "무제 실행 취소"}]}
    result = regen.plan_changes(labs, "ko-KR", hits, DECLARED)
    got_ = {k: sorted(i["label"] for i in v) for k, v in result.items()}
    case("an unchanged reading is CONFIRMED, moved to the new record", got_["confirmed"] == ["Same"], got_)
    case("a reading whose quoted text changed is CHANGED, with both texts",
         got_["changed"] == ["Moved"] and result["changed"][0]["was"] == "저장"
         and result["changed"][0]["now"] == "저장…", result["changed"])
    case("a variant read before and not found now is UNCONFIRMED, never overwritten or dropped",
         got_["unconfirmed"] == ["Dropped"], got_)
    case("a first reading is NEW", got_["new"] == ["First"], got_)
    case("a reading already on the declared release is left alone", got_["already_current"] == ["Already"])
    case("a template reading is reported and never written", got_["template"] == ["Tmpl"], got_)
    todo, held = regen.writable(hits, result, accept_changed=[])
    case("the CHANGED reading is held back and the rest is written",
         "Moved" not in todo and "Same" in todo and "First" in todo and "Tmpl" not in todo
         and [h["label"] for h in held] == ["Moved"], (sorted(todo), held))
    todo, held = regen.writable(hits, result, accept_changed=["Moved"])
    case("naming the label takes it", "Moved" in todo and held == [])
    permissive = mutant(REGEN_PY, 'held_back = [i for i in plan["changed"] if i["label"] not in set(accept_changed)]',
                        "held_back = []", "locale_regenerate_mut_held")
    todo_m, _ = permissive.writable(hits, result, accept_changed=[])
    case("MUTANT: without the hold-back a changed label is silently overwritten", "Moved" in todo_m)
    diff = regen.render_diff(result, {"First": {"base": "Close", "target": "닫기", "scoped": True}},
                             "ko-KR", DECLARED)
    case("the diff shows old and new text and the aligned candidate",
         "- '저장'" in diff and "+ '저장…'" in diff and "? Dropped" in diff and "+ First" in diff, diff)

    # Swift: only an accepted variant is appended, in the file's own layout
    swift_text = ('enum AXLocalePolicy {\n    static let openItem = LabelSet(\n        canonical: "Open",\n'
                  '        variants: [\n            "열기",\n            "開く"\n        ],\n'
                  '        rationale: "r"\n    )\n    static let one = LabelSet(canonical: "A", '
                  'variants: ["a"], rationale: "r")\n}\n')
    out = regen.add_variant(swift_text, "openItem", 'Öffnen "x"')
    tmp = Path(tempfile.mkdtemp()) / "AXLocalePolicy.swift"
    tmp.write_text(out, encoding="utf-8")
    parsed = labels.from_swift(str(tmp))
    case("the accepted variant is appended and the policy still parses",
         parsed["openItem"]["variants"] == ["열기", "開く", 'Öffnen "x"'] and parsed["one"]["variants"] == ["a"],
         parsed["openItem"]["variants"])
    inline = regen.add_variant(swift_text, "one", "b")
    tmp.write_text(inline, encoding="utf-8")
    case("an inline variants array is extended in place", labels.from_swift(str(tmp))["one"]["variants"] == ["a", "b"])
    for label, variant in (("openItem", "열기"), ("nothing", "x")):
        try:
            regen.add_variant(swift_text, label, variant)
            refused_ = False
        except ValueError:
            refused_ = True
        case(f"add_variant refuses {label!r}/{variant!r}", refused_)

    if failures:
        for line in failures:
            print(f"FAIL {line}")
        return 1
    print(f"{ran[0]} case(s) pass: the census names its Logic or files nothing, and a changed label is "
          f"a diff, not an overwrite")
    return 0


if __name__ == "__main__":
    sys.exit(main())
