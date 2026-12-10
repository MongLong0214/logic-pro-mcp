#!/usr/bin/env python3
"""The launchd trigger: what the agent writes, what it does on drift, and that it never starts while Logic is busy.

Nothing here touches launchd, Logic, git or Buzz: the agent takes its collaborators (lock, runner, poster) as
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


class Spy:
    def __init__(self):
        self.ran, self.posted = [], []

    def runner(self, work, out):
        self.ran.append(work["branch"])
        return [f'RESULT: PASS {{"locale":"{l}"}}' for l in agent.LOCALES]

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
     all(f"campaign:{l}" in text for l in agent.LOCALES) and text.count("tmux -L logic-aqua send-keys -t gate:0") == 10, text)
case("the live lock is handed down to each campaign", text.count("LPM_LIVE_LOCK_INHERITED=") == 10)
case("it uploads LFS objects before it pushes", text.index("git lfs push origin HEAD") < text.index("git push -u origin HEAD"))
case("the Buzz post is the documented one",
     "BUZZ_IDENTITY=cto-logic-pro-mcp buzz messages send --channel 6dcb2a67-b130-4c3c-8280-c32756a1c26a --content" in text, text)

# ---- a real run: lock, runner, post -------------------------------------------------------------------
spy, lines = Spy(), []
rc = agent.agent(DECLARED, ("13.1", "7900"), out=lines.append, runner=spy.runner, poster=spy.poster)
case("drift: the plan runs once and the RESULT lines are posted to the channel",
     rc == 0 and spy.ran == ["drift/logic-13.1-7900"] and len(spy.posted) == 1
     and spy.posted[0][0][4] == agent.BUZZ_CHANNEL and spy.posted[0][1] == {"BUZZ_IDENTITY": "cto-logic-pro-mcp"}
     and spy.posted[0][0][-1].count("RESULT: PASS") == 10, (rc, spy.ran, spy.posted[:1]))
case("the lock is released afterwards", live.holder() is None, live.holder())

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

    def __init__(self, gh_create=0, checker=None, existing="", head="abc", remote="abc"):
        self.calls, self.gh_create, self.checker, self.existing = [], gh_create, checker, existing
        self.head, self.remote = head, remote

    def __call__(self, argv, **kw):
        self.calls.append(argv)
        done = lambda rc=0, out="", err="": subprocess.CompletedProcess(argv, rc, out, err)
        if argv[0] == "git":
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
    on_branch = g("rev-parse", "HEAD")
    gates = [s_["gate"] for s_ in work["steps"] if "gate" in s_]
    os.makedirs(os.path.dirname(gates[0]["log"]))
    for i, gate in enumerate(gates):
        commit = on_branch if i < 9 else "0" * 40
        Path(gate["log"]).write_text('noise\nRESULT: PASS {"locale":"%s","commit":"%s"}\n' % (agent.LOCALES[i], commit),
                                     encoding="utf-8")
    case("every campaign logged, the push not landed: the next run resumes the push", agent.pending(work) == "unpushed")
    resumed = agent.resume(work, "unpushed")
    case("an unpushed resume runs the push and then the pull request",
         [s_["step"] for s_ in resumed["steps"]] == ["push", "pr"], resumed["steps"])
    case("a saved PASS whose commit is not on the branch is not verified",
         "NOT fully verified: 9/10" in agent.verdict(resumed["logged"], "13.0.1 (7900)")
         and resumed["logged"][0].startswith("RESULT: PASS"), resumed["logged"][-1])
    g("push", "-q", "origin", work["branch"])
    case("a pushed branch resumes at the pull request", agent.pending(work) == "pushed"
         and [s_["step"] for s_ in agent.resume(work)["steps"]] == ["pr"])
    g("checkout", "-q", "-b", "elsewhere")
    case("another branch checked out in the worktree is not resumed", agent.pending(work) is None)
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
nine = ['RESULT: PASS {"locale":"%s"}' % loc for loc in agent.LOCALES[:9]]
case("nine of ten locales is not full verification", "NOT fully verified: 9/10" in agent.verdict(nine, "13.0.1 (7900)")
     and agent.LOCALES[9] in agent.verdict(nine, "13.0.1 (7900)"), agent.verdict(nine, "13.0.1 (7900)"))
held = nine + ['RESULT: HOLD {"locale":"%s"}' % agent.LOCALES[9]]
case("a HOLD is not a pass", "NOT fully verified" in agent.verdict(held, "13.0.1 (7900)"))
ten = nine + ['RESULT: PASS {"locale":"%s"}' % agent.LOCALES[9]]
case("all ten PASS is full verification", agent.verdict(ten, "13.0.1 (7900)").startswith("Logic 13.0.1 (7900) fully verified"))
case("the pull request body carries the verdict", "NOT fully verified: 9/10" in agent.pr_body(nine, None, "drift/logic-13.0.1-7900"))

if failures:
    for line in failures:
        print(f"FAIL {line}")
    sys.exit(1)
print(f"{ran[0]} case(s) pass: the agent answers a drift on its own branch, never while Logic is busy")
