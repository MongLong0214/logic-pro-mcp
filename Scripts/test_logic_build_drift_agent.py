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
case("the upload and push both name the validated commit",
     text.index("git lfs push origin CHECKED_COMMIT") < text.index("git push origin CHECKED_COMMIT:refs/heads/drift/"))
case("a production gate cannot inherit campaign substitutions from tmux",
     all(text.count("-u " + name) == 10 for name in ("LPM_CAMPAIGN_PLAN", "LPM_CAMPAIGN_REPO", "LPM_PREFLIGHT")))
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
    if not (live.acquire("detached campaign")):
        raise AssertionError("could not establish the test lease")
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

if not (live.acquire("drift")):
    raise AssertionError("could not establish the test lease")
with subprocess.Popen(["sleep", "10"], start_new_session=True) as pane:
    try:
        if not (live.delegate(pane.pid)):
            raise AssertionError("could not establish the test lease")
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
            if not (live.acquire("guarded work") and live.delegate(pane.pid)):
                raise AssertionError("could not establish the test lease")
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
    if not (live.acquire("another live run", pid=holder.pid)):
        raise AssertionError("could not establish the test lease")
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

    def __init__(self, gh_create=0, checker=None, existing="", head="a" * 40, remote="a" * 40, preflight=0,
                 git_failure=None, confirm=True):
        self.preflight, self.git_failure, self.confirm = preflight, git_failure, confirm
        self.calls, self.gh_create, self.checker, self.existing = [], gh_create, checker, existing
        self.head, self.remote = head, remote

    def __call__(self, argv, **kw):
        self.calls.append(argv)
        done = lambda rc=0, out="", err="": subprocess.CompletedProcess(argv, rc, out, err)
        if argv[0] == agent.campaign.PREFLIGHT:
            return done(self.preflight)
        if argv[0] == "git":
            if self.git_failure in argv:
                return done(128, err="cannot observe " + self.git_failure)
            if "merge-base" in argv:
                return done(out="base")
            if "status" in argv:
                return done()
            if "--abbrev-ref" in argv:
                return done(out="drift/logic-13.0.1-7900\n")
            if "diff" in argv:
                return done(out=RECORD + "\n")
            if "ls-remote" in argv:
                return done(out=f"{self.remote}\t{argv[-1]}\n")
            if "rev-parse" in argv:
                return done(out=self.head + "\n")
        if argv[:3] == ["gh", "pr", "list"]:
            self.listed = argv
            return done(out=self.existing)
        if argv[:3] == ["gh", "pr", "create"]:
            if self.gh_create is None:
                raise FileNotFoundError("gh")
            if self.confirm:
                self.existing = "https://github.com/o/r/pull/1\n"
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
     work.get("unpublished") and any(c[-2:] == ["base", "a" * 40] for c in fake.calls)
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
     and fake.listed[fake.listed.index("--base") + 1] == "main" and f'headRefOid == "{fake.head}"' in fake.listed[-1], fake.listed)


for failure in ("status", "diff", "ls-remote"):
    fake = FakeRun(git_failure=failure)
    work, results = publish(fake)
    case("a failed " + failure + " is never treated as empty output",
         work.get("unpublished") and "cannot observe " + failure in results[-1]
         and not any(c[:3] == ["gh", "pr", "create"] or "remove" in c for c in fake.calls), results)
fake = FakeRun(remote="b" * 40, existing="https://github.com/o/r/pull/1")
work, results = publish(fake)
case("a different remote commit blocks recognition of an old PR",
     work.get("unpublished") and not any(c[0] == "gh" for c in fake.calls), results)
work, results = publish(FakeRun(confirm=False))
case("a successful create without a matching PR readback is not publication",
     work.get("unpublished") and "confirm" in results[-1], results)


for stage in ("lfs", "push", "readback"):
    spy = Spy()
    fake = FakeRun()

    def transport(argv, **kwargs):
        if argv[0] == "git" and ("push" in argv or "ls-remote" in argv):
            operation = "lfs" if "lfs" in argv else "push" if "push" in argv else "readback"
            if operation == stage:
                return subprocess.CompletedProcess(argv, 128, "", "transport interrupted")
            return subprocess.CompletedProcess(argv, 0, "", "")
        return fake(argv, **kwargs)

    def failed_upload(work, out):
        # Reuse the publication steps only. Never contact a remote or invoke a live gate.
        work.update(logged=[passed(loc) for loc in agent.LOCALES], steps=[dict(step="push", cwd=str(REPO_ROOT))])
        agent.subprocess.run = transport
        try:
            return agent.run_plan(work, out)
        finally:
            agent.subprocess.run = real_run

    rc = agent.agent(DECLARED, ("13.0.1", "7900"), out=lambda _l: None, runner=failed_upload, poster=spy.poster)
    message = spy.posted[0][0][-1].splitlines()
    failure = json.loads(message[-1].split(" ", 2)[2])
    case(f"{stage} failure preserves all locale lines and diagnoses the failed publication stage in Buzz",
         rc == 1 and "all 10 locales PASS" in message[0] and "unpublished" in message[0].lower()
         and message[1:-1] == [passed(loc) for loc in agent.LOCALES] and message[-1].startswith("RESULT: FAIL ")
         and failure.get("failed_step") == stage and "transport interrupted" in failure.get("reason", ""), message)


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
    plan = {"steps": [{"id": "setup", "surface": "system.midi",
                       "identity": {"role": "AXWindow", "subrole": "AXStandardWindow", "identifier": "setup",
                                    "control": {"role": "AXButton", "identifier": "choose"}},
                       "open": [{"identifier": "openSetup:"}, {"label": "derived-0"}]}]}
    policy = Path(tree, "Sources/LogicProMCP/Accessibility/AXLocalePolicy.swift")
    policy.parent.mkdir(parents=True)
    policy.write_text('static let currentLogicVersion = "13.0.1"\nstatic let currentLogicBuild = "7900"\n')
    manifest = docs / "canon/MANIFEST.json"
    manifest.parent.mkdir()
    manifest.write_text(json.dumps({"logic": dict(RELEASE, app="Logic Pro")}), encoding="utf-8")
    # Filing, pruning and relearning labels must all agree on which rows
    # can be published and which measurements may be superseded.
    readers = ("census_pack.py", "locale-regenerate.py", "locale-align.py", "locale-propose.py")
    for name in set(agent.HANDOFF_FILES) | {"observations/" + f for f in readers}:
        target = Path(tree, "Scripts", name)
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_bytes((HERE / name).read_bytes())
    (Path(tree) / "Scripts/observations/nav-plan.json").write_text(json.dumps(plan), encoding="utf-8")
    tested_guard = agent.require_compatible_worker
    trusted = Path(tmp, "trusted")
    for name in agent.HANDOFF_FILES:
        target = trusted / "Scripts" / name
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_bytes((Path(tree) / "Scripts" / name).read_bytes())
    agent.require_compatible_worker = lambda t, **kw: tested_guard(t, trusted, **kw)
    Path(tree + ".logs/declared").write_text(g("rev-parse", "HEAD"), encoding="utf-8")
    proof = {key: {} for key in ("coverage", "coverage_records", "coverage_record_sha256",
                                "coverage_logic_version", "coverage_logic_build", "coverage_roles",
                                "coverage_attributes", "coverage_paths")}
    projection = dict(logic=RELEASE, canon_logic=RELEASE, currency={loc: CELLS for loc in agent.LOCALES},
                      labels={str(n): dict(proof, canonical=f"Read {n}", match="exact", roles=["AXButton", "AXMenuItem"])
                              for n in range(8)})
    projection["labels"].update({f"derived-{n}": {"match": "exact", "coverage": {l: "derived" for l in agent.LOCALES}}
                                 for n in range(2)})
    projection["labels"]["derived-0"]["canonical"] = "Setup"
    (docs / "locale/ui-labels.json").write_text(json.dumps(projection), encoding="utf-8")
    g("add", "docs/locale/ui-labels.json", "Scripts")
    g("commit", "-qm", "capture-time projection")
    (docs / "locale/holds.json").write_text('{"schema":1,"holds":{}}', encoding="utf-8")
    commits = []
    for i, gate in enumerate(gates):
        loc = agent.LOCALES[i]
        for surface, kind in (("arrange-menus", "navigation-free"), ("system-midi-navigated", "navigation")):
            host = dict(RELEASE, app="Logic Pro", locale=loc, process=f"vnode-v1:{i:064x}")
            if kind == "navigation-free":
                rows = [dict(surface="arrange.menus", role="AXMenuItem", title=f"Read {n}",
                             path=f"AXMenuBar/AXMenuBarItem[Fixture]/AXMenu/AXMenuItem[Read {n}]") for n in range(8)]
                rows[0]["identifier"] = "openSetup:"
                source = census = dict(host=host, kind=kind,
                                       census=rows + [{"surface": "arrange.window", "role": "AXWindow", "path": "AXWindow", "identifier": "project"}])
            else:
                rows = [dict(surface="system.midi", role="AXButton", step="setup", title=f"Read {n}",
                             path=f"AXWindow[Setup]/AXButton[Read {n}]") for n in range(8)]
                root = dict(role="AXWindow", subrole="AXStandardWindow", title="Setup")
                rows[0]["identifier"] = "choose"
                rows.insert(0, dict(root, surface="system.midi", step="setup", path="AXWindow[Setup]", identifier="setup"))
                action = plan["steps"][0]
                target, _ = agent.census_evidence.open_spec(action, source, projection)
                report = dict(id="setup", surface="system.midi", plan=action, target=target,
                              appeared=[root], closed_by=["AXCloseButton(AXWindow)"],
                              status="OPENED", rows=len(rows), restored=True, project_untouched=True)
                census = dict(host=host, kind=kind, steps=[report], census=rows)
            if kind == "navigation-free":
                agent.census_evidence.retain_live_menu(tree, source)
                menu_date = census["capture"]["date"]
            else:
                agent.census_evidence.retain_live_navigation(tree, census, source, projection)
            date = census["capture"]["date"]
            rel = f"evidence/{date}-{loc}-{kind}.census.jsonl"
            raw = docs / "observations" / rel
            raw.write_text(agent.census_evidence.dumps(census), encoding="utf-8")
            rid = f"{date}-{loc}-{surface}-census"
            section = rows[0]["surface"]
            record = dict(id=rid, schema=3, host=host, date=date, surface=section, evidence=[rel],
                          observations=agent.records.observations(section, rows))
            path = docs / "observations" / (rid + ".json")
            path.write_text(json.dumps(record), encoding="utf-8")
        proof["coverage"][loc] = "measured"
        proof["coverage_roles"][loc] = "AXButton"
        proof["coverage_attributes"][loc] = "title"
        proof["coverage_paths"][loc] = "AXWindow[Setup]"
        proof["coverage_records"][loc] = path.stem
        proof["coverage_record_sha256"][loc] = agent.locale_labels.record_facts(path.stem, str(path.parent))["sha256"]
        proof["coverage_logic_version"][loc] = RELEASE["version"]
        proof["coverage_logic_build"][loc] = RELEASE["build"]
        (docs / "locale/ui-labels.json").write_text(json.dumps(projection), encoding="utf-8")
        g("add", "docs", "Scripts", "Sources")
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
         and resumed["logged"][0].startswith("RESULT: PASS"), resumed["logged"][-1:])
    last, loc = steps[-1], agent.LOCALES[-1]
    last_log, last_exit = Path(last["gate"]["log"]), Path(last["gate"]["exit"])
    good = passed(loc, commit=commits[-1])
    # Commit each forgery with a fresh digest. The raw probe is always internally
    # valid, so only binding the record to the measured rows can reject it.
    for why in ("invented inline button", "wrong surface", "wrong count", "wrong strings", "wrong identifiers",
                "missing menu record"):
        g("switch", "-q", "--detach", commits[-1])
        forged = json.loads(path.read_text())
        if why == "invented inline button":
            other = json.loads(json.dumps(census))
            other["census"][-1].update(title="Other", path="AXWindow[Setup]/AXButton[Other]")
            agent.census_evidence.retain_live_navigation(tree, other, source, json.loads(g("show", "HEAD^:docs/locale/ui-labels.json")))
            raw.write_text(agent.census_evidence.dumps(other))
            forged["observations"] = agent.records.observations(section, other["census"]) + [rows[-1]]
        elif why == "wrong surface":
            forged["surface"] = "project.export"
        elif why == "wrong count":
            forged["observations"][0]["rows"] += 1
        elif why == "wrong strings":
            forged["observations"][1]["strings"].append("Other")
        elif why == "wrong identifiers":
            forged["observations"][2]["identifiers"] = []
        else:
            (path.parent / f"{menu_date}-{loc}-arrange-menus-census.json").unlink()
        path.write_text(json.dumps(forged))
        edited = json.loads(json.dumps(projection))
        digest = agent.locale_labels.record_facts(path.stem, str(path.parent))["sha256"]
        for entry in edited["labels"].values():
            if loc in entry.get("coverage_records", {}):
                entry["coverage_record_sha256"][loc] = digest
        (docs / "locale/ui-labels.json").write_text(json.dumps(edited))
        g("commit", "--amend", "-qam", why)
        last_log.write_text(passed(loc, commit=g("rev-parse", "HEAD")))
        case(f"verified receipts and recomputed hashes cannot hide {why}",
             all(agent.checked_result(work, last, fresh=now).startswith("RESULT: FAIL") for now in (True, False)))
        g("switch", "-q", work["branch"])
    last_log.write_text(passed(loc, commit="0" * 40))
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
    earlier = Path(gates[0]["log"])
    original_line = earlier.read_text(encoding="utf-8")
    earlier.write_text("failed", encoding="utf-8")
    retry = agent.resume(work, "unpushed")
    case("a retry finishing with a different language reruns Korean under the same lease",
         [s["step"] for s in retry["steps"]] == [steps[0]["step"], last["step"], "push", "pr"]
         and len(retry["logged"]) == 8)
    # Simulate an interruption before the last gate. A saved Korean result from
    # before the retry must not authorize publication after only the first launch.
    interrupted = dict(retry, steps=[dict(retry["steps"][0], gate=dict(gates[0], send="false")), last])
    agent.run_plan(interrupted, lambda _l: None)
    case("the previous Korean proof is invalidated before the first retry",
         interrupted.get("unpublished") and not before_gate.exists())
    before_gate.write_text(commits[-2], encoding="utf-8")
    Path(gates[0]["exit"]).write_text("0", encoding="utf-8")
    Path(gates[0]["exit"] + ".before").write_text(g("rev-parse", commits[0] + "^"), encoding="utf-8")
    earlier.write_text(original_line, encoding="utf-8")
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
        ("a different role with a valid digest", "ui-labels.json",
         lambda doc: doc["labels"]["0"]["coverage_roles"].update({loc: "AXMenuItem"})),
        ("a different attribute with a valid digest", "ui-labels.json",
         lambda doc: doc["labels"]["0"]["coverage_attributes"].update({loc: "description"})),
        ("a different path with a valid digest", "ui-labels.json",
         lambda doc: doc["labels"]["0"]["coverage_paths"].update({loc: "AXWindow[Other]"})),
        ("a wider role on an exact label", "ui-labels.json",
         lambda doc: doc["labels"]["0"]["roles"].append("AXCheckBox")),
        ("removing the role restriction", "ui-labels.json",
         lambda doc: doc["labels"]["0"].pop("roles")),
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
    for file, before, after in ((policy, "7900", "7999"), (manifest, "13.0.1", "14.0"),
                                (Path(tree, "Scripts/observations/nav-plan.json"), "openSetup:", "doSomethingElse:")):
        original = file.read_text(encoding="utf-8")
        file.write_text(original.replace(before, after), encoding="utf-8")
        g("commit", "-qam", f"mutate only {file.name}")
        case(f"publication refuses a changed {file.name} behind an unchanged projection",
             agent.checked_result(work, last).startswith("RESULT: FAIL"))
        file.write_text(original, encoding="utf-8")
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
    # Older campaigns renamed any unrecognized lock before relaunching Logic. A real lease must
    # survive an attempted handoff, and the old worker must never get as far as its first instruction.
    old_worker = Path(tree, "Scripts/observations/live_lock.py")
    current_worker = old_worker.read_bytes()
    old_worker.write_text("import os\np=os.environ['LPM_LIVE_LOCK']\nos.rename(p, p+'.old')\n", encoding="utf-8")
    attempt = dict(work, steps=[dict(last, gate=dict(last["gate"], send=agent.shlex.join(
        [sys.executable, str(old_worker)])))])
    if not (live.acquire("version transition")):
        raise AssertionError("could not establish the test lease")
    lock = Path(live.lock_path())
    identity = lock.stat().st_ino, lock.read_bytes()
    try:
        failure = agent.run_plan(attempt, lambda _l: None)
        case("a legacy worker cannot displace the verifier file on a retry",
             attempt.get("unpublished") and "incompatible" in failure[-1]
             and lock.exists() and (lock.stat().st_ino, lock.read_bytes()) == identity, failure)
    finally:
        live.release()
        old_worker.write_bytes(current_worker)

    # A sweep can fail after its final gate, leaving only a push or a PR to retry.
    for filename in ("nav-plan.json", *readers):
        probe = Path(tree, "Scripts/observations", filename)
        saved = probe.read_bytes()
        try:
            probe.write_bytes(saved + b"\n")
            for state in ("unpushed", "pushed"):
                try:
                    agent.resume(work, state)
                    refused = False
                except ValueError as error:
                    refused = "incompatible" in str(error)
                case(f"an obsolete {filename} cannot resume a completed sweep ({state})", refused)
            for stage in ("push", "pr"):
                step = dict(step=stage, cwd=tree)
                publish_only = dict(work, gates=steps, steps=[step])
                original_first = agent.first_citation
                try:
                    agent.first_citation = lambda _tree: True
                    refused = agent.run_plan(publish_only, lambda _l: None)
                finally:
                    agent.first_citation = original_first
                case(f"{stage} rechecks {filename} even without a new capture",
                     publish_only.get("unpublished") and "incompatible" in refused[-1], refused)
            g("add", "Scripts")
            g("commit", "-qm", "obsolete probe")
            obsolete = g("rev-parse", "HEAD")
            probe.write_bytes(saved)
            g("add", "Scripts")
            g("commit", "-qm", "new probe")
            for boundary in (obsolete, g("rev-parse", "HEAD")):
                try:
                    agent.require_compatible_worker(tree, capture=boundary)
                    refused = False
                except ValueError as error:
                    refused = "collect it again" in str(error)
                case(f"upgrading after capture cannot authorize an older {filename}", refused)
        finally:
            probe.write_bytes(saved)

    # Replaying a previous partial run must never dispatch obsolete probe code.
    sent = []
    saved_gate = agent.run_gate
    agent.run_gate = lambda gate: sent.append(gate) or False
    try:
        for name in ("locale-switch.sh", "locale-census.swift", "label-census.py", "locale-nav.swift",
                     "nav-census.py", "locale_probe_identity.swift", "locale_surface_identity.swift",
                     "nav-plan.json", *readers, "locale_campaign_records.py", "../census_evidence.py"):
            probe = Path(tree, "Scripts/observations", name)
            contents = probe.read_bytes()
            try:
                for replacement in (None, b"obsolete"):
                    if replacement is None:
                        probe.unlink()
                    else:
                        probe.write_bytes(replacement)
                    attempt = dict(work, steps=[last])
                    failure = agent.run_plan(attempt, lambda _l: None)
                    case(f"{name} missing or changed stops the retry before the first gate",
                         not sent and attempt.get("unpublished") and "RESULT: FAIL" in failure[-1], failure)
            finally:
                probe.write_bytes(contents)
    finally:
        agent.run_gate = saved_gate

    def remote_unavailable(argv, **kwargs):
        if "ls-remote" in argv:
            return subprocess.CompletedProcess(argv, 128, "", "network offline")
        return real_run(argv, **kwargs)
    try:
        agent.subprocess.run = remote_unavailable
        try:
            agent.pending(work)
            refused = False
        except agent.GitError as error:
            refused = "network offline" in str(error)
    finally:
        agent.subprocess.run = real_run
    case("failed remote observation never permits unpushed recovery", refused and Path(tree).is_dir())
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
    broken_diff = dict(work, steps=[s for s in work["steps"] if s["step"] == "push"])
    fake = FakeRun(git_failure="diff")
    try:
        agent.subprocess.run = fake
        failure = agent.run_plan(broken_diff, lambda _l: None)
    finally:
        agent.subprocess.run = real_run
    case("a failed citation diff preserves all evidence and sends nothing",
         broken_diff.get("unpublished") and "cannot observe diff" in failure[-1]
         and not any("push" in c or "remove" in c for c in fake.calls), failure)
    # Move the branch between LFS and Git in a real local repository. The unchecked commit stays local.
    g("commit", "-q", "--allow-empty", "-m", "checked")
    checked = g("rev-parse", "HEAD")
    uploaded = []
    def advance_on_upload(argv, **kwargs):
        if argv[:5] == ["git", "-C", tree, "lfs", "push"]:
            uploaded.append(argv[-1])
            g("commit", "-q", "--allow-empty", "-m", "not checked")
            return subprocess.CompletedProcess(argv, 0, "", "")
        return real_run(argv, **kwargs)
    race = dict(work, steps=[s for s in work["steps"] if s["step"] in ("push", "pr")])
    agent.first_citation, agent.campaign.PREFLIGHT = lambda _tree: cited, "true"
    agent.subprocess.run = advance_on_upload
    try:
        failure = agent.run_plan(race, lambda _l: None)
    finally:
        agent.first_citation, agent.campaign.PREFLIGHT = saved_first, saved_preflight
        agent.subprocess.run = real_run
    case("the checked commit alone reached both transports and no PR was created after local HEAD moved",
         uploaded == [checked] and agent.remote_head(tree, work["branch"]) == checked != g("rev-parse", "HEAD")
         and race.get("unpublished") and "HEAD changed" in failure[-1], failure)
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
    menu = docs / "observations" / f"{menu_date}-{loc}-arrange-menus-census.json"
    del source["census"][0]["identifier"]
    agent.census_evidence.retain_live_menu(tree, source)
    menu_raw = docs / "observations" / f"evidence/{menu_date}-{loc}-navigation-free.census.jsonl"
    menu_raw.write_text(agent.census_evidence.dumps(source), encoding="utf-8")
    new_record = json.loads(menu.read_text())
    new_record["observations"] = agent.records.observations("arrange.menus", source["census"][:-1])
    menu.write_text(json.dumps(new_record))
    proof["coverage_roles"][loc] = "AXMenuItem"
    proof["coverage_paths"][loc] = "AXMenuBar"
    proof["coverage_records"][loc] = menu.stem
    proof["coverage_record_sha256"][loc] = agent.locale_labels.record_facts(menu.stem, str(menu.parent))["sha256"]
    (docs / "locale/ui-labels.json").write_text(json.dumps(projection), encoding="utf-8")
    census["census"] = []
    census["steps"] = [dict(id="setup", surface="system.midi", plan=action, target=None, status="UNRESOLVED", rows=0)]
    captured = json.loads(g("show", "HEAD^:docs/locale/ui-labels.json"))
    agent.census_evidence.retain_live_navigation(tree, census, source, captured)
    raw.write_text(agent.census_evidence.dumps(census), encoding="utf-8")
    g("commit", "--amend", "-qam", "all steps unresolved")
    no_rows = agent.campaign.result_line("HOLD", dict(json.loads(hold.split(" ", 2)[2]),
                                                      commit=g("rev-parse", "HEAD"), navigation_gaps=["setup"]))
    last_log.write_text(no_rows, encoding="utf-8")
    case("no resolved step still preserves an honest HOLD without a surface record",
         agent.checked_result(work, last, fresh=True) == no_rows)
    projection["labels"]["derived-0"]["variants"] = ["Read 0"]
    (docs / "locale/ui-labels.json").write_text(json.dumps(projection), encoding="utf-8")
    previous = g("rev-parse", "HEAD")
    g("commit", "--amend", "-qam", "learn a resolvable translation after navigation")
    learned = no_rows.replace(previous, g("rev-parse", "HEAD"))
    last_log.write_text(learned, encoding="utf-8")
    case("the capture-time HOLD survives a newly resolvable translation at both gate and publication",
         agent.census_evidence.open_spec(action, source, projection)[0] is not None
         and agent.checked_result(work, last, fresh=True) == agent.checked_result(work, last) == learned)
    g("checkout", "-q", work["branch"])

    # No citable evidence: preserve the worktree for diagnosis.
    fresh = dict(work, steps=[s_ for s_ in work["steps"] if s_["step"] == "push"], repo=tree)
    saved_first = agent.first_citation
    agent.first_citation = lambda _tree: None
    try:
        out = agent.run_plan(fresh, lambda _l: None)
    finally:
        agent.first_citation = saved_first
    case("no citable evidence: nothing is pushed and the run is unpublished",
         fresh.get("unpublished") and "nothing was pushed" in out[-1], out)

    agent.require_compatible_worker = tested_guard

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
            {"mode": "replay"}, {"mode": "substituted"}, {"mode": "dry-run"}, {"mode": "live"}, {"holds": {"changed": 3}},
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
