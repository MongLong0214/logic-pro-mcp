#!/usr/bin/env python3
"""The launchd trigger: what the agent writes, what it does on drift, and that it never starts while Logic is busy.

Nothing here touches launchd, Logic, remote services or Buzz: the agent takes its collaborators (lock, runner, poster) as
arguments, and `install(load=False)` only writes a file. Each guard is shown with a MUTANT: the source with the
line that enforces it neutralised, run through the same scenario, which must then go wrong.
"""
import importlib.util
import json
import os
import plistlib
import subprocess
import sys
import tempfile
from pathlib import Path

HERE = Path(__file__).resolve().parent
OBS = HERE / "observations"
SOURCE = OBS / "drift_agent.py"
ran, failures = [0], []


def case(name, condition, detail=""):
    ran[0] += 1
    if not condition:
        failures.append(f"{name}: {detail}")


def load(name, source=None):
    spec = importlib.util.spec_from_file_location(name, SOURCE)
    module = importlib.util.module_from_spec(spec)
    sys.modules[name] = module
    if source is None:
        spec.loader.exec_module(module)
    else:
        module.__file__ = str(SOURCE)
        exec(compile(source, str(SOURCE), "exec"), module.__dict__)
    return module


def mutated(old, new, name):
    text = SOURCE.read_text(encoding="utf-8")
    if text.count(old) != 1:
        raise SystemExit(f"mutant {name}: {old[:70]!r} occurs {text.count(old)} time(s), not once")
    return load(name, text.replace(old, new))


os.environ["LPM_LIVE_LOCK"] = str(Path(tempfile.mkdtemp()) / "lock")
agent = load("drift_agent_under_test")
live = agent.live_lock
DECLARED = {"version": "98.7", "build": "65432"}
RELEASE = {"version": "13.0.1", "build": "7900"}
CELLS = dict(current=8, superseded=0, unknown_version=0, unverified=0, derived=2, unmeasured=0,
             retired=0, not_measured_on_current=2)


def passed(locale, **changes):
    data = dict(locale=locale, commit="a" * 40, logic=RELEASE, mode="live-navigation", cells=CELLS,
                holds={}, navigation_gaps=[], pushed=False, result="PASS")
    return "RESULT: PASS " + json.dumps(dict(data, **changes))


class Spy:
    def __init__(self):
        self.ran, self.posted = [], []

    def runner(self, work, out):
        self.ran.append(work["branch"])
        return [passed(loc, logic={"version": "13.1", "build": "7900"}) for loc in agent.LOCALES]

    def poster(self, argv, env):
        self.posted.append((argv, env))


# ---- the plist ---------------------------------------------------------------------------------------
doc = plistlib.loads(agent.plist_text("/repo", "/usr/bin/python3").encode("utf-8"))
case("the agent runs `--agent` hourly and when Logic's Info.plist changes",
     doc["ProgramArguments"][-1] == "--agent" and doc["StartInterval"] == 3600
     and doc["WatchPaths"] == ["/Applications/Logic Pro.app/Contents/Info.plist"], doc)
case("it does not start at load (a login must not drive Logic)", doc["RunAtLoad"] is False)
with tempfile.TemporaryDirectory() as tmp:
    target = Path(tmp) / "agent.plist"
    commands = agent.install("/repo", str(target), load=False)
    case("install writes the plist and names the launchctl bootstrap it would run",
         target.exists() and commands[1][:2] == ["launchctl", "bootstrap"] and str(target) in commands[1], commands)

# ---- no drift ----------------------------------------------------------------------------------------
spy, lines = Spy(), []
rc = agent.agent(DECLARED, ("98.7", "65432"), out=lines.append, runner=spy.runner, poster=spy.poster)
case("no drift: nothing runs and nothing is posted", rc == 0 and spy.ran == [] and spy.posted == [], lines)
rc = agent.agent(DECLARED, None, out=lines.append, runner=spy.runner, poster=spy.poster)
case("no Logic installed: nothing to compare, nothing runs", rc == 0 and spy.ran == [])

# ---- the dry run on a faked drift ---------------------------------------------------------------------
spy, lines = Spy(), []
rc = agent.agent(DECLARED, agent.parse_fake("13.1:7900"), dry_run=True, out=lines.append, runner=spy.runner,
                 poster=spy.poster)
text = "\n".join(lines)
case("a faked drift is detected and the dry run executes nothing", rc == 0 and spy.ran == [] and spy.posted == [], text)
case("it names a NEW branch, in its own worktree", "drift/logic-13.1-7900" in text and "worktree add -B" in text
     and "origin/main" in text, text)
case("it bumps the declaration, then re-ingests the canon, in that order",
     text.index("--bump 13.1 7900") < text.index("logic_canon.py build") < text.index("campaign:en-US"), text)
case("all ten locales are campaigned through the Aqua tmux gate",
     all(f"campaign:{l}" in text for l in agent.LOCALES) and text.count("tmux -L logic-aqua new-window -d -t gate") == 10, text)
case("a complete sweep returns to the runbook language", agent.LOCALES[-1] == "ko-KR")
case("the live lock is handed down to each campaign", text.count("LPM_LIVE_LOCK_INHERITED=") == 10)
case("it uploads LFS objects before it pushes", text.index("git lfs push origin HEAD") < text.index("git push -u origin HEAD"))
case("the Buzz post is the documented one",
     "BUZZ_IDENTITY=cto-logic-pro-mcp buzz messages send --channel 6dcb2a67-b130-4c3c-8280-c32756a1c26a --content" in text, text)

# The stubbed launcher exposes a real shell PID. The command must not start until the PID is acknowledged.
with tempfile.TemporaryDirectory() as gate_dir:
    gate = agent.gate_command("echo captured; exit 10", "isolated", gate_dir)
    original_run, original_alive = agent.subprocess.run, agent.live_lock.exclusive.pid_alive
    children = []
    def launch(args, **_kwargs):
        child = subprocess.Popen(["/bin/bash", "-c", args[-1]], start_new_session=True)
        children.append(child)
        return subprocess.CompletedProcess(args, 0, str(child.pid), "")
    assert live.acquire("detached campaign")
    agent.subprocess.run = launch
    agent.live_lock.exclusive.pid_alive = lambda pid: children[-1].pid == pid and children[-1].poll() is None
    try:
        finished = agent.run_gate(gate)
    finally:
        agent.subprocess.run = original_run
        agent.live_lock.exclusive.pid_alive = original_alive
        live.release()
    case("the owner waits through detached work and keeps the actual exit and log",
         finished and children[0].returncode == 0 and Path(gate["exit"]).read_text().strip() == "10"
         and Path(gate["log"]).read_text().strip() == "captured")
    Path(gate["exit"] + ".start").write_text("unacknowledged", encoding="utf-8")
    cmd = agent.shlex.split(gate["send"])[-1]
    case("a stale launch cannot begin work after a failed send", subprocess.run(["/bin/bash", "-c", cmd]).returncode != 0)

assert live.acquire("drift")
with subprocess.Popen(["sleep", "10"], start_new_session=True) as pane:
    try:
        assert live.delegate(pane.pid)
        info = live.exclusive.read_lock(alive=lambda pid: pid == pane.pid)
        case("a detached pane outliving the agent prevents both stale recovery and early release",
             not info["stale"] and not live.exclusive.release(live._taken[live.lock_path()])["released"])
        case("a living process group also prevents stale recovery",
             not live.exclusive.read_lock(alive=lambda pid: False)["stale"])
    finally:
        pane.terminate()
        pane.wait()
        case("a lease is recoverable once both processes are gone",
             live.exclusive.read_lock(alive=lambda pid: False)["stale"])
        live.release()

with tempfile.TemporaryDirectory() as scratch:
    guard = Path(scratch) / "active"
    guard.touch()
    with subprocess.Popen(["/bin/bash", "-c", 'while test -e "$1"; do sleep 0.05; done & read -r ready',
                           "pane", str(guard)], stdin=subprocess.PIPE, start_new_session=True) as pane:
        try:
            assert live.acquire("guarded work") and live.delegate(pane.pid)
            pane.communicate(b"go\n", timeout=3)
            case("losing the pane while its worker is alive cannot free the live lease",
                 live.exclusive.pane_alive(pane.pid) is True and
                 not live.exclusive.release(live._taken[live.lock_path()])["released"])
        finally:
            guard.unlink()
            for _ in range(100):
                if live.exclusive.pane_alive(pane.pid) is False:
                    break
                agent.time.sleep(0.05)
            case("the lease can be released after the orphan finishes", live.release())

# ---- a real run: lock, runner, post -------------------------------------------------------------------
spy, lines = Spy(), []
rc = agent.agent(DECLARED, ("13.1", "7900"), out=lines.append, runner=spy.runner, poster=spy.poster)
case("drift: the plan runs once and the RESULT lines are posted to the channel",
     rc == 0 and spy.ran == ["drift/logic-13.1-7900"] and len(spy.posted) == 1
     and spy.posted[0][0][4] == agent.BUZZ_CHANNEL and spy.posted[0][1] == {"BUZZ_IDENTITY": "cto-logic-pro-mcp"}
     and spy.posted[0][0][-1].count("RESULT: PASS") == 10, (rc, spy.ran, spy.posted[:1]))
case("the lock is released afterwards", live.holder() is None, live.holder())

taken = live.exclusive.acquire("trusted verifier")
try:
    spy = Spy()
    rc = agent.agent(DECLARED, ("13.1", "7900"), out=lambda _l: None, runner=spy.runner, poster=spy.poster)
    case("a verifier file excludes every campaign and is never renamed",
         rc == 10 and not spy.ran and live.exclusive.read_lock()["holder"] == taken["holder"])
finally:
    live.exclusive.release(taken)
Path(live.lock_path()).write_text("", encoding="utf-8")
case("an incomplete exclusive-create cannot be mistaken for a dead owner",
     not live.acquire("concurrent") and Path(live.lock_path()).read_text(encoding="utf-8") == "")
Path(live.lock_path()).unlink()
saved_lock = os.environ.pop("LPM_LIVE_LOCK")
case("an unconfigured campaign cannot drive Logic", not live.acquire("orphan"))
os.environ["LPM_LIVE_LOCK"] = saved_lock
case("the agent retains the verifier's absolute path across launchd and tmux",
     plistlib.loads(agent.plist_text().encode())["EnvironmentVariables"]["LPM_LIVE_LOCK"] == saved_lock
     and text.count(f"LPM_LIVE_LOCK={saved_lock}") == 10)

holder = subprocess.Popen(["sleep", "30"])
try:
    assert live.acquire("another live run", pid=holder.pid)
    spy, lines = Spy(), []
    rc = agent.agent(DECLARED, ("13.1", "7900"), out=lines.append, runner=spy.runner, poster=spy.poster)
    case("another live run holds Logic: the agent defers (10), touches nothing, posts nothing",
         rc == 10 and spy.ran == [] and spy.posted == [] and "another live run" in "\n".join(lines), (rc, lines))
    rc = agent.agent(DECLARED, ("13.1", "7900"), dry_run=True, out=lines.append)
    case("even a dry run says the lock is held and that a real run would defer",
         rc == 10 and any("would defer" in l for l in lines), lines)
    m = mutated('    if not lock.acquire("logic-build-drift", wait=0):\n', "    if False:\n", "mut_agent_no_lock")
    spy = Spy()
    m.agent(DECLARED, ("13.1", "7900"), out=lambda _l: None, runner=spy.runner, poster=spy.poster, lock=live)
    case("MUTANT: without the lock check the agent drives Logic while another run holds it", spy.ran != [])
finally:
    live.release(pid=holder.pid)
    holder.kill()
    holder.wait()

m = mutated("    if tuple(installed_now) == target:\n", "    if False:\n", "mut_agent_no_drift_check")
spy = Spy()
m.agent(DECLARED, ("98.7", "65432"), out=lambda _l: None, runner=spy.runner, poster=spy.poster)
case("MUTANT: without the drift comparison it campaigns every hour", spy.ran != [])

# ---- the declaration bump ----------------------------------------------------------------------------
swift = 'enum P {\n    static let currentLogicVersion = "98.7"\n    static let currentLogicBuild = "65432"\n}\n'
bumped = agent.bump_declaration(swift, "13.1", "7900")
case("the bump sets both lines and nothing else",
     'currentLogicVersion = "13.1"' in bumped and 'currentLogicBuild = "7900"' in bumped and bumped.count("\n") == swift.count("\n"))
for broken in (swift.replace("    static let currentLogicBuild", "    static let other"), swift + swift):
    try:
        agent.bump_declaration(broken, "13.1", "7900")
        refused = False
    except ValueError:
        refused = True
    case("a declaration found zero or two times is refused", refused)
try:
    agent.parse_fake("13.1")
    refused = False
except ValueError:
    refused = True
case("--fake-installed wants VERSION:BUILD", refused)

# ---- the CLI ------------------------------------------------------------------------------------------
done = subprocess.run([sys.executable, str(HERE / "logic-build-drift.py"), "--agent", "--dry-run", "--fake-installed", "99.0:1"],
                      capture_output=True, text=True, env=dict(os.environ))
case("logic-build-drift.py --agent --dry-run --fake-installed shows the plan", done.returncode == 0
     and "DRIFT" in done.stdout and "drift/logic-99.0-1" in done.stdout, done.stdout[:300] + done.stderr[:300])
inherited = (OBS / "locale_campaign.py").read_text(encoding="utf-8")
case("a campaign accepts the lock its parent agent holds", "LPM_LIVE_LOCK_INHERITED" in inherited)

# The drift branch is only answered once its pull request exists: the step after the push opens it.
work = agent.plan(("13.0.1", "7900"), str(HERE.parent))
names = [step["step"] for step in work["steps"]]
case("the plan opens the pull request right after the push", names[-2:] == ["push", "pr"], names[-2:])
pr_step = work["steps"][-1]
case("the pull request body is a file CI's body check can read",
     "--body-file" in pr_step["run"] and pr_step["body"].endswith("pr-body.md"), pr_step["run"])
cited = ("logic-canon:" + "//strings/x/en/y#value", "Some Value")  # split so the tree scan does not take it
body = agent.pr_body(['RESULT: PASS {"locale":"en-US"}'], cited, work["branch"])
case("the pull request body carries every RESULT line and a citation with its value",
     'RESULT: PASS {"locale":"en-US"}' in body and cited[0] in body and "\nSome Value\n" in body, body)

# ---- publication: the real body checker, a stubbed gh, exit status and resume ------------------------
REPO_ROOT = HERE.parent
RECORD = next(rel for rel in sorted(p.relative_to(REPO_ROOT).as_posix() for p in (REPO_ROOT / "docs" / "observations").glob("*.json"))
              if next(agent.citations_in(json.loads((REPO_ROOT / rel).read_text(encoding="utf-8"))), None))


class FakeRun:
    """`subprocess.run` for open_pr: git answers from a script, gh is recorded, the checker runs for real."""

    def __init__(self, gh_create=0, checker=None, existing="", head="abc", remote="abc", preflight=0):
        self.preflight = preflight
        self.calls, self.gh_create, self.checker, self.existing = [], gh_create, checker, existing
        self.head, self.remote = head, remote

    def __call__(self, argv, **kw):
        self.calls.append(argv)
        done = lambda rc=0, out="", err="": subprocess.CompletedProcess(argv, rc, out, err)
        if argv[0] == agent.campaign.PREFLIGHT:
            return done(self.preflight)
        if argv[0] == "git":
            if "merge-base" in argv:
                return done(out="base")
            if "status" in argv:
                return done()
            if "--abbrev-ref" in argv:
                return done(out="drift/logic-13.0.1-7900\n")
            if "diff" in argv:
                return done(out=RECORD + "\n")
            if "ls-remote" in argv:
                return done(out=f"{self.remote}\trefs/heads/x\n")
            if "rev-parse" in argv:
                return done(out=self.head + "\n")
        if argv[:3] == ["gh", "pr", "list"]:
            self.listed = argv
            return done(out=self.existing)
        if argv[:3] == ["gh", "pr", "create"]:
            if self.gh_create is None:
                raise FileNotFoundError("gh")
            return done(rc=self.gh_create, err="" if self.gh_create == 0 else "gh: boom")
        if "check-canon-citations.py" in " ".join(argv) and self.checker is not None:
            return done(rc=self.checker)
        return real_run(argv, **kw)


real_run = subprocess.run


def publish(fake, logs=None):
    with tempfile.TemporaryDirectory() as tmp:
        step = {"step": "pr", "cwd": str(REPO_ROOT), "body": os.path.join(tmp, "pr-body.md"), "title": "t",
                "branch": "drift/logic-13.0.1-7900"}
        work = {"steps": [step], "branch": "drift/logic-13.0.1-7900"}
        agent.subprocess.run = fake
        try:
            results = agent.run_plan(work, lambda _l: None)
        finally:
            agent.subprocess.run = real_run
        return work, results


fake = FakeRun()
work, results = publish(fake)
created = [c for c in fake.calls if c[:3] == ["gh", "pr", "create"]]
case("the generated body passes the real citation checker and the pull request is created",
     not work.get("unpublished") and len(created) == 1, (results, fake.calls[-3:]))
fake = FakeRun(preflight=1)
work, results = publish(fake)
case("even a PR retry reruns the public preflight on the exact publication head",
     work.get("unpublished") and any(c[-2:] == ["base", "abc"] for c in fake.calls)
     and not any(c[0] == "gh" for c in fake.calls), fake.calls)
fake = FakeRun(checker=1)
work, results = publish(fake)
case("a checker failure with no output still fails publication and opens no pull request",
     work.get("unpublished") and not any(c[:3] == ["gh", "pr", "create"] for c in fake.calls)
     and "exited 1" in results[-1], results)
work, results = publish(FakeRun(gh_create=1))
case("a gh failure fails publication", work.get("unpublished") and "gh: boom" in results[-1], results)
work, results = publish(FakeRun(gh_create=None))
case("a missing gh fails publication instead of raising", work.get("unpublished"), results)
fake = FakeRun(existing="https://github.com/o/r/pull/1\n")
work, results = publish(fake)
case("an open pull request for the branch is recognised, not opened twice",
     not work.get("unpublished") and not any(c[:3] == ["gh", "pr", "create"] for c in fake.calls), fake.calls)
case("the PR lookup is constrained to the planned head, base main and the pushed commit",
     fake.listed[fake.listed.index("--head") + 1] == "drift/logic-13.0.1-7900"
     and fake.listed[fake.listed.index("--base") + 1] == "main" and 'headRefOid == "abc"' in fake.listed[-1], fake.listed)


class Unpublished(Spy):
    def runner(self, work, out):
        work["unpublished"] = True
        return super().runner(work, out)


rc = agent.agent(DECLARED, ("13.1", "7900"), out=lambda _l: None, runner=Unpublished().runner, poster=lambda a, e: None)
case("an unpublished run exits non-zero", rc == 1, rc)

# Resume: a real worktree on the planned branch, a real "origin", and logged campaign results.
with tempfile.TemporaryDirectory() as tmp:
    saved = agent.WORKTREES
    agent.WORKTREES = tmp
    try:
        work = agent.plan(("13.0.1", "7900"), str(REPO_ROOT))
    finally:
        agent.WORKTREES = saved
    tree, origin = work["worktree"], os.path.join(tmp, "origin.git")
    g = lambda *a: real_run(["git", "-C", tree, "-c", "user.email=a@b", "-c", "user.name=a", *a],
                            capture_output=True, text=True, check=True).stdout.strip()
    real_run(["git", "init", "-q", "--bare", origin], check=True)
    real_run(["git", "init", "-q", "-b", work["branch"], tree], check=True)
    g("remote", "add", "origin", origin)
    g("commit", "-q", "--allow-empty", "-m", "declare")
    steps = [s for s in work["steps"] if "gate" in s]
    gates = [s["gate"] for s in steps]
    os.makedirs(os.path.dirname(gates[0]["log"]))
    docs = Path(tree, "docs")
    (docs / "locale").mkdir(parents=True)
    (docs / "observations/evidence").mkdir(parents=True)
    plan = {"steps": [{"id": "setup", "surface": "system.midi"}]}
    (Path(tree) / "Scripts/observations").mkdir(parents=True)
    (Path(tree) / "Scripts/observations/nav-plan.json").write_text(json.dumps(plan), encoding="utf-8")
    Path(tree + ".logs/declared").write_text(g("rev-parse", "HEAD"), encoding="utf-8")
    proof = {key: {} for key in ("coverage", "coverage_records", "coverage_record_sha256",
                                "coverage_logic_version", "coverage_logic_build")}
    projection = dict(logic=RELEASE, canon_logic=RELEASE, currency={loc: CELLS for loc in agent.LOCALES},
                      labels={str(n): proof for n in range(8)})
    projection["labels"].update({f"derived-{n}": {"coverage": {l: "derived" for l in agent.LOCALES}}
                                 for n in range(2)})
    (docs / "locale/ui-labels.json").write_text(json.dumps(projection), encoding="utf-8")
    (docs / "locale/holds.json").write_text('{"schema":1,"holds":{}}', encoding="utf-8")
    commits = []
    for i, gate in enumerate(gates):
        loc = agent.LOCALES[i]
        for surface, kind in (("arrange-menus", "navigation-free"), ("system-midi-navigated", "navigation")):
            record = dict(host=dict(RELEASE, locale=loc, process=f"{i:064x}"), observations=[{"rows": 1}],
                          evidence=[f"evidence/day-{loc}-{kind}.census.jsonl"])
            raw = docs / "observations" / record["evidence"][0]
            census = dict(host=record["host"], kind=kind, census=[{"surface": "arrange.menus", "role": "AXMenuItem"},
                                                                 {"surface": "arrange.window", "role": "AXWindow"}])
            if kind == "navigation":
                census["census"] = [{"surface": "system.midi", "role": "AXButton", "step": "setup", "path": "AXButton"}]
                census["steps"] = [dict(plan["steps"][0], status="OPENED", rows=1,
                                        restored=True, project_untouched=True)]
            raw.write_text(agent.census_evidence.dumps(census), encoding="utf-8")
            path = docs / "observations" / f"day-{loc}-{surface}-census.json"
            path.write_text(json.dumps(record), encoding="utf-8")
        proof["coverage"][loc] = "measured"
        proof["coverage_records"][loc] = path.stem
        proof["coverage_record_sha256"][loc] = agent.locale_labels.record_facts(path.stem, str(path.parent))["sha256"]
        proof["coverage_logic_version"][loc] = RELEASE["version"]
        proof["coverage_logic_build"][loc] = RELEASE["build"]
        (docs / "locale/ui-labels.json").write_text(json.dumps(projection), encoding="utf-8")
        g("add", "docs", "Scripts")
        Path(gate["exit"] + ".before").write_text(g("rev-parse", "HEAD"), encoding="utf-8")
        g("commit", "-q", "-m", loc)
        commits.append(g("rev-parse", "HEAD"))
        Path(gate["exit"]).write_text("0\n", encoding="utf-8")
        Path(gate["log"]).write_text("noise\n" + passed(loc, commit=commits[-1] if i < 9 else "0" * 40) + "\n",
                                     encoding="utf-8")
    case("every campaign logged, the push not landed: the next run resumes the push", agent.pending(work) == "unpushed")
    resumed = agent.resume(work, "unpushed")
    case("a rejected saved result must run again before an unpushed branch can publish",
         [s_["step"] for s_ in resumed["steps"]] == [steps[-1]["step"], "push", "pr"], resumed["steps"])
    case("a saved PASS whose commit is not on the branch is not verified",
         "NOT fully verified: 9/10" in agent.verdict(resumed["logged"], "13.0.1 (7900)")
         and resumed["logged"][0].startswith("RESULT: PASS"), resumed["logged"][-1])
    last, loc = steps[-1], agent.LOCALES[-1]
    last_log, last_exit = Path(last["gate"]["log"]), Path(last["gate"]["exit"])
    good = passed(loc, commit=commits[-1])
    pushed = agent.resume(work, "pushed")
    results = agent.run_plan(pushed, lambda _l: None)
    case("a rejected saved result also blocks a PR-only retry",
         pushed.get("unpublished") and results[-1].startswith("RESULT: FAIL"))
    failure = agent.campaign.result_line("FAIL", dict(locale=loc, failed_step="switch", reason="another project"))
    last_log.write_text(failure, encoding="utf-8")
    case("a failed switch keeps its diagnosis", agent.checked_result(work, last) == failure)
    last_log.write_text(good, encoding="utf-8")
    before_gate = Path(last["gate"]["exit"] + ".before")
    before_gate.write_text(commits[-1], encoding="utf-8")
    case("replaying the current HEAD without creating a new commit cannot pass",
         agent.checked_result(work, last, fresh=True).startswith("RESULT: FAIL"))
    before_gate.write_text(commits[-2], encoding="utf-8")
    case("the last campaign proves a live pass on its own commit",
         agent.checked_result(work, last, fresh=True) == good)
    hold = passed(loc, commit=commits[-1], result="HOLD", holds={"changed": 1}).replace("RESULT: PASS", "RESULT: HOLD")
    for invalid, code in ((hold, "0"), (hold.replace(loc, agent.LOCALES[0]), "10"), (hold, "10")):
        last_log.write_text(invalid, encoding="utf-8")
        last_exit.write_text(code, encoding="utf-8")
        case("wrong exit, locale or ledger cannot authorize a HOLD",
             agent.checked_result(work, last).startswith("RESULT: FAIL"))
    last_log.write_text(good, encoding="utf-8")
    last_exit.write_text("0", encoding="utf-8")
    for name, filename, change in (
        ("a later hold", "holds.json", lambda doc: doc["holds"].update({loc: {"changed": {"x": {}}}})),
        ("a lost binding with unchanged totals", "ui-labels.json",
         lambda doc: doc["labels"]["0"]["coverage"].update({loc: "unmeasured"})),
        ("a stale hash with unchanged totals", "ui-labels.json",
         lambda doc: doc["labels"]["0"]["coverage_record_sha256"].update({loc: "0" * 64})),
    ):
        file = docs / "locale" / filename
        value = json.loads(file.read_text(encoding="utf-8"))
        change(value)
        file.write_text(json.dumps(value), encoding="utf-8")
        g("commit", "-qam", name)
        case(f"publication rechecks {name} on the final commit",
             agent.checked_result(work, last).startswith("RESULT: FAIL"))
        g("restore", "--source", commits[-1], "--", str(file))
        g("commit", "-qam", "restore")
    original = raw.read_text(encoding="utf-8")
    for broken in (original.splitlines()[0], original.replace(loc, agent.LOCALES[0]), original.replace("7900", "7999"),
                   original.replace("AXButton", "AXWindow")):
        raw.write_text(broken, encoding="utf-8")
        case("a changed or truncated census invalidates a saved PASS",
             agent.checked_result(work, last).startswith("RESULT: FAIL"), broken)
    raw.write_text(original, encoding="utf-8")
    case("an earlier commit counts for resume only, not a fresh campaign",
         agent.checked_result(work, steps[0], fresh=True).startswith("RESULT: FAIL"))
    for why, line, code in (
        ("failed gate", good, "1"),
        ("missing exit", good, None),
        ("different locale in this gate", passed(agent.LOCALES[0], commit=commits[0]), "0"),
        ("another locale's commit", passed(loc, commit=commits[0]), "0"),
        ("cells contradict the committed projection", passed(loc, commit=commits[-1], cells=dict(CELLS, current=80)), "0"),
        ("a symbolic ref instead of a commit", passed(loc, commit="HEAD"), "0"),
        ("invalid JSON type", "RESULT: PASS []", "0"),
    ):
        last_log.write_text(line, encoding="utf-8")
        if code is None:
            last_exit.unlink()
        else:
            last_exit.write_text(code, encoding="utf-8")
        for fresh_gate in (True, False):
            case(f"{why} cannot pass (fresh={fresh_gate})",
                 agent.checked_result(work, last, fresh=fresh_gate).startswith("RESULT: FAIL"))
    last_log.write_text(good, encoding="utf-8")
    fresh = dict(work, steps=[dict(last, gate=dict(last["gate"], send="false"))])
    results = agent.run_plan(fresh, lambda _l: None)
    case("a failed Aqua launch never consumes a previous successful log or waits for a missing runner",
         fresh.get("unpublished") and results[0].startswith("RESULT: FAIL") and not last_log.exists())
    retry = agent.resume(work, "incomplete")
    case("the next run keeps its worktree and resumes only the missing gate",
         agent.pending(work) == "incomplete"
         and [s["step"] for s in retry["steps"]] == [last["step"], "push", "pr"])
    last_log.write_text(good, encoding="utf-8")
    last_exit.write_text("0", encoding="utf-8")
    before_gate.write_text(commits[-2], encoding="utf-8")
    g("push", "-q", "origin", work["branch"])
    case("a pushed branch resumes at the pull request", agent.pending(work) == "pushed"
         and [s_["step"] for s_ in agent.resume(work)["steps"]] == ["pr"])
    before_gate.unlink()
    try:
        for response, state in (("[]", "incomplete"), ("[{}]", "pushed"), ("", "pushed")):
            def list_pr(argv, **kwargs):
                if argv[:3] == ["gh", "pr", "list"]:
                    return subprocess.CompletedProcess(argv, 0, response, "")
                return real_run(argv, **kwargs)
            agent.subprocess.run = list_pr
            case("legacy proof is recollected only if the pushed branch lacks a PR", agent.pending(work) == state)
    finally:
        agent.subprocess.run = real_run
        before_gate.write_text(commits[-2], encoding="utf-8")
    g("checkout", "-q", "-b", "elsewhere")
    case("another branch checked out in the worktree is not resumed", agent.pending(work) is None)
    g("checkout", "-q", work["branch"])

    fake_push = dict(work, steps=[dict(step, run="touch should-not-push") for step in work["steps"] if step["step"] == "push"])
    saved_first, saved_preflight = agent.first_citation, agent.campaign.PREFLIGHT
    agent.first_citation, agent.campaign.PREFLIGHT = lambda _tree: cited, "false"
    g("branch", "origin/main", "HEAD")
    try:
        refused = agent.run_plan(fake_push, lambda _l: None)
    finally:
        agent.first_citation, agent.campaign.PREFLIGHT = saved_first, saved_preflight
    case("a refused preflight blocks the agent's push and leaves the commits local",
         fake_push.get("unpublished") and not Path(tree, "should-not-push").exists()
         and "preflight" in refused[-1] and g("rev-parse", "HEAD"))
    # File a genuine partial result in the same temporary repository, with a matching parent and exit.
    g("checkout", "-q", "-b", "held", commits[-2])
    g("checkout", commits[-1], "--", "docs")
    (docs / "locale/holds.json").write_text(json.dumps({
        "schema": 1, "holds": {loc: {"changed": {"x": {}}}}}), encoding="utf-8")
    g("commit", "-qam", "held reading")
    held = hold.replace(commits[-1], g("rev-parse", "HEAD"))
    last_log.write_text(held, encoding="utf-8")
    last_exit.write_text("10", encoding="utf-8")
    case("a HOLD with matching saved readings remains publishable",
         agent.checked_result(work, last, fresh=True) == agent.checked_result(work, last) == held)
    path.unlink()
    menu = docs / "observations" / f"day-{loc}-arrange-menus-census.json"
    proof["coverage_records"][loc] = menu.stem
    proof["coverage_record_sha256"][loc] = agent.locale_labels.record_facts(menu.stem, str(menu.parent))["sha256"]
    (docs / "locale/ui-labels.json").write_text(json.dumps(projection), encoding="utf-8")
    census["census"] = []
    census["steps"] = [dict(plan["steps"][0], status="UNRESOLVED", rows=0)]
    raw.write_text(agent.census_evidence.dumps(census), encoding="utf-8")
    g("commit", "--amend", "-qam", "all steps unresolved")
    no_rows = agent.campaign.result_line("HOLD", dict(json.loads(hold.split(" ", 2)[2]),
                                                      commit=g("rev-parse", "HEAD"), navigation_gaps=["setup"]))
    last_log.write_text(no_rows, encoding="utf-8")
    case("no resolved step still preserves an honest HOLD without a surface record",
         agent.checked_result(work, last, fresh=True) == no_rows)
    g("checkout", "-q", work["branch"])

    # No citable evidence: nothing is pushed, the run fails, and the tree is dropped so a retry starts over.
    fresh = dict(work, steps=[s_ for s_ in work["steps"] if s_["step"] == "push"], repo=tree)
    saved_first = agent.first_citation
    agent.first_citation = lambda _tree: None
    try:
        out = agent.run_plan(fresh, lambda _l: None)
    finally:
        agent.first_citation = saved_first
    case("no citable evidence: nothing is pushed and the run is unpublished",
         fresh.get("unpublished") and "nothing was pushed" in out[-1], out)

    # The gate's logs sit outside the checkout, so a campaign's clean check passes on a fresh tree ...
with tempfile.TemporaryDirectory() as tmp:
    saved = agent.WORKTREES
    agent.WORKTREES = tmp
    try:
        work = agent.plan(("13.0.1", "7900"), str(REPO_ROOT))
    finally:
        agent.WORKTREES = saved
    gates = [s_["gate"] for s_ in work["steps"] if "gate" in s_]
    os.makedirs(os.path.dirname(gates[0]["log"]))
    case("every gate artefact is outside the drift worktree",
         all(not os.path.abspath(g_[k]).startswith(work["worktree"] + os.sep) for g_ in gates for k in ("log", "exit"))
         and not work["steps"][-1]["body"].startswith(work["worktree"] + os.sep), gates[0])
    tree = work["worktree"]
    real_run(["git", "init", "-q", tree], check=True)
    real_run(["git", "-C", tree, "-c", "user.email=a@b", "-c", "user.name=a", "commit", "-q", "--allow-empty", "-m", "x"], check=True)
    Path(gates[1]["log"]).write_text("log", encoding="utf-8")
    Path(gates[1]["exit"]).write_text("0", encoding="utf-8")
    status = lambda: real_run(["git", "status", "--porcelain"], cwd=tree, capture_output=True, text=True).stdout
    case("with the gate's logs written, the campaign's clean check sees a clean tree", status() == "", status())
    Path(tree, "unrelated.txt").write_text("x", encoding="utf-8")
    case("an unrelated change in the tree is still refused by that check", status() != "", status())

# "Verified" is said only with all ten locales measured and passing on the declared build.
nine = [passed(loc) for loc in agent.LOCALES[:9]]
case("nine of ten locales is not full verification", "NOT fully verified: 9/10" in agent.verdict(nine, "13.0.1 (7900)")
     and agent.LOCALES[9] in agent.verdict(nine, "13.0.1 (7900)"), agent.verdict(nine, "13.0.1 (7900)"))
held = nine + ['RESULT: HOLD {"locale":"%s"}' % agent.LOCALES[9]]
case("a HOLD is not a pass", "NOT fully verified" in agent.verdict(held, "13.0.1 (7900)"))
ten = nine + [passed(agent.LOCALES[9])]
case("ten campaigns report separate live and canon coverage",
     "all 10 locales PASS, 80 cells measured live, 20 derived" in agent.verdict(ten, "13.0.1 (7900)"))
for bad in ({"result": "FAIL"}, {"logic": dict(RELEASE, build="7999")}, {"logic": dict(RELEASE, version="13.1")},
            {"mode": "replay"}, {"mode": "dry-run"}, {"mode": "live"}, {"holds": {"changed": 3}},
            {"navigation_gaps": ["save_as"]}, {"commit": "HEAD"}, {"failed_step": "switch"}, {"cells": {}}, {"cells": dict(CELLS, current=0)},
            {"cells": dict(CELLS, unmeasured=1, derived=1)}):
    case(f"invalid campaign cannot complete the set: {bad}",
         "NOT fully verified: 9/10" in agent.verdict(nine + [passed(agent.LOCALES[-1], **bad)], "13.0.1 (7900)"))
case("a PASS and a HOLD for one locale conflict",
     "NOT fully verified: 9/10" in agent.verdict(ten + held[-1:], "13.0.1 (7900)"))
case("ten locale names with no evidence prove nothing",
     "NOT fully verified: 0/10" in agent.verdict(['RESULT: PASS {"locale":"%s"}' % l for l in agent.LOCALES],
                                                 "13.0.1 (7900)"))
case("the pull request body carries the verdict", "NOT fully verified: 9/10" in agent.pr_body(nine, None, "drift/logic-13.0.1-7900"))

if failures:
    for line in failures:
        print(f"FAIL {line}")
    sys.exit(1)
print(f"{ran[0]} case(s) pass: the agent answers a drift on its own branch, never while Logic is busy")
