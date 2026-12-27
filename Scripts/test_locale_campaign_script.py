#!/usr/bin/env python3
"""Pin the unattended campaign: its order, every refusal, and the RESULT line it ends on.

`Scripts/observations/locale-campaign.sh <locale>` is the one command per locale. Logic is not driven here:
`LPM_CAMPAIGN_PLAN` replaces a step's command with a stub that appends its name to a log, so what is pinned
is the engine's own behaviour -- which steps run in which order, that the first failure stops the run,
that nothing is committed before the checks pass or pushed before the preflight passes, that a lock held
by a live run is a HOLD that touches nothing, and that the LAST LINE is `RESULT: PASS|HOLD|FAIL {json}`.

Every guard is shown with a MUTANT: the engine's source with the line that enforces it neutralised, run
through the same scenario, which must then go wrong. A replacement that does not match exactly once fails
the suite.
"""
import importlib.util
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path
from unittest.mock import patch

# A shell startup file or inherited function could override the UI stubs below.
for key, value in list(os.environ.items()):
    if key in ("BASH_ENV", "ENV") or key.startswith("BASH_FUNC_") or value.startswith("() {"):
        del os.environ[key]

HERE = Path(__file__).resolve().parent
OBS = HERE / "observations"
ENGINE = OBS / "locale_campaign.py"
WRAPPER = OBS / "locale-campaign.sh"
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
    source = ENGINE.read_text(encoding="utf-8")
    if source.count(old) != 1:
        raise SystemExit(f"mutant {name}: {old[:70]!r} occurs {source.count(old)} time(s), not once")
    return load(ENGINE, name, source.replace(old, new))


engine = load(ENGINE, "campaign_engine")
STEPS = ("switch", "census", "prune", "canon", "rebind", "regenerate", "reclassify", "ratchet", "checks", "commit", "preflight", "lfs", "push")


def fixture(fail_at=None, holds=None, dirty=False):
    """A throwaway git repo plus a plan whose every step is a stub that logs its name."""
    root = Path(tempfile.mkdtemp())
    subprocess.run(["git", "init", "-q"], cwd=root, check=True)
    (root / "docs/locale").mkdir(parents=True)
    (root / "docs/locale/holds.json").write_text(
        json.dumps({"schema": 1, "holds": {"ko-KR": holds or {}}}), encoding="utf-8")
    release = {"version": "98.7", "build": "65432"}
    cells = dict(current=48, superseded=0, unknown_version=0, unverified=0, derived=194, unmeasured=0,
                 retired=1, not_measured_on_current=194)
    (root / "docs/locale/ui-labels.json").write_text(
        json.dumps({"logic": dict(release, app="Logic Pro"), "canon_logic": release, "currency": {"ko-KR": cells}, "labels": {}}),
        encoding="utf-8")
    subprocess.run(["git", "add", "-A"], cwd=root, check=True)
    subprocess.run(["git", "-c", "user.email=t@t", "-c", "user.name=t", "commit", "-q", "-m", "x"], cwd=root, check=True)
    if dirty:
        (root / "stray.txt").write_text("somebody else's work", encoding="utf-8")
    # Outside the repository: a campaign refuses a dirty tree, and the stubs' own files are not work.
    scratch = Path(tempfile.mkdtemp())
    log = scratch / "steps.log"
    plan = {}
    for step in STEPS:
        plan[step] = f"echo {step} >> {log}" + (" && false" if step == fail_at else "")
    digest = engine.locale_holds.decision_digest(holds or {}, "ko-KR", release, {"records": {}, "evidence": {}})
    plan["regenerate"] += f" && echo 'wrote 0 provenance block(s) and 0 coverage citation(s)' && echo HOLDS_SHA256={digest}"
    # The real precheck shells out to macOS's pgrep; procps pgrep on Linux prints an error for a name over
    # 15 characters, which the precheck reads as a live dialog source. The fixture must not depend on the
    # host OS, so it stubs the step (the dedicated pre-check cases below put it back, behind a fake pgrep).
    plan["precheck"] = "true"
    plan["atlas"] = """echo '{"outcome":"diffed","remeasure":{}}'"""
    (scratch / "plan.json").write_text(json.dumps(plan), encoding="utf-8")
    return root, log, plan


def saved_census(root, log):
    path = log.parent / "saved file.json"
    host = dict(app="Logic Pro", version="98.7", build="65432", locale="ko-KR", process="vnode-v1:" + "a" * 64)
    rows = [dict(surface="arrange.menus", role="AXMenuItem", title="A",
                 path="AXMenuBar/AXMenuBarItem[Fixture]/AXMenu/AXMenuItem[A]"),
            dict(surface="arrange.window", role="AXWindow", path="AXWindow", identifier="project")]
    doc = dict(host=host, kind="navigation-free", menu_bar=[], census=rows)
    engine.census_evidence.retain_live_menu(root, doc)
    path.write_text(json.dumps(doc), encoding="utf-8")
    return str(path)


def run(module, root, plan, **kwargs):
    lines = []
    campaign = module.Campaign("ko-KR", repo=str(root), plan=plan, out=lines.append, **kwargs)
    result = campaign.run()
    return result, campaign.facts, lines, module.result_line(result, campaign.facts)


def logged(log):
    return log.read_text(encoding="utf-8").split() if log.exists() else []


def env_lock():
    os.environ["LPM_LIVE_LOCK"] = str(Path(tempfile.mkdtemp()) / "lock")
    live = load(OBS / "live_lock.py", "campaign_live_lock")
    return live


# A precheck or lock can take time. Another writer can still be using the checkout.
for stage, status, refusal in (("precheck", "false", "precheck"), ("precheck", "true", "clean"),
                               ("lock", "false", "lock"), ("lock", "true", "clean"),
                               ("switch", "false", "switch"), ("switch", "true", "clean")):
    root, log, plan = fixture()
    plan["lock"] = "true"
    plan[stage] = ("echo concurrent >> docs/locale/ui-labels.json && echo other > docs/new.txt && " + status)
    result, facts, _lines, _last = run(engine, root, plan)
    owned = root / "docs/new.txt"
    case(f"preserve concurrent tracked and untracked edits at {stage} ({status})",
         result == "FAIL" and facts.get("failed_step") == refusal and "census" not in logged(log)
         and (root / "docs/locale/ui-labels.json").read_text().endswith("concurrent\n")
         and owned.is_file() and owned.read_text() == "other\n" and "restored" not in facts, facts)

# Interleave two real read/modify/write operations at the first writer's snapshot.
# The child announces when it either sees the writer lock or completes its update.
def concurrent_ledger_writers():
    root, _log, _plan = fixture()
    ledger = load(OBS / "locale_holds.py", "concurrent_ledger")
    read = ledger.load
    processes = []
    child = """
import fcntl, sys
sys.path.insert(0, sys.argv[1])
import locale_holds
probe = fcntl.flock
def observe(fd, operation):
    if operation == fcntl.LOCK_EX:
        try:
            return probe(fd, operation | fcntl.LOCK_NB)
        except BlockingIOError:
            print("waiting", flush=True)
    return probe(fd, operation)
fcntl.flock = observe
locale_holds.record(sys.argv[2], 'ja-JP', {'changed': {'label': 'B'}}, {'second': {}})
print('saved', flush=True)
"""

    def overlap(repo):
        snapshot = read(repo)
        ledger.load = read
        proc = subprocess.Popen([sys.executable, "-B", "-I", "-c", child, str(OBS), str(root)],
                                stdout=subprocess.PIPE, text=True)
        processes.append(proc)
        import select
        if not select.select([proc.stdout], [], [], 10)[0] or proc.stdout.readline().strip() not in ("waiting", "saved"):
            raise RuntimeError("second writer did not reach the ledger")
        return snapshot

    ledger.load = overlap
    try:
        ledger.record(root, "de-DE", {"changed": {"label": "A"}}, {"first": {}})
    finally:
        for proc in processes:
            proc.communicate(timeout=10)
            if proc.returncode:
                raise RuntimeError("second ledger writer failed")
    result = read(root)
    case("overlapping locale writes preserve both holds and role decisions",
         result["holds"].get("de-DE") == {"changed": {"label": "A"}}
         and result["holds"].get("ja-JP") == {"changed": {"label": "B"}}
         and set(result["roles"]) == {"first", "second"}, result)
    ledger.record(root, "de-DE", {})
    case("an explicit empty decision is distinct from an absent locale",
         read(root)["holds"].get("de-DE") == {} and "ja-JP" in read(root)["holds"])


concurrent_ledger_writers()
root, log, plan = fixture()
plan["checks"] += """ && echo '{"schema":1,"holds":{"ja-JP":{}}}' > docs/locale/holds.json"""
plan["lock"] = "true"
result, facts, _, _ = run(engine, root, plan)
case("a missing decision cannot authorize a commit or push",
     result == "FAIL" and facts.get("failed_step") == "report" and "commit" not in logged(log), facts)

for after in ({}, {"changed": {"b": {}}}, {"changed": {"a": {"reason": "other"}}}):
    root, log, plan = fixture(holds={"changed": {"a": {}}})
    plan["lock"] = "true"
    rewritten = json.dumps({"schema": 1, "holds": {"ko-KR": after}})
    plan["checks"] += f" && printf '%s' '{rewritten}' > docs/locale/holds.json"
    result, facts, _, _ = run(engine, root, plan)
    case("a changed hold decision cannot authorize a commit even with the same count",
         result == "FAIL" and facts.get("failed_step") == "report" and "commit" not in logged(log), facts)


def bound_decision():
    root, _, plan = fixture()
    job = engine.Campaign("ko-KR", repo=str(root), plan=plan)
    logic = {"version": "98.7", "build": "65432"}
    host = dict(logic, locale="ko-KR", process="a" * 64)
    folder = root / "docs/observations"
    (folder / "evidence").mkdir(parents=True)
    source = dict(kind="navigation-free", host=host, menu_bar=[], census=[{"surface": "arrange.menus", "path": "AXMenuBar/AXMenuItem[A]",
                                                                             "role": "AXMenuItem", "title": "A"}])
    raw = folder / "evidence/2026-11-17-ko-KR-navigation-free.census.jsonl"
    raw.write_text(engine.census_evidence.dumps(source), encoding="utf-8")
    filed = folder / "2026-11-17-ko-KR-arrange-menus-census.json"
    records = load(OBS / "locale_campaign_records.py", "campaign_decision_records")
    record = dict(id=filed.stem, date="2026-11-17", host=host, schema=3,
                  surface="arrange.menus", evidence=["evidence/" + raw.name],
                  observations=records.observations("arrange.menus", source["census"]))
    filed.write_text(json.dumps(record), encoding="utf-8")
    holds = engine.locale_holds
    inputs = holds.input_identity("ko-KR", logic, {"arrange.menus": record}, [(raw, source)])

    for mismatched in (dict(source, host=dict(host, process="b" * 64)),
                       dict(source, census=[dict(source["census"][0], title="B")]),
                       dict(source, census=source["census"] + [dict(surface="arrange.window", role="AXButton",
                                                                     path="AXWindow/AXButton", help="Track header")])):
        try:
            holds.input_identity("ko-KR", logic, {"arrange.menus": record}, [(raw, mismatched)])
            refused = False
        except ValueError:
            refused = True
        case("a wholly new decision cannot sign mismatched record and capture", refused, mismatched)

    def accepted(locale="ko-KR", release=logic, expected=inputs):
        line = "HOLDS_SHA256=" + holds.decision_digest({}, locale, release, expected)
        try:
            job.gather(None, line)
            return True
        except engine.Refusal:
            return False

    case("an exact receipt survives an independent reread", accepted())
    case("an empty ledger cannot reuse a decision from another locale", not accepted(locale="ja-JP"))
    for key in ("version", "build"):
        case(f"an empty decision cannot cross the {key} boundary", not accepted(release={**logic, key: "99"}))
    raw.write_text(engine.census_evidence.dumps(dict(source, host=dict(host, process="b" * 64))), encoding="utf-8")
    case("identical rows from a different launch do not match the receipt", not accepted())
    source["census"][0]["title"] = "B"
    raw.write_text(engine.census_evidence.dumps(source), encoding="utf-8")
    case("even an uncited row changed within the same launch invalidates the receipt", not accepted())
    source["census"][0]["title"] = "A"
    raw.write_text(engine.census_evidence.dumps(source), encoding="utf-8")
    filed.write_text(json.dumps(dict(record, method="changed")), encoding="utf-8")
    case("an altered record for the same capture invalidates the receipt", not accepted())


bound_decision()


def publication_readback():
    # All pushes are to disposable local bare repositories. The LFS sender is a fake.
    for fault in ("none", "advanced", "no_ref", "wrong_ref", "unreadable"):
        root, log, plan = fixture()
        plan["lock"] = "true"
        plan["commit"] = "git -c user.name=Test -c user.email=test@example.invalid commit -qm checked --allow-empty"
        del plan["lfs"], plan["push"]
        subprocess.run(["git", "branch", "-m", "measurement/strings"], cwd=root, check=True)
        origin = log.parent / "origin.git"
        subprocess.run(["git", "init", "--bare", "-q", str(origin)], check=True)
        subprocess.run(["git", "remote", "add", "origin", str(origin)], cwd=root, check=True)
        # Use a real, locally served LFS pointer, even when the transport
        # command itself is replaced to exercise a post-check race.
        raw = root / "docs/observations/evidence/reading.census.jsonl"
        raw.parent.mkdir(parents=True)
        raw.write_bytes(b"observed\n")
        (root / ".gitattributes").write_text("*.census.jsonl filter=lfs diff=lfs merge=lfs -text\n")
        for args in (["lfs", "install", "--local", "--skip-repo"], ["add", "-A"],
                     ["-c", "user.name=Test", "-c", "user.email=t@example.invalid", "commit", "-qm", "seed"],
                     ["lfs", "push", "origin", "HEAD"]):
            subprocess.run(["git", *args], cwd=root, capture_output=True, check=True)
        public = load(ENGINE, "local_publication")
        shell = public.sh
        uploads = []

        def transport(command, repo, *args, **kwargs):
            if command.startswith("git lfs push"):
                uploads.append(command)
                if fault == "advanced":
                    subprocess.run(["git", "-c", "user.name=Test", "-c", "user.email=test@example.invalid",
                                    "commit", "--allow-empty", "-qm", "not checked"], cwd=root, check=True)
                return 0, ""
            if command.startswith("git push") and fault == "no_ref":
                return 0, ""
            if command.startswith("git ls-remote"):
                if fault == "unreadable":
                    return 128, ""
                if fault == "wrong_ref":
                    return 0, "0" * 40 + "\t" + command.split()[-1] + "\n"
            return shell(command, repo, *args, **kwargs)

        public.sh = transport
        status, facts, _, _ = run(public, root, plan)
        remote = subprocess.check_output(["git", "--git-dir", str(origin), "for-each-ref",
                                          "--format=%(objectname)", "refs/heads"], text=True).strip()
        case(f"the verified commit alone may be published ({fault})",
             uploads == ["git lfs push origin " + facts["commit"]]
             and remote == ("" if fault in ("advanced", "no_ref") else facts["commit"])
             and (status, facts["pushed"]) == (("PASS", True) if fault == "none" else ("FAIL", False)),
             (facts, remote, uploads))


publication_readback()


def remote_census_bytes():
    """The remote ref and local LFS cache are both correct, even for a broken transfer."""
    with tempfile.TemporaryDirectory() as tmp:
        root = Path(tmp) / "source"
        origin = Path(tmp) / "remote.git"
        subprocess.run(["git", "init", "-q", str(root)], check=True)
        subprocess.run(["git", "init", "-q", "--bare", str(origin)], check=True)

        def git(*args):
            return subprocess.check_output(["git", *args], cwd=root, text=True).strip()

        git("lfs", "install", "--local", "--skip-repo")
        git("remote", "add", "origin", "../remote.git")
        raw = root / "docs/observations/evidence/reading.census.jsonl"
        raw.parent.mkdir(parents=True)
        raw.write_bytes(b"a reading\n")
        (root / ".gitattributes").write_text("*.census.jsonl filter=lfs diff=lfs merge=lfs -text\n")
        git("add", "-A")
        git("-c", "user.name=Test", "-c", "user.email=test@example.invalid", "commit", "-qm", "reading")
        commit, ref = git("rev-parse", "HEAD"), git("symbolic-ref", "HEAD")
        oid = git("show", "HEAD:docs/observations/evidence/reading.census.jsonl").split("sha256:")[1].split()[0]
        git("-C", str(origin), "fetch", "-q", str(root), commit + ":" + ref)
        # The reference exists and the publisher's local object is good.
        # A partial ls-files inventory cannot prove origin has the bytes.
        run_git = engine.subprocess.run
        for listing in (None, [], [dict(oid="a"*64, name="ignored", size=1, oid_type="sha256")]):
            def drop_pointer(argv, *args, **kwargs):
                if "ls-files" in argv and "lfs" in argv:
                    return subprocess.CompletedProcess(argv, 0, json.dumps({"files": listing}), "")
                return run_git(argv, *args, **kwargs)

            engine.subprocess.run = drop_pointer
            try:
                engine.verify_remote_evidence(root, commit)
                refused = False
            except ValueError:
                refused = True
            finally:
                engine.subprocess.run = run_git
            case("empty or substituted LFS inventory cannot hide an absent remote object", refused, listing)
        for fault in ("missing", "good", "changed", "truncated"):
            if fault == "good":
                git("lfs", "push", "--object-id", "origin", oid)
            if fault in ("changed", "truncated"):
                obj = origin / "lfs/objects" / oid[:2] / oid[2:4] / oid
                alternate = obj.with_suffix(".bad")
                alternate.write_bytes(b"a mistake\n" if fault == "changed" else b"a\n")
                alternate.replace(obj)
            # Pretend LFS reported a successful upload. No missing-byte case
            # may use the complete object already present in the source cache.
            writer = engine.Campaign("ko-KR", repo=str(root), plan={"lfs": None}, out=lambda _: None)
            try:
                writer.publish(commit, ref)
                accepted = writer.facts["pushed"]
            except engine.Refusal as exc:
                accepted = False
                case("remote object failure is reported at the LFS step", exc.step == "lfs", exc.step)
            case(f"remote census bytes are independently readable ({fault})",
                 accepted == (fault == "good") and git("ls-remote", "origin", ref).split()[0] == commit
                 and raw.read_bytes() == b"a reading\n", (fault, accepted))


remote_census_bytes()

# ---- the happy path ---------------------------------------------------------------------------------
root, log, plan = fixture()
live = env_lock()
engine = load(ENGINE, "campaign_engine")
result, facts, lines, last = run(engine, root, plan)
case("a clean run is PASS", result == "PASS", (result, facts))
case("every step runs, in the documented order", logged(log) == list(STEPS), logged(log))
case("the RESULT line is `RESULT: PASS {json}` on one line",
     re.fullmatch(r"RESULT: PASS \{.*\}", last) and "\n" not in last, last)
payload = json.loads(last.split(" ", 2)[2])
case("the JSON names the locale, the result, the commit flag and the cells",
     payload["locale"] == "ko-KR" and payload["result"] == "PASS" and payload["pushed"] is True
     and payload["cells"]["current"] == 48, payload)
case("the lock is released after a run", live.holder() is None, live.holder())
case("a result identifies the measured Logic, the scope and the full commit",
     payload.get("logic") == {"version": "98.7", "build": "65432"} and payload.get("mode") == "substituted"
     and re.fullmatch(r"[a-f0-9]{40}", payload["commit"]), payload)

# The same structured output checked by the locale guards is what the campaign must publish.
for label, corrupt in (
    ("missing projection", "rm docs/locale/ui-labels.json"),
    ("truncated holds", "echo '{' > docs/locale/holds.json"),
    ("missing holds", "rm docs/locale/holds.json"),
    ("invalid hold section", """echo '{"schema":1,"holds":{"ko-KR":[]}}' > docs/locale/holds.json"""),
    ("missing locale", """sed 's/ko-KR/ja-JP/'"""),
    ("boolean count", """sed 's/"current": 48/"current": true/'"""),
    ("bad count total", """sed 's/"derived": 194/"derived": 193/'"""),
    ("canon on another build", """sed 's/65432/65433/'"""),
):
    root, log, plan = fixture()
    if corrupt.startswith("sed "):
        corrupt += " docs/locale/ui-labels.json > projected && mv projected docs/locale/ui-labels.json"
    plan["checks"] += " && " + corrupt
    result, facts, _l, _last = run(engine, root, plan)
    case(f"{label} cannot become a PASS or a commit",
         result == "FAIL" and facts.get("failed_step") == "report" and "commit" not in logged(log), facts)

root, log, plan = fixture()
plan["ratchet"] += """ && sed 's/"current": 48/"current": 0/' docs/locale/ui-labels.json > projected && mv projected docs/locale/ui-labels.json"""
result, facts, _l, _last = run(engine, root, plan)
case("a valid census without a current policy cell preserves its evidence as HOLD",
     result == "HOLD" and facts["cells"]["current"] == 0 and facts["pushed"], facts)

root, log, plan = fixture()
plan["regenerate"] = f"echo regenerate >> {log} && echo 'wrote 1 provenance block(s) and 0 coverage citation(s)'"
result, facts, _l, _last = run(engine, root, plan)
case("regeneration still changing the ledger on its last pass stops before commit",
     result == "FAIL" and facts.get("failed_step") == "regenerate" and "commit" not in logged(log), facts)

root, log, plan = fixture()
plan["navigate"] = f"echo navigate >> {log}"
result, facts, _l, _last = run(engine, root, plan, evidence="saved.json", navigate=True)
case("replaying evidence cannot navigate without a live lock",
     result == "FAIL" and not logged(log), (facts, logged(log)))

# ---- #1921: a drifted selector names the operations to re-measure ----------------------------------
DRIFTED = ("""echo '{"outcome":"diffed","remeasure":{"mixer.set_volume":["trackHeaderVolumeFader=missing"],"""
           """"transport.play":["controlBar=unmeasured"]}}'; exit 1""")
root, log, plan = fixture()
result, facts, _l, _last = run(engine, root, plan)
case("a clean atlas diff names nothing", result == "PASS" and facts.get("remeasure") == [], facts)
root, log, plan = fixture()
plan["atlas"] = DRIFTED
result, facts, lines, last = run(engine, root, plan)
payload = json.loads(last.split(" ", 2)[2])
case("a drifted selector is a HOLD naming its operations in the RESULT JSON",
     result == "HOLD" and payload.get("remeasure") == ["mixer.set_volume", "transport.play"]
     and "mixer.set_volume" in payload.get("reason", ""), payload)
case("each operation to re-measure is printed above the RESULT line",
     "REMEASURE mixer.set_volume  (trackHeaderVolumeFader=missing)" in lines
     and "REMEASURE transport.play  (controlBar=unmeasured)" in lines, lines)
for old, new, name in (("            self.atlas()\n", "", "campaign_no_atlas"),
                       ('        if self.facts.get("remeasure"):\n', "        if False:\n", "campaign_atlas_no_hold")):
    root, log, plan = fixture()
    plan["atlas"] = DRIFTED
    result, facts, _l, _last = run(mutated(old, new, name), root, plan)
    case(f"MUTANT {name}: drifted operations go unreported as PASS", result == "PASS", (result, facts))

for label, output in (("no baselines", """echo '{"outcome":"no_baselines","reason":"nothing captured"}'; exit 1"""),
                      ("unreadable probe", "echo garbage")):
    root, log, plan = fixture()
    plan["atlas"] = output
    result, facts, _l, _last = run(engine, root, plan)
    case(f"an atlas diff that could not run ({label}) is a HOLD naming why, not a PASS",
         result == "HOLD" and "atlas diff did not run" in facts.get("reason", ""), (result, facts))


def atlas_inputs(locale, binary=True, fixtures=()):
    repo = Path(tempfile.mkdtemp())
    if binary:
        (repo / ".build/release").mkdir(parents=True)
        (repo / ".build/release/LogicProMCP").write_text("#!/bin/sh\n")
        (repo / ".build/release/LogicProMCP").chmod(0o755)
    (repo / "Tests/Fixtures/AX").mkdir(parents=True)
    for name in fixtures:
        (repo / "Tests/Fixtures/AX" / name).write_text(json.dumps(
            dict(locale="ko", logicVersion="13.0", root=dict(role="AXGroup"), scope=name)))
    os.environ.pop("LOGIC_MCP_ATLAS_BASELINES", None)
    campaign = engine.Campaign(locale, repo=str(repo), plan={}, out=lambda _l: None)
    campaigns.append(campaign)
    campaign.repo = tempfile.mkdtemp()
    return campaign.atlas_inputs()


campaigns = []
_b, _d, missing = atlas_inputs("ko-KR", binary=False)
case("a missing probe binary names its path", missing and ".build/release/LogicProMCP" in missing, missing)
_b, _d, missing = atlas_inputs("ja-JP", fixtures=("logic-13.0-desktop-ko-track-headers.json",))
case("a new locale needs no existing pair", _b and _d is None and missing is None, missing)
binary, directory, missing = atlas_inputs("ko-KR", fixtures=(
    "logic-12.x-desktop-ko-track-headers.json", "logic-13.0-desktop-ko-track-headers.json",
    "logic-12.x-desktop-ko-control-bar.json", "logic-12.x-desktop-en-control-bar.json"))
case("without the env var the repo's newest same-language baselines are used",
     missing is None and binary.endswith(".build/release/LogicProMCP") and sorted(os.listdir(directory))
     == ["logic-12.x-desktop-ko-control-bar.json", "logic-13.0-desktop-ko-track-headers.json"], (missing, directory))

candidate = campaigns[1]
candidate.candidate_root = candidate.source / ".build/atlas-candidates/ja-JP"
candidate.candidate_root.mkdir(parents=True)
candidate.dirty = lambda: {"today-ja-JP-navigation-free.census.jsonl": "??"}
candidate.projection = lambda: json.loads((HERE.parent / "docs/locale/ui-labels.json").read_text())
menu = dict(host=dict(locale="ja-JP", version="13.0.1", build="7801.111.1", app="Logic Pro",
                      process="vnode-v1:" + "a"*64),
            census=[dict(surface="arrange.window", role="AXGroup", description="トラックヘッダ")])
def snapshot(argv, **kwargs):
    scope = argv[argv.index("--ax-snapshot-scope")+1]
    doc = dict(locale="ja-JP", logicVersion="13.0.1", capturedFrom="ax", root=dict(role="AXGroup"),
               scope="コントロールバー" if scope == "control-bar" else scope)
    return subprocess.CompletedProcess(argv, 0, json.dumps(doc))
with patch.object(engine.census_evidence, "load", return_value=menu), \
        patch.object(engine.census_evidence, "retained_menu"), patch.object(subprocess, "run", side_effect=snapshot):
    candidate.atlas()
dest = candidate.candidate_root / "13.0.1-7801.111.1"
case("both real scope requests leave a durable candidate outside the scratch checkout",
     candidate.facts["atlas"] == "first_reading" and sorted(x.name for x in dest.iterdir()) ==
     ["control-bar.json", "track-headers.json"])
root, log, plan = fixture()
def first_only(self):
    self.facts.update(atlas="first_reading", atlas_reason="first reading, nothing to compare")
with patch.object(engine.Campaign, "atlas", first_only):
    result, facts, _, _ = run(engine, root, plan)
case("first reading completes the campaign but cannot pass", result == "HOLD"
     and facts["reason"] == "first reading, nothing to compare" and logged(log) == list(STEPS), facts)

for item in campaigns:
    if item.atlas_directory:
        item.atlas_directory.cleanup()

for fault in ("missing", "pair", "commit", "version", "valid"):
    root, log, plan = fixture()
    del plan["atlas"]
    binary = root / ".build/release/LogicProMCP"
    binary.parent.mkdir(parents=True)
    (root / ".git/info/exclude").write_text(".build/\nTests/\n")
    if fault != "missing":
        binary.write_text("""#!/bin/sh
if [ "$1" = --version ]; then echo 3.23.1; else echo '{"outcome":"diffed","remeasure":{}}'; fi
""")
        binary.chmod(0o755)
    shutil.copytree(HERE.parent / "Tests/Fixtures/AX", root / "Tests/Fixtures/AX")
    if fault == "pair":
        for path in (root / "Tests/Fixtures/AX").glob("*-ko-control-bar.json"):
            path.unlink()
    head = subprocess.check_output(["git", "rev-parse", "HEAD"], cwd=root, text=True).strip()
    original_run = subprocess.run
    def version_source(command, *args, **kwargs):
        if isinstance(command, list) and command[:2] == ["git", "show"] and command[-1].endswith("ServerConfig.swift"):
            value = "wrong" if fault == "version" else "3.23.1"
            return subprocess.CompletedProcess(command, 0, f'static let serverVersion = "{value}"')
        return original_run(command, *args, **kwargs)
    with patch.object(engine, "embedded_commit", return_value="f"*40 if fault == "commit" else head), \
            patch.object(subprocess, "run", side_effect=version_source):
        result, facts, output, _ = run(engine, root, plan)
    if fault == "valid":
        case("the private tree runs the verified original binary", result == "PASS"
             and any(str(binary) in line for line in output), facts)
    else:
        expected = root / "Tests/Fixtures/AX" if fault == "pair" else binary
        case(f"{fault} stops before switching", result == "FAIL" and not logged(log)
             and str(expected) in facts["reason"], facts)

root, log, plan = fixture()
result, facts, _, _ = run(engine, root, plan, local=True, push=False)
case("local checks never commit or publish", result == "PASS" and logged(log) == list(STEPS[:STEPS.index("commit")])
     and not facts["pushed"] and "commit" not in facts, facts)

root, log, plan = fixture()
del plan["switch"]
result, facts, _, _ = run(engine, root, plan)
case("missing private checkout tools refuse before launch", result == "FAIL" and facts["failed_step"] == "precheck"
     and "locale-switch.sh" in facts["reason"] and not logged(log), facts)

with tempfile.TemporaryDirectory() as scratch:
    path = Path(scratch, "LogicProMCP")
    path.write_bytes(b"header" + b"a" * 40)
    listing = "Section\nsectname __lpm_commit\nsegname __TEXT\nsize 0x28\noffset 6\n"
    with patch.object(subprocess, "run", return_value=subprocess.CompletedProcess([], 0, listing)):
        case("the binary itself supplies the full commit", engine.embedded_commit(path) == "a" * 40)

# ---- the first failure stops the run, whichever step it is ------------------------------------------
for step in STEPS:
    root, log, plan = fixture(fail_at=step)
    result, facts, _lines, last = run(engine, root, plan)
    done = logged(log)
    case(f"a failing `{step}` is FAIL and names itself", result == "FAIL" and facts.get("failed_step") == step,
         (result, facts))
    case(f"nothing runs after a failing `{step}`", done == list(STEPS[:STEPS.index(step) + 1]), done)
    case(f"a failing `{step}` leaves the lock released", live.holder() is None)

root, log, plan = fixture(fail_at="checks")
run(engine, root, plan)
case("a failed check never reaches a commit or a push",
     "commit" not in logged(log) and "push" not in logged(log), logged(log))
root, log, plan = fixture(fail_at="preflight")
run(engine, root, plan)
case("a failed preflight is committed but never pushed", "commit" in logged(log) and "push" not in logged(log), logged(log))
case("a failed preflight uploads no LFS object either", "lfs" not in logged(log), logged(log))
root, log, plan = fixture(fail_at="lfs")
run(engine, root, plan)
case("a failed LFS upload stops before the push (a pointer without its object is a broken checkout)",
     "push" not in logged(log), logged(log))

m = mutated("        if code not in ok:\n", "        if False:\n", "mut_no_stop")
root, log, plan = fixture(fail_at="checks")
result, _f, _l, _last = run(m, root, plan)
case("MUTANT: ignoring a step's exit status commits after a failed check",
     "commit" in logged(log) and result != "FAIL", (result, logged(log)))

# ---- the lock ---------------------------------------------------------------------------------------
root, log, plan = fixture()
holder = subprocess.Popen(["sleep", "30"])
try:
    if not live.acquire("another campaign", pid=holder.pid):
        raise RuntimeError("could not reserve the test lock")
    plan = {k: v for k, v in plan.items() if k != "lock"}
    result, facts, _l, last = run(engine, root, plan)
    case("a lock held by a live run is a HOLD that touches nothing", result == "HOLD" and logged(log) == [],
         (result, logged(log)))
    case("the HOLD names who holds Logic", "another campaign" in facts.get("reason", ""), facts)
    m = mutated('        if not live_lock.acquire(f"locale-campaign {self.locale}"):\n',
                '        if False:\n', "mut_no_lock")
    result, _f, _l, _last = run(m, root, plan)
    case("MUTANT: skipping the lock starts a run while another holds Logic", result != "HOLD" and logged(log) != [],
         (result, logged(log)))
finally:
    live.release(pid=holder.pid)
    holder.kill()
    holder.wait()
case("a lock whose owner is gone is taken over, not honoured forever",
     live.acquire("dead", pid=2 ** 22 + 12345) and live.acquire("next", wait=0), live.holder())
live.release()

# ---- a dirty tree -----------------------------------------------------------------------------------
root, log, plan = fixture(dirty=True)
plan = {k: v for k, v in plan.items() if k != "clean"}
result, facts, _l, _last = run(engine, root, plan)
case("a dirty tree is refused before anything runs", result == "FAIL" and facts.get("failed_step") == "clean"
     and logged(log) == [], (result, facts, logged(log)))
m = mutated('        if text.strip():\n            raise Refusal("clean"',
            '        if False:\n            raise Refusal("clean"', "mut_dirty_ok")
result, _f, _l, _last = run(m, root, plan)
case("MUTANT: skipping the clean check runs over somebody's uncommitted work",
     result != "FAIL" or logged(log) != [], (result, logged(log)))

# ---- the pre-check ----------------------------------------------------------------------------------
os.environ["LPM_CAMPAIGN_PRECHECK_WAIT"] = "0"


def stub_dir(*commands):
    # No fallback to the host's UI tools or compiler, even if a stub is missing.
    directory = Path(tempfile.mkdtemp())
    if os.pathsep in str(directory):
        raise RuntimeError("temporary directory cannot be a PATH entry")
    for command in commands:
        (directory / command).symlink_to(shutil.which(command) or sys.exit(f"missing {command}"))
    return directory


fake = stub_dir("git", "touch", "dirname")
notification_pids = """if [ "$2" = UserNotificationCenter ]; then
    [ "$DIALOG" = 0 ] || exit "$DIALOG"
    if [ -f "$(dirname "$0")/counted" ]; then
        [ -n "$FINAL_PID" ] || exit 1
        echo "$FINAL_PID"
    else
        echo "$UNC_PID"
    fi
    exit 0
fi
"""
notification_count = """if [ "$#" = 3 ] && [ "$1" = -e ] && [ "$3" = "$UNC_PID" ] && [ "$2" = 'on run argv
    set wanted to (item 1 of argv) as integer
    tell application "System Events"
        if (unix id of every process whose name is "UserNotificationCenter") is not {wanted} then error "ambiguous service"
        set checkedProcess to first process whose unix id is wanted and name is "UserNotificationCenter"
        set n to count of windows of checkedProcess
        set actual to unix id of checkedProcess
        if (unix id of every process whose name is "UserNotificationCenter") is not {wanted} then error "service changed"
    end tell
    return (actual as text) & ":" & (n as text)
end run' ]; then
    touch "$(dirname "$0")/counted"
    if [ -n "$ALERT_AT" ]; then
        echo check >> "$MARKER.checks"
        if [ "$(wc -l < "$MARKER.checks")" -ge "$ALERT_AT" ]; then echo "$COUNT_PID:1"; exit 0; fi
    fi
    [ -z "$WINDOWS" ] || echo "$COUNT_PID:$WINDOWS"
    [ -z "$COUNT_ERR" ] || echo "$COUNT_ERR" >&2
    exit "$COUNT_RC"
fi
"""
for name, body in (("pgrep", notification_pids + 'exit "$CRAWLER"\n'),
                   ("osascript", notification_count + 'touch "$(dirname "$0")/killed"; exit 91\n'),
                   ("pkill", 'touch "$(dirname "$0")/killed"\n')):
    (fake / name).write_text("#!/bin/sh\n" + body, encoding="utf-8")
    (fake / name).chmod(0o755)
old_path = os.environ["PATH"]
os.environ["PATH"] = str(fake)
window_cases = (
    # process list, stdout, exit code, stderr, allowed
    ("", "", "1", "", True), ("unknown", "0", "0", "", False), ("123\n456", "0", "0", "", False),
    ("0", "0", "0", "", False), ("001", "0", "0", "", False),
    # Initial PID, window count, query status, diagnostic, allowed, System Events PID, final process list.
    ("123", "0", "0", "", False, "456", "123"),
    ("123", "0", "0", "", False, "123", ""),
    ("123", "0", "0", "", False, "123", "456"),
    ("123", "0", "0", "", False, "123", "123\n456"),
    ("123", "0", "0", "", True), ("123", "1", "0", "", False), ("123", "2", "0", "", False),
    ("123", "", "0", "", False), ("123", "unknown", "0", "", False), ("123", "0", "1", "", False),
    ("123", "0", "0", "diagnostic", True), ("123", "", "0", "0", False))


def notification_env(env, pid, windows, status, err, drift):
    (Path(env["PATH"]) / "counted").unlink(missing_ok=True)
    observed, final = drift or (pid, pid)
    env.update(UNC_PID=pid, DIALOG="0" if pid else "1", WINDOWS=windows, COUNT_RC=status, COUNT_ERR=err,
               COUNT_PID=observed, FINAL_PID=final, ALERT_AT="")


for pid, windows, rc, err, allowed, *drift in window_cases:
    notification_env(os.environ, pid, windows, rc, err, drift)
    os.environ["CRAWLER"] = "1"
    root, log, plan = fixture()
    plan.pop("precheck")
    result, facts, _l, _last = run(engine, root, plan)
    case(f"campaign checks the window count before any switch ({pid!r}, {windows!r}, {err!r}, {drift}, exit {rc})",
         (result == "PASS" and "switch" in logged(log) if allowed else
          result == "FAIL" and facts.get("failed_step") == "precheck" and logged(log) == [])
         and not (fake / "killed").exists(), facts)
os.environ.update(WINDOWS="1", COUNT_RC="0")
for dialog, crawler in (("1", "0"), ("2", "1"), ("1", "2"), ("0", "1")):
    os.environ.update(DIALOG=dialog, CRAWLER=crawler)
    root, log, plan = fixture()
    plan.pop("precheck")
    result, facts, _l, _last = run(engine, root, plan)
    case(f"precheck stops without a signal, dialog rc={dialog} crawler rc={crawler}", result == "FAIL"
         and facts.get("failed_step") == "precheck" and logged(log) == [] and not (fake / "killed").exists(), facts)
os.environ["PATH"] = old_path
m = mutated("        if not unc and not crawler:\n            return\n",
            "        return\n", "mut_precheck")
os.environ["PATH"] = str(fake)
result, _f, _l, _last = run(m, root, plan)
os.environ["PATH"] = old_path
case("MUTANT: a pre-check that always passes drives Logic past a system dialog",
     result != "FAIL" and logged(log) != [], (result, logged(log)))

# ---- HOLD versus PASS -------------------------------------------------------------------------------
root, log, plan = fixture(holds={"changed": {"a": {}}, "unconfirmed": {"b": {}, "c": {}}})
result, facts, _l, last = run(engine, root, plan)
case("held readings make a pushed, checked run a HOLD", result == "HOLD" and facts["pushed"] is True,
     (result, facts))
case("the HOLD line counts what was held",
     json.loads(last.split(" ", 2)[2])["holds"] == {"changed": 1, "unconfirmed": 2}, last)
m = mutated("        if held:\n            self.facts[\"reason\"]", "        if False:\n            self.facts[\"reason\"]", "mut_hold_is_pass")
result, _f, _l, _last = run(m, root, plan)
case("MUTANT: reporting PASS over held readings hides them", result == "PASS", result)

for gap in engine.GAPS:
    root, log, plan = fixture()
    path = root / "docs/locale/ui-labels.json"
    ledger = json.loads(path.read_text(encoding="utf-8"))
    cells = ledger["currency"]["ko-KR"]
    cells.update({gap: 1, "derived": 193})
    plan["ratchet"] += f" && echo '{json.dumps(ledger)}' > docs/locale/ui-labels.json"
    result, facts, _l, _last = run(engine, root, plan)
    case(f"one {gap} cell holds coverage even with an empty holds section",
         result == "HOLD" and facts["cells"][gap] == 1 and facts["pushed"], facts)

with tempfile.TemporaryDirectory() as fresh:
    engine.locale_holds.record(fresh, "ko-KR", {"changed": {"label": "A"}})
    engine.locale_holds.record(fresh, "ja-JP", {})
    case("a new locale directory preserves the first decision across a second write",
         engine.locale_holds.load(fresh)["holds"] == {"ko-KR": {"changed": {"label": "A"}}, "ja-JP": {}})

root, log, plan = fixture()
ledger_path = root / "docs/locale/holds.json"
ledger_path.write_text("{", encoding="utf-8")
try:
    engine.locale_holds.record(str(root), "ja-JP", {})
    refused = False
except ValueError:
    refused = True
case("regeneration cannot silently replace a damaged ledger and drop other locales",
     refused and ledger_path.read_text(encoding="utf-8") == "{")

for broken in (None, '{"schema":1,"holds":{"ko_KR":{}}}', '{"schema":1,"holds":{"ko-KR":{},"ko-KR":{}}}'):
    if broken is None:
        ledger_path.unlink()
    else:
        ledger_path.write_text(broken, encoding="utf-8")
    try:
        engine.locale_holds.record(str(root), "ja-JP", {})
        refused = False
    except (OSError, ValueError):
        refused = True
    case("the writer cannot reinitialize missing, misspelled or duplicate holds",
         refused and (ledger_path.read_text(encoding="utf-8") if ledger_path.exists() else None) == broken, broken)

# Navigated campaigns reread both filed censuses. One unresolved step is a HOLD even without cell gaps.
for second in ("missing", "learned", "read", "relaunched"):
    root, log, plan = fixture()
    host = dict(app="Logic Pro", version="98.7", build="65432", locale="ko-KR", process="vnode-v1:" + "a" * 64)
    source = dict(host=host, kind="navigation-free", census=[
        dict(surface="arrange.menus", role="AXMenuItem", path=f"AXMenuBar/AXMenuBarItem[Fixture]/AXMenu/AXMenuItem[{key}]",
             identifier=key, shortcut=key, modifiers=0)
        for key in ("A", "B")] + [dict(surface="arrange.window", role="AXWindow", path="AXWindow", identifier="project")])
    steps = [dict(id="one", surface="s", open=[{"identifier": "A", "shortcut": {"char": "A", "mods": 0}}]),
             dict(id="two", surface="s", open=[{"identifier": "missing"}] if second == "missing"
                  else [{"identifier": "B", "shortcut": {"char": "B", "mods": 0}}])]
    if second == "learned":
        steps[1]["open"] = [{"label": "setup"}]
        source["census"][1]["path"] = "AXMenuBar/AXMenuBarItem[Fixture]/AXMenu/AXMenuItem[설정]"
        projection_path = root / "docs/locale/ui-labels.json"
        projection = json.loads(projection_path.read_text(encoding="utf-8"))
        projection["labels"] = {"setup": {"canonical": "Setup", "variants": []}}
        projection_path.write_text(json.dumps(projection), encoding="utf-8")
        subprocess.run(["git", "add", "docs"], cwd=root, check=True)
        projection["labels"]["setup"]["variants"].append("설정")
        plan["regenerate"] += f" && printf '%s' '{json.dumps(projection)}' > docs/locale/ui-labels.json"
    window = dict(role="AXWindow", subrole="AXDialog", title="Test")
    for step in steps:
        step["identity"] = dict(role="AXWindow", subrole="AXDialog", identifier=step["id"],
                                control={"role": "AXButton", "identifier": "CancelButton"})
    nav = dict(host=host, kind="navigation", steps=[], census=[])
    for step in steps:
        target, _ = engine.census_evidence.open_spec(step, source, {})
        report = dict(id=step["id"], surface="s", plan=step, target=target)
        if target is None:
            nav["steps"].append(dict(report, rows=0, status="UNRESOLVED"))
        else:
            nav["steps"].append(dict(report, rows=2, status="OPENED", restored=True, project_untouched=True,
                                     appeared=[window], closed_by=["AXCancelButton(AXWindow)"]))
            nav["census"].append(dict(window, surface="s", step=step["id"], path="AXWindow[Test]", identifier=step["id"]))
            nav["census"].append(dict(surface="s", step=step["id"], role="AXButton",
                                      path="AXWindow[Test]/AXButton", identifier="CancelButton"))
    engine.census_evidence.retain_live_menu(root, source)
    captured_labels = json.loads((root / "docs/locale/ui-labels.json").read_text(encoding="utf-8"))
    engine.census_evidence.retain_live_navigation(root, nav, source, captured_labels)
    if second == "relaunched":
        nav["host"] = dict(host, process="vnode-v1:" + "b" * 64)
    (root / "Scripts/observations").mkdir(parents=True)
    (root / "Scripts/observations/nav-plan.json").write_text(json.dumps(dict(steps=steps)), encoding="utf-8")
    subprocess.run(["git", "add", "Scripts"], cwd=root, check=True)
    subprocess.run(["git", "-c", "user.email=t@t", "-c", "user.name=t", "commit", "-qm", "plan"], cwd=root, check=True)
    plan["navigate"] = "mkdir -p docs/observations/evidence"
    for doc in (source, nav):
        path = f"docs/observations/evidence/day-ko-KR-{doc['kind']}.census.jsonl"
        plan["navigate"] += f" && printf '%s' '{engine.census_evidence.dumps(doc)}' > {path}"
    if second in ("missing", "learned"):
        plan["navigate"] += " && exit 10"
    previous = subprocess.check_output(["git", "rev-parse", "HEAD"], cwd=root, text=True).strip()
    if second in ("read", "missing", "learned"):
        plan["commit"] += " && git add docs && git -c user.name=test -c user.email=t@t commit -qm readings"
    result, facts, _l, _last = run(engine, root, plan, navigate=True, push=False)
    if second == "read":
        case("a substituted navigation with a real new commit never claims live evidence",
             result == "PASS" and facts.get("commit") != previous and facts["mode"] == "substituted", facts)
    if second == "learned":
        after = json.loads(projection_path.read_text(encoding="utf-8"))
        case("a newly resolvable label stays committed and its unmeasured opener stays on HOLD",
             facts.get("commit") != previous and facts.get("navigation_gaps") == ["two"]
             and engine.census_evidence.open_spec(steps[1], source, after)[0] is not None, facts)
    case(f"navigation with second step {second} gives an honest verdict",
         {"read": "PASS", "missing": "HOLD", "learned": "HOLD", "relaunched": "FAIL"}[second] == result
         and ("commit" in logged(log)) == (second != "relaunched"), (result, facts))

    if second in ("read", "missing", "learned"):
        # File the very same bytes after the substituted live run. The campaign
        # must consult the capture-time projection even if it has since learned a title.
        saved = root / "docs/observations/evidence/day-ko-KR-navigation.census.jsonl"
        again = dict(plan, commit="true")
        replay, details, _, _ = run(engine, root, again, evidence=str(saved), push=False)
        case(f"refiling {second} has the live verdict and the same gaps",
             replay == result and details.get("navigation_gaps") == facts["navigation_gaps"], (replay, details))
        if second == "read":
            altered = log.parent / "edited.json"
            nav["census"][0]["title"] = "Different"
            altered.write_text(json.dumps(nav), encoding="utf-8")
            before = logged(log)
            rejected, details, _, _ = run(engine, root, again, evidence=str(altered), push=False)
            case("an edited replay fails before ingestion even when the plan substitutes the writer",
                 rejected == "FAIL" and "no trusted live navigation capture" in details["reason"]
                 and logged(log) == before, details)

# ---- --no-push --------------------------------------------------------------------------------------
root, log, plan = fixture()
result, facts, _l, _last = run(engine, root, plan, push=False)
case("--no-push commits and never pushes", "push" not in logged(log) and "lfs" not in logged(log) and facts["pushed"] is False
     and "commit" in logged(log), (logged(log), facts))

# ---- a rebind happens exactly when a record was replaced ---------------------------------------------
root, log, plan = fixture()
rec = root / "docs/observations"
rec.mkdir(parents=True)
(rec / "2026-11-18-ko-KR-arrange-menus-census.json").write_text("{}", encoding="utf-8")
subprocess.run(["git", "add", "-A"], cwd=root, check=True)
subprocess.run(["git", "-c", "user.email=t@t", "-c", "user.name=t", "commit", "-q", "-m", "r"], cwd=root, check=True)
campaign = engine.Campaign("ko-KR", repo=str(root), plan={}, out=lambda _l: None)
case("an untouched record asks for no rebind", campaign.records_replaced() is False)
(rec / "2026-11-18-ko-KR-arrange-menus-census.json").write_text('{"a": 1}', encoding="utf-8")
case("a replaced record asks for --rebind", campaign.records_replaced() is True)
(rec / "2026-11-18-ko-KR-arrange-menus-census.json").write_text("{}", encoding="utf-8")
(rec / "2026-11-18-ko-KR-editor-event_list-census.json").write_text("{}", encoding="utf-8")
case("a record that is only NEW is not a replacement", campaign.records_replaced() is False)
(rec / "2026-11-18-de-DE-arrange-menus-census.json").write_text("{}", encoding="utf-8")
subprocess.run(["git", "add", "-A"], cwd=root, check=True)
subprocess.run(["git", "-c", "user.email=t@t", "-c", "user.name=t", "commit", "-q", "-m", "d"], cwd=root, check=True)
(rec / "2026-11-18-de-DE-arrange-menus-census.json").write_text('{"changed": true}', encoding="utf-8")
case("another locale's replaced record does not trigger this locale's rebind", campaign.records_replaced() is False)
m = mutated('        return any(line[:2].strip() == "M" for line in text.splitlines())',
            "        return True", "mut_always_rebind")
campaign_m = m.Campaign("ko-KR", repo=str(root), plan={}, out=lambda _l: None)
(rec / "2026-11-18-ko-KR-editor-event_list-census.json").unlink()
case("MUTANT: rebinding every run would re-bind digests nobody changed", campaign_m.records_replaced() is True
     and campaign.records_replaced() is False)

# ---- the commit says nothing it should not ----------------------------------------------------------
text = campaign.commit_command()
case("the commit carries no trailer", "Co-Authored" not in text and "Claude-Session" not in text
     and "--no-verify" not in text and "-n " not in text.replace("-m ", ""), text)
case("the commit stages only the campaign's own paths", all(p in text for p in engine.COMMIT_PATHS)
     and "git add -A --" in text, text)
case("the commit never disables a hook", "--no-verify" not in ENGINE.read_text(encoding="utf-8")
     and "core.hooksPath" not in ENGINE.read_text(encoding="utf-8"))

# ---- defect 2: a FAIL puts back what the run wrote, and only that -----------------------------------------
def writing_fixture(fail_at="checks", preexisting=False):
    root, log, plan = fixture(fail_at=fail_at)
    (root / "docs/observations").mkdir(parents=True, exist_ok=True)
    (root / "docs/observations/seed.json").write_text("{}", encoding="utf-8")
    subprocess.run(["git", "add", "-A"], cwd=root, check=True)
    subprocess.run(["git", "-c", "user.email=t@t", "-c", "user.name=t", "commit", "-q", "-m", "seed"], cwd=root, check=True)
    if preexisting:
        (root / "docs/locale/pre.txt").write_text("somebody else's, already there", encoding="utf-8")
        plan["clean"] = "true"
    plan["census"] = (f"echo census >> {log} && echo new > docs/observations/new.json && echo >> docs/locale/holds.json"
                      " && rm docs/observations/seed.json && echo outside > stray.txt")
    return root, log, plan


def porcelain(root):
    return subprocess.run(["git", "status", "--porcelain", "-uall"], cwd=root, capture_output=True, text=True).stdout.splitlines()


def isolation_cases():
    def g(root, *args):
        return subprocess.check_output(["git", "-c", "user.name=Test", "-c", "user.email=t@example.invalid",
                                        *args], cwd=root, text=True).strip()

    for replay in (False, True):
        for succeed in (False, True):
            root, log, plan = writing_fixture(fail_at=None)
            receipt = log.parent / "private-commit"
            initial = g(root, "rev-parse", "HEAD")
            observation = root / "docs/observations"
            plan["census"] = (f"echo outside > '{observation}/seed.json' && echo filed > '{observation}/other.json'"
                              + (" && echo own > docs/observations/own.json" if succeed else " && false"))
            plan["commit"] = ("git add docs && git -c user.name=T -c user.email=t@t commit -qm readings"
                              f" && git rev-parse HEAD > '{receipt}'")
            result, facts, _, _ = run(engine, root, plan, evidence=saved_census(root, log) if replay else None)
            case(f"private filing reaches the intended refusal (replay={replay}, filed={succeed})",
                 facts.get("failed_step") == ("clean" if succeed else "census")
                 and receipt.is_file() == succeed
                 and (not succeed or g(root, "show", receipt.read_text().strip()
                                       + ":docs/observations/own.json") == "own"), facts)
            case(f"never recover or adopt another writer's observation (replay={replay}, filed={succeed})",
                 result == "FAIL" and g(root, "rev-parse", "HEAD") == initial
                 and (observation / "seed.json").read_text() == "outside\n"
                 and (observation / "other.json").is_file()
                 and (observation / "other.json").read_text() == "filed\n"
                 and not (observation / "own.json").exists() and "push" not in logged(log), facts)
            case("no failed campaign worktree is left", g(root, "worktree", "list", "--porcelain").count("worktree ") == 1)

    # A branch can change after the last unlocked check, even when the
    # original and replacement both point at the same commit.
    for fault in ("after_check", "while_prepared", "detached", "dirty", "abort", "abort_dirty", "lost_ack"):
        root, log, plan = fixture()
        start = g(root, "rev-parse", "HEAD")
        original_ref = g(root, "symbolic-ref", "HEAD")
        g(root, "branch", "other", start)
        g(root, "checkout", "-q", "--detach", start)
        changed = root / "docs/locale/holds.json"
        previous = changed.read_text()
        changed.write_text("checked")
        g(root, "commit", "-qam", "verified")
        commit = g(root, "rev-parse", "HEAD")
        if fault == "detached":
            g(root, "checkout", "-q", "--detach", start)
        else:
            g(root, "checkout", "-q", original_ref.removeprefix("refs/heads/"))
        writer = engine.Campaign("ko-KR", repo=str(root), out=lambda _: None)
        writer.start_commit, writer.start_ref = start, writer.current_ref()
        original_check = writer.check_origin
        events = []

        def switch_after_check():
            original_check()
            events.append("checked")
            if len(events) == 1 and fault == "after_check":
                g(root, "checkout", "-q", "other")
            if len(events) == 1 and fault == "dirty":
                changed.write_text("external")
            if len(events) == 2 and fault == "while_prepared":
                switched = subprocess.run(["git", "symbolic-ref", "HEAD", "refs/heads/other"],
                                          cwd=root, capture_output=True)
                events.append("blocked" if switched.returncode else "moved")

        original_communicate = subprocess.Popen.communicate

        def interrupt(tx, *args, **kwargs):
            if (tx.args[:2] != ["git", "update-ref"] or args != ("commit\n",)
                    or fault not in ("abort", "abort_dirty", "lost_ack")):
                return original_communicate(tx, *args, **kwargs)
            if fault == "lost_ack":
                original_communicate(tx, "commit\n")
                return "", None
            if fault == "abort_dirty":
                changed.write_text("external")
            return original_communicate(tx, "abort\n")

        writer.check_origin = switch_after_check
        with patch.object(subprocess.Popen, "communicate", interrupt):
            try:
                writer.adopt(commit)
                ok = True
            except engine.Refusal:
                ok = False
        updated = fault in ("detached", "while_prepared", "lost_ack")
        case(f"adoption protects the original branch and files ({fault})",
             ok == updated and g(root, "rev-parse", "other") == start
             and g(root, "rev-parse", original_ref) == (commit if fault in ("while_prepared", "lost_ack") else start)
             and g(root, "rev-parse", "HEAD") == (commit if updated else start)
             and (fault != "while_prepared" or "blocked" in events)
             and g(root, "write-tree") == g(root, "rev-parse", "HEAD^{tree}")
             and changed.read_text() == ("checked" if updated else "external" if fault in ("dirty", "abort_dirty") else previous),
             (ok, events))

    for fault in ("switch", "new_head", "extra_commit", "rewrite_checked", "existing", "missing_base", "bad_base"):
        root, log, plan = fixture()
        initial = g(root, "rev-parse", "HEAD")
        original_ref = g(root, "symbolic-ref", "HEAD")
        branch = None
        runner = load(ENGINE, "isolation_" + fault)
        commit = "git -c user.name=T -c user.email=t@t commit -qm readings"
        plan["census"] += " && echo own > docs/reading"
        plan["commit"] = "git add docs && " + commit
        if fault == "switch":
            plan["checks"] += f" && git -C '{root}' checkout -qb switched"
        if fault == "new_head":
            plan["checks"] += f" && git -C '{root}' -c user.name=T -c user.email=t@t commit --allow-empty -qm later"
        if fault == "extra_commit":
            plan["commit"] += " && " + commit + " --allow-empty"
        if fault == "rewrite_checked":
            plan["commit"] = "echo altered > docs/reading && " + plan["commit"]
        if fault == "existing":
            branch = "other"
            g(root, "checkout", "-qb", branch)
            g(root, "commit", "--allow-empty", "-qm", "preserve")
            unrelated = g(root, "rev-parse", branch)
            g(root, "checkout", "-q", original_ref.removeprefix("refs/heads/"))
        if fault in ("missing_base", "bad_base"):
            del plan["preflight"]
            runner.PREFLIGHT = "true"
            if fault == "bad_base":
                g(root, "branch", "origin/main", initial)
                original = runner.sh

                def bad_base(command, *args, **kw):
                    if command.startswith("git merge-base"):
                        return 128, initial
                    return original(command, *args, **kw)

                runner.sh = bad_base
        result, facts, _, _ = run(runner, root, plan, branch=branch)
        case(f"nothing goes to an unverified target ({fault})",
             result == "FAIL" and "lfs" not in logged(log) and "push" not in logged(log), facts)
        if fault == "existing":
            case("never rewind an existing campaign branch", g(root, "rev-parse", branch) == unrelated)
        if fault == "switch":
            case("the other branch and original branch are unchanged",
                 g(root, "rev-parse", "switched") == initial == g(root, "rev-parse", original_ref))

    root, log, plan = fixture()
    previous = g(root, "rev-parse", "HEAD")
    plan["census"] += " && echo measured > docs/new.txt"
    plan["commit"] = "git add docs && git -c user.name=T -c user.email=t@t commit -qm measured"
    # The same branch must remain usable when preflight fails after the
    # private commit. Preserve the evidence for diagnosis in the test log.
    inspected = log.parent / "preflighted"
    failed = dict(plan, preflight=f"git rev-parse HEAD > '{inspected}' && false")
    result, facts, _, _ = run(engine, root, failed, branch="measured", push=False)
    candidate = inspected.read_text().strip()
    case("drift preflight failure never leaves a parent without a verified gate",
         result == "FAIL" and facts.get("failed_step") == "preflight"
         and candidate != previous and g(root, "rev-parse", candidate + "^") == previous
         and g(root, "show", candidate + ":docs/new.txt") == "measured"
         and g(root, "rev-parse", "HEAD") == previous and not porcelain(root)
         and not (root / "docs/new.txt").exists(), facts)
    result, facts, _, _ = run(engine, root, plan, branch="measured", push=False)
    case("a checked campaign fast-forwards exactly its own branch",
         result == "PASS" and g(root, "branch", "--show-current") == "measured"
         and g(root, "rev-parse", "HEAD") == facts.get("commit")
         and g(root, "rev-parse", "HEAD^") == previous and not porcelain(root)
         and (root / "docs/new.txt").read_text() == "measured\n", facts)


isolation_cases()

root, log, plan = writing_fixture()
result, facts, _l, last = run(engine, root, plan)
case("a FAIL restores tracked files, removes untracked ones it wrote and prints RESULT: FAIL",
     result == "FAIL" and last.startswith("RESULT: FAIL {") and not porcelain(root), (result, porcelain(root)))
case("a FAIL says how many files it put back", facts.get("restored") == 3, facts)
case("a retry after a FAIL passes `clean`", not [x for x in porcelain(root) if "docs" in x])
root, log, plan = writing_fixture(fail_at="push")
run(engine, root, plan)
case("a FAIL after the commit leaves a clean tree too", not porcelain(root), porcelain(root))
root, log, plan = writing_fixture(preexisting=True)
run(engine, root, plan)
case("a file that was dirty before the run is never touched",
     (root / "docs/locale/pre.txt").exists() and not (root / "docs/observations/new.json").exists(), porcelain(root))
m = mutated("            self.repo = tree\n", "            self.repo = source\n", "mut_no_isolation")
root, log, plan = writing_fixture()
run(m, root, plan)
case("MUTANT: a failed capture in the original checkout leaks its files into the next run",
     (root / "docs/observations/new.json").exists() and not (root / "docs/observations/seed.json").exists(),
     porcelain(root))


# ---- defect 1: superseded evidence is pruned and re-pointed before the canon is built -----------------------
def dry_steps(module):
    lines = []
    module.Campaign("ja-JP", repo=str(root), plan={}, out=lines.append, dry_run=True, navigate=True).run()
    return [x for x in lines if x.startswith("== ")]


steps = dry_steps(engine)
names = [x.split(":")[0][3:] for x in steps]
case("the campaign prunes superseded evidence after the censuses and before the canon build",
     "prune" in names and names.index("navigate") < names.index("prune") < names.index("canon"), names)
case("the prune step is `census_pack.py prune --repoint` (records re-pointed, not left citing a deleted file)",
     any("census_pack.py prune --repoint" in x for x in steps), steps)
m = mutated('        self.step("prune", f"{py} Scripts/observations/census_pack.py prune --repoint")\n', "", "mut_no_prune")
case("MUTANT: a campaign without the prune step leaves two evidence files for one locale, kind and build",
     "prune" not in [x.split(":")[0][3:] for x in dry_steps(m)])

# ---- defect 3: a Swift literal the apply added is classified before the checks ---------------------------
# de-DE's apply added `Automation` and es-ES's `Reproducir` to the Swift; the campaign never re-ran the
# classification, so check-policy-literals-against-canon.py failed on a literal Logic ships.
reclassify = next((x for x in steps if x.startswith("== reclassify:")), "")
case("the campaign reclassifies the policy literals after the apply and before the ratchet and the checks",
     "reclassify" in names and names.index("regenerate") < names.index("reclassify") < names.index("ratchet")
     < names.index("checks"), names)
order = [reclassify.find(part) for part in ("census_pack.py prune --repoint",
                                            "check-policy-literals-against-canon.py --reclassify",
                                            "logic_canon.py build", "locale_labels.py --write")]
case("reclassify runs docs/canon/README.md's order: reclassify, build again, write",
     all(i >= 0 for i in order) and order == sorted(order), reclassify)
m = mutated('        self.step("reclassify", f"{py} Scripts/observations/census_pack.py prune --repoint && "\n'
            '                                f"{py} Scripts/check-policy-literals-against-canon.py --reclassify && "\n'
            '                                f"{py} Scripts/logic_canon.py build && {py} Scripts/locale_labels.py --write")\n',
            "", "mut_no_reclassify")
case("MUTANT: a campaign without the reclassify step reaches the checks with an unclassified literal",
     "reclassify" not in [x.split(":")[0][3:] for x in dry_steps(m)])

# ---- concurrency: every entry point that drives Logic refuses while another holds the lock -----------------
tools = stub_dir("dirname", "python3", "seq", "wc", "grep", "tr", "touch", "cat")
for name, body in (("defaults", "exit 1\n"), ("pgrep", "exit 1\n"), ("osascript", "exit 1\n"),
                   ("sleep", "exit 0\n"), ("open", "exit 1\n"), ("pkill", 'touch "$(dirname "$0")/unexpected"\n')):
    (tools / name).write_text("#!/bin/sh\n" + body, encoding="utf-8")
    (tools / name).chmod(0o755)
(tools / "killall").symlink_to(tools / "pkill")
shadow = Path(tempfile.mkdtemp())
shutil.copytree(HERE, shadow / "Scripts", ignore=shutil.ignore_patterns("__pycache__"))
lockdir = str(Path(tempfile.mkdtemp()) / "lock")
os.environ["LPM_LIVE_LOCK"] = lockdir
# Hold the lock until the last case even on a busy test host.
other = subprocess.Popen(["cat"], stdin=subprocess.PIPE)
fixdir = tempfile.mkdtemp()
env = dict(os.environ, LPM_LIVE_LOCK=lockdir, LPM_LOCALE_FIXTURE=fixdir, PATH=str(tools))
env.pop("LPM_LIVE_LOCK_INHERITED", None)
try:
    if not live.acquire("a nav-census from another session", pid=other.pid):
        raise RuntimeError("cannot test the live entry points without their lock")
    def tool(root_dir, *argv):
        done = subprocess.run(list(argv), cwd=root_dir, capture_output=True, text=True, env=env, timeout=60)
        return done.returncode, done.stdout + done.stderr
    def at(base, name):
        return str(base / "Scripts/observations" / name)
    rc, out = tool(HERE, sys.executable, at(HERE.parent, "nav-census.py"), "ja-JP", "--compare")
    case("nav-census.py refuses while another holds Logic", rc == 2 and "REFUSED" in out and "another live run" in out, (rc, out))
    for command in ("run", "compare"):
        rc, out = tool(HERE, sys.executable, at(HERE.parent, "label-census.py"), command, "ja-JP")
        case(f"label-census.py {command} refuses while another holds Logic",
             rc == 2 and "REFUSED" in out and "another live run" in out, (rc, out))
    rc, out = tool(HERE, "/bin/bash", at(HERE.parent, "locale-switch.sh"), "ja-JP")
    case("locale-switch.sh refuses while another holds Logic", rc == 6 and "REFUSED" in out, (rc, out))
    # Knowing another live job’s pid does not make this sibling its child.
    env["LPM_LIVE_LOCK_INHERITED"] = str(other.pid)
    rc, out = tool(HERE, "/bin/bash", at(HERE.parent, "locale-switch.sh"), "ja-JP")
    case("a sibling cannot inherit the lock by naming its owner", rc == 6 and "REFUSED" in out, (rc, out))
    case("an inherited switch leaves the parent lock intact", live.holder().get("pid") == other.pid)
    env.pop("LPM_LIVE_LOCK_INHERITED")
    # mutants: the same entry points with their lock lines removed go on to do their work
    nav = (HERE.parent / "Scripts/observations/nav-census.py")
    src = nav.read_text(encoding="utf-8")
    old = 'ok, release = live_lock.take(f"nav-census {args.locale}")'
    assert src.count(old) == 1 and src.count("return _run_navigation_plan(args, plan)") == 1
    (shadow / "Scripts/observations/nav-census.py").write_text(
        src.replace(old, "ok, release = True, lambda: None").replace("return _run_navigation_plan(args, plan)", "return 99"), encoding="utf-8")
    rc, out = tool(shadow, sys.executable, at(shadow, "nav-census.py"), "ja-JP", "--compare")
    case("MUTANT: nav-census.py without the lock goes on to drive Logic", rc == 99, (rc, out))
    lab = HERE.parent / "Scripts/observations/label-census.py"
    src = lab.read_text(encoding="utf-8")
    old = 'ok, release = live_lock.take(f"label-census {args.cmd} {args.locale}")'
    compare = "return compare(args.locale, declared, labels_mod, args.dump, args.record)"
    entry = "def capture():"
    if any(src.count(line) != 1 for line in (old, compare, entry)):
        raise RuntimeError("cannot safely stub both live label-census entry points")
    mutant = src.replace(old, "ok, release = True, lambda: None")
    mutant = mutant.replace(entry, entry + "\n    raise SystemExit(99)").replace(compare, "return 98")
    (shadow / "Scripts/observations/label-census.py").write_text(mutant, encoding="utf-8")
    for command, sentinel in (("run", 99), ("compare", 98)):
        rc, out = tool(shadow, sys.executable, at(shadow, "label-census.py"), command, "ja-JP")
        case(f"MUTANT: label-census.py {command} without the lock reaches its handler",
             rc == sentinel, (rc, out))
    sw = HERE.parent / "Scripts/observations/locale-switch.sh"
    src = sw.read_text(encoding="utf-8")
    old = 'LOCK_TOKEN=$(python3 "$HERE/live_lock.py" acquire "locale-switch $LOCALE") ||'
    assert src.count(old) == 1
    (shadow / "Scripts/observations/locale-switch.sh").write_text(src.replace(old, "true ||"), encoding="utf-8")
    rc, out = tool(shadow, "/bin/bash", at(shadow, "locale-switch.sh"), "ja-JP")
    case("MUTANT: locale-switch.sh without the lock goes on to set the language (stub ends it at exit 3)", rc == 3, (rc, out))
    # the campaign itself refuses (HOLD) and hands the lock down when it takes it
    case("the campaign exports the lock to its children once it holds it",
         'os.environ["LPM_LIVE_LOCK_INHERITED"] = str(os.getpid())' in ENGINE.read_text(encoding="utf-8"))
finally:
    live.release(pid=other.pid)
    other.communicate()

if not live.acquire("parent campaign"):
    raise RuntimeError("could not reserve the parent lock")
try:
    env["LPM_LIVE_LOCK_INHERITED"] = str(os.getpid())
    rc, out = tool(HERE, "/bin/bash", at(HERE.parent, "locale-switch.sh"), "ja-JP")
    case("a real descendant inherits the lease through the shell", rc == 3 and live.holder()["pid"] == os.getpid(), (rc, out))
finally:
    env.pop("LPM_LIVE_LOCK_INHERITED")
    live.release()

# All system commands are stubs. The script may not change settings until the document is known.
marker = tools / "writes"
# Allow only the fixture guard. Do not derive the expected script from the switch under test.
env["FIXTURE_SCRIPT"] = '''on run argv
    set wanted to item 1 of argv
    set phase to item 2 of argv
    tell application id "com.apple.logic10"
        set n to count of documents
        if n > 1 then error "another project is open"
        if n = 1 then
            set actual to path of front document
            if actual is missing value then error "unknown project"
            considering case
                if actual is not wanted and actual is not (wanted & "/") then error "another project is open"
            end considering
        else if phase is "verify" then
            error "the fixture is not open"
        end if
        if phase is "quit" then quit saving no
    end tell
end run'''
for name, body in (
    ("pgrep", notification_pids + """if grep -q quit "$MARKER"; then exit 1; fi
exit "$RUNNING"
"""),
    ("defaults", 'echo "$1" >> "$MARKER"; if [ "$1" = read ]; then echo "$PREF"; fi'),
    ("osascript", notification_count + """
if [ "$#" = 2 ] && [ "$1" = -e ] && [ "$2" = 'tell application "System Events" to tell process "Logic Pro" to get count of windows' ]; then
    echo 1
elif [ "$#" = 3 ] && [ "$1" = - ] && [ "$2" = "$LPM_LOCALE_FIXTURE" ] && [ "$(cat)" = "$FIXTURE_SCRIPT" ]; then
    case "$3" in
        verify) exit "$FIXTURE";;
        quit) [ -n "$ALERT_AT" ] || exit 1; echo quit >> "$MARKER";;
        *) touch "$(dirname "$0")/unexpected"; exit 1;;
    esac
else
    touch "$(dirname "$0")/unexpected"; exit 1
fi"""),
    ("open", 'echo open >> "$MARKER"'),
):
    (tools / name).write_text("#!/bin/sh\n" + body + "\n", encoding="utf-8")
for pid, windows, status, err, allowed, *drift in window_cases:
    marker.write_text("", encoding="utf-8")
    notification_env(env, pid, windows, status, err, drift)
    env.update(RUNNING="1", PREF="(ja-JP)", FIXTURE="0", MARKER=str(marker))
    rc, out = tool(HERE, "/bin/bash", at(HERE.parent, "locale-switch.sh"), "ja-JP")
    case(f"switch checks the window count before touching preferences ({pid!r}, {windows!r}, {err!r}, {drift}, exit {status})",
         rc == (0 if allowed else 4) and marker.read_text().split() == (["write", "read", "open"] if allowed else [])
         and live.holder() is None, (rc, out))
for check, writes in ((1, []), (2, ["quit"]), (3, ["quit"]),
                      (4, ["quit", "write", "read", "open"]), (5, ["quit", "write", "read", "open"])):
    marker.write_text("")
    (tools / "writes.checks").write_text("")
    env.update(WINDOWS="0", COUNT_RC="0", COUNT_ERR="", RUNNING="0", ALERT_AT=str(check))
    rc, out = tool(HERE, "/bin/bash", at(HERE.parent, "locale-switch.sh"), "ja-JP")
    case(f"switch stops if a notification appears at check {check}",
         rc == 4 and marker.read_text().split() == writes and live.holder() is None, (rc, out))
env.update(WINDOWS="1", COUNT_RC="0", ALERT_AT="")
for dialog, running, preference, verified, expected, writes in (
    ("0", "1", "(ja-JP)", "0", 4, []),
    ("1", "2", "(ja-JP)", "0", 4, []),
    ("1", "0", "(ja-JP)", "0", 4, []),
    ("1", "1", "(ko-KR)", "0", 3, ["write", "read"]),
    ("1", "1", "(ja-JP)", "1", 5, ["write", "read", "open"]),
    ("1", "1", '("ja-JP")', "0", 0, ["write", "read", "open"]),
):
    marker.write_text("", encoding="utf-8")
    env.update(DIALOG=dialog, RUNNING=running, PREF=preference, FIXTURE=verified, MARKER=str(marker))
    rc, out = tool(HERE, "/bin/bash", at(HERE.parent, "locale-switch.sh"), "ja-JP")
    case("the switch requires permission to quit and reads back preference and project before success",
         rc == expected and marker.read_text().split() == writes and live.holder() is None, (rc, out, writes))
    shutil.rmtree(shadow, ignore_errors=True)
case("no switch signals a process or issues an unexpected AppleScript", not (tools / "unexpected").exists())
for args in (["-e", 'tell application "System Events" to count windows of process "UserNotificationCenter"',
              "-e", "return 0"], ["-", fixdir, "verify"]):
    done = subprocess.run([str(tools / "osascript"), *args], input=env["FIXTURE_SCRIPT"] + "\nreturn 0",
                          text=True, env=env, timeout=5)
    case("the AppleScript stub refuses extra commands and foreign input",
         done.returncode != 0 and (tools / "unexpected").is_file())
    (tools / "unexpected").unlink(missing_ok=True)

# ---- the real script: the last line ------------------------------------------------------------------
def wrapper(args, env_extra):
    env = dict(os.environ, **env_extra)
    done = subprocess.run(["/bin/bash", str(WRAPPER), *args], capture_output=True, text=True, env=env, timeout=120)
    return done.returncode, done.stdout.strip().splitlines()


for options in (["--from-evidence", ""], ["--from-evidence", "   "], ["--from-evidence"],
                ["--from-evidence="], ["--from-evidence", "saved", "--from-evidence", "again"],
                ["--from-evidence", "--no-push"], ["--from-evidenc", "saved"], ["--unknown"]):
    root, log, plan = fixture()
    plan["precheck"] = f"echo precheck >> {log} && false"
    path = log.parent / "plan.json"
    path.write_text(json.dumps(plan))
    rc, out = wrapper(["ko-KR", *options], {"LPM_CAMPAIGN_PLAN": str(path), "LPM_CAMPAIGN_REPO": str(root)})
    case(f"a bad replay argument cannot select live capture: {options}",
         rc == 1 and out[-1].startswith("RESULT: FAIL {") and not log.exists(), (rc, out[-2:]))
for joined in (False, True):
    root, log, plan = fixture()
    saved = saved_census(root, log)
    spell = [f"--from-evidence={saved}"] if joined else ["--from-evidence", saved]
    rc, out = wrapper(["ko-KR", "--no-push", *spell],
                      {"LPM_CAMPAIGN_PLAN": str(log.parent / "plan.json"), "LPM_CAMPAIGN_REPO": str(root)})
    case(f"replay never switches or prechecks a live app: {spell}",
         rc == 0 and log.exists() and log.read_text().splitlines()[0] == "census", (rc, out[-2:]))

rc, out = wrapper(["nonsense-locale"], {})
case("a bad locale ends on a FAIL line", rc == 1 and out and out[-1].startswith("RESULT: FAIL {"), (rc, out))
root, log, plan = fixture()
plan_path = log.parent / "plan.json"
rc, out = wrapper(["ko-KR", "--no-push"],
                  {"LPM_CAMPAIGN_PLAN": str(plan_path), "LPM_CAMPAIGN_REPO": str(root),
                   "LPM_LIVE_LOCK": str(Path(tempfile.mkdtemp()) / "lock")})
case("the script's last line is the PASS line and it exits 0", rc == 0 and out[-1].startswith("RESULT: PASS {")
     and json.loads(out[-1].split(" ", 2)[2])["pushed"] is False, (rc, out[-2:]))

# The final line is the unattended caller's only diagnostic. Never pass through arbitrary probe output.
probe = "REFUSED: census failed (2) -- is Logic Pro running? "
children = "Cannot read the accessibility children"
disabled = "Accessibility access is disabled for the probe"
for step, code, message, expected in (
        ("census", 2, probe + children, children),
        ("census", 2, probe + disabled, disabled),
        ("census", 2, probe + disabled + " PrivateProject", None),
        ("census", 2, probe + "Cannot establish the menu inventory", "Cannot establish the menu inventory"),
        ("census", 2, probe + children + " PrivateProject", None),
        ("census", 2, probe + children + "\nPrivateProject", None),
        ("census", 2, "REFUSED: PrivateProject", None),
        ("census", 1, probe + children, None),
        ("switch", 2, probe + children, None)):
    root, log, plan = fixture()
    plan["navigate"] = f"echo navigate >> {log}"
    plan[step] += f" && echo '{message}' >&2 && exit {code}"
    path = log.parent / "plan.json"
    path.write_text(json.dumps(plan), encoding="utf-8")
    rc, out = wrapper(["ko-KR", "--navigate", "--no-push"],
                      {"LPM_CAMPAIGN_PLAN": str(path), "LPM_CAMPAIGN_REPO": str(root),
                       "LPM_LIVE_LOCK": str(log.parent / "lock")})
    facts = json.loads(out[-1].split(" ", 2)[2])
    reason = f"`{step}` exited {code}" + (f" ({expected})" if expected else "")
    case(f"the final {step} refusal ({code}) includes only a known probe reason for {message!r}",
         rc == 1 and out[-1].startswith("RESULT: FAIL {") and facts.get("failed_step") == step
         and facts.get("reason") == reason and "PrivateProject" not in out[-1]
         and logged(log) == list(STEPS[:STEPS.index(step) + 1]) and facts.get("pushed") is False, out[-1])

rc, out = wrapper(["ko-KR"], {"LPM_CAMPAIGN_PLAN": str(root / "does-not-exist.json"), "LPM_CAMPAIGN_REPO": str(root)})
case("an engine that crashes still ends on a FAIL line", rc == 1 and out[-1].startswith("RESULT: FAIL {")
     and json.loads(out[-1].split(" ", 2)[2])["result"] == "FAIL", (rc, out[-3:]))
sh_source = WRAPPER.read_text(encoding="utf-8")
broken = sh_source.replace('"RESULT: FAIL {"*"}") exit "$rc" ;;', '"RESULT: NEVER {"*"}") exit "$rc" ;;')
case("MUTANT premise: the wrapper's fallback line exists", broken != sh_source)
tmp_wrapper = Path(tempfile.mkdtemp()) / "locale-campaign.sh"
tmp_wrapper.write_text(sh_source.replace('HERE=$(cd "$(dirname "$0")" && pwd)', f'HERE="{OBS}"').replace(
    'python3 "$HERE/locale_campaign.py" "$@" 2>&1 | tee "$LOG"', 'echo "no result line at all" | tee "$LOG"'),
    encoding="utf-8")
done = subprocess.run(["/bin/bash", str(tmp_wrapper), "ko-KR"], capture_output=True, text=True)
case("a wrapper whose engine prints no RESULT line supplies a FAIL one",
     done.stdout.strip().splitlines()[-1].startswith("RESULT: FAIL {") and done.returncode == 1, done.stdout)

# ---- the runbook and the CI list agree with the checks the script runs ---------------------------------
ci = (HERE.parent / ".github/workflows/ci.yml").read_text(encoding="utf-8")
listed = subprocess.run(["/bin/bash", str(OBS / "locale-checks.sh"), "--list"], capture_output=True, text=True).stdout.split("\n")
for command in filter(None, listed):
    path = command.split("python3 ", 1)[1].split(" ")[0]
    case(f"CI also runs {path}", path in ci, command)
runbook = (HERE.parent / "docs/locale/CAMPAIGN-RUNBOOK.md")
case("the runbook exists and names the one command", runbook.exists()
     and "Scripts/observations/locale-campaign.sh" in runbook.read_text(encoding="utf-8"))

if failures:
    for line in failures:
        print(f"FAIL {line}")
    sys.exit(1)
print(f"{ran[0]} case(s) pass: the campaign runs in order, stops at the first failure, commits only after "
      f"its checks, pushes only after the preflight, and always ends on a RESULT line")
