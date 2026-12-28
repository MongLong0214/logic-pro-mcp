#!/usr/bin/env python3
"""The trigger: a launchd agent that notices a Logic update and answers it on its own branch.

`Scripts/logic-build-drift.py --install` writes and loads the agent; launchd then runs
`logic-build-drift.py --agent` every hour and whenever Logic's Info.plist changes. The agent compares the
installed Logic to the one `AXLocalePolicy.swift` declares. No drift: it says so and exits. Drift:

    1. it takes the live-run lock -- and never starts while another live run holds Logic (exit 10, HOLD;
       launchd tries again at the next interval and nothing was touched)
    2. it works on a NEW branch from origin/main, in its own worktree, never on a branch somebody is on
    3. it bumps the declaration, re-ingests the canon (`logic_canon.py build`) and commits both
    4. it runs `locale-campaign.sh <locale> --navigate --no-push` for all ten locales, each through the Aqua
       tmux gate (the one session Logic and its Accessibility grant live in), the lock handed down
    5. it uploads the LFS objects, pushes the branch, opens its pull request (the body passes
       `check-canon-citations.py --text`, the check CI runs on it), and posts every `RESULT:` line to Buzz

`--dry-run --fake-installed VERSION:BUILD` fakes the installed Logic and runs NOTHING: it prints each command
and the Buzz message, so the whole path is shown before a Logic update ever arrives.
"""
import functools
import importlib.util
import hashlib
import json
import os
from pathlib import Path
import plistlib
import re
import shlex
import subprocess
import sys
import time
import tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.dirname(os.path.dirname(HERE))
sys.path.insert(0, HERE)
import live_lock  # noqa: E402
import locale_campaign as campaign  # noqa: E402
import locale_campaign_records as records  # noqa: E402
import census_pack  # noqa: E402
import census_evidence  # noqa: E402
import locale_campaign_records as records  # noqa: E402
import locale_labels  # noqa: E402

# Finish the sweep in the runbook's normal working language without an eleventh relaunch.
LOCALES = tuple(sorted(campaign.LOCALES, key=lambda loc: loc == "ko-KR"))
AGENT_LABEL = "ai.lpm.logic-build-drift"
AGENT_PLIST = os.path.expanduser(f"~/Library/LaunchAgents/{AGENT_LABEL}.plist")
LOGIC_PLIST = "/Applications/Logic Pro.app/Contents/Info.plist"
BUZZ_CHANNEL = "6dcb2a67-b130-4c3c-8280-c32756a1c26a"
BUZZ_IDENTITY = "cto-logic-pro-mcp"
GATE = ("tmux", "-L", "logic-aqua")
WORKTREES = os.path.expanduser("~/worktrees/logic-pro-mcp")
INTERVAL_SECONDS = 3600
# A worktree left by a previous installation may still replace a file lock with a directory.
HANDOFF_FILES = ("observations/live_lock.py", "verify/live/exclusive.py",
                 "observations/locale-campaign.sh", "observations/locale_campaign.py",
                 "observations/locale-switch.sh", "observations/locale-census.swift",
                 "observations/label-census.py", "observations/locale-nav.swift",
                 "observations/nav-census.py", "observations/locale_probe_identity.swift",
                 "observations/locale_surface_identity.swift", "observations/nav-plan.json",
                 "observations/locale_campaign_records.py", "observations/locale_holds.py", "observations/census_areas.py",
                 "observations/census_pack.py", "observations/locale-regenerate.py",
                 "observations/locale-align.py", "observations/locale-propose.py",
                 "check-locale-labels-json.py", "locale_labels.py", "census_evidence.py")
GATE_ENV = ("/usr/bin/env -u LPM_CAMPAIGN_PLAN -u LPM_CAMPAIGN_REPO -u LPM_PREFLIGHT "
            "-u LPM_OBSERVATIONS_DIR -u LPM_CENSUS_PROCESS -u LPM_CENSUS_VERSION -u LPM_CENSUS_BUILD")


def require_compatible_worker(tree, trusted=REPO, *, capture=None):
    """A sweep can resume on a newer checkout only if the original probes are still trusted."""
    blobs = {}
    plan = None
    for name in HANDOFF_FILES:
        relative = "Scripts/" + name
        actual = Path(tree, relative)
        expected = Path(trusted, relative).read_bytes()
        if actual.is_symlink() or actual.read_bytes() != expected:
            raise ValueError(f"incompatible drift worker {name}; preserve the branch and update it before resuming")
        if name == "observations/nav-plan.json":
            plan = json.loads(expected, object_pairs_hook=campaign.locale_holds.unique_keys)
        if capture:
            blobs[relative] = hashlib.sha1(f"blob {len(expected)}\0".encode() + expected).hexdigest()
    if capture:
        # Git stores the original probe bytes in the gate's parent. Updating the worker
        # later cannot turn a weaker reading into evidence for the new plan.
        for rev in (capture + "^", capture, "HEAD"):
            listing = git_out("-C", tree, "ls-tree", "-r", rev, "--", *blobs)
            found = {}
            for row in listing.splitlines():
                metadata, path = row.split("\t", 1)
                mode, kind, oid = metadata.split()
                if kind != "blob" or mode not in ("100644", "100755"):
                    raise ValueError(f"invalid probe at {rev}")
                found[path] = oid
            if found != blobs:
                raise ValueError("the capture used different probes or a different plan; collect it again")
    return plan


def plist_text(repo=REPO, python=None):
    """The launchd agent: run `--agent` hourly and whenever Logic's Info.plist changes."""
    payload = {
        "Label": AGENT_LABEL,
        "ProgramArguments": [python or sys.executable, os.path.join(repo, "Scripts", "logic-build-drift.py"), "--agent"],
        "StartInterval": INTERVAL_SECONDS,
        "WatchPaths": [LOGIC_PLIST],
        "RunAtLoad": False,
        "WorkingDirectory": repo,
        "StandardOutPath": os.path.expanduser("~/Library/Logs/logic-build-drift.log"),
        "StandardErrorPath": os.path.expanduser("~/Library/Logs/logic-build-drift.log"),
        "EnvironmentVariables": {"LPM_LIVE_LOCK": live_lock.lock_path(),
                                 "PATH": "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:" + os.path.expanduser("~/.local/bin")},
    }
    return plistlib.dumps(payload).decode("utf-8")


def install(repo=REPO, plist_path=AGENT_PLIST, load=True):
    """Write the plist and load it. Returns the launchctl commands (run, or only listed with load=False)."""
    content = plist_text(repo)
    os.makedirs(os.path.dirname(plist_path), exist_ok=True)
    with open(plist_path, "w", encoding="utf-8") as handle:
        handle.write(content)
    domain = f"gui/{os.getuid()}"
    commands = [["launchctl", "bootout", f"{domain}/{AGENT_LABEL}"], ["launchctl", "bootstrap", domain, plist_path]]
    if load:
        subprocess.run(commands[0], capture_output=True)             # not loaded yet is fine
        done = subprocess.run(commands[1], capture_output=True, text=True)
        if done.returncode != 0:
            raise RuntimeError(f"launchctl bootstrap failed: {done.stderr.strip()}")
    return commands


def uninstall(plist_path=AGENT_PLIST):
    subprocess.run(["launchctl", "bootout", f"gui/{os.getuid()}/{AGENT_LABEL}"], capture_output=True)
    if os.path.exists(plist_path):
        os.remove(plist_path)


def parse_fake(text):
    """`13.1:7900` -> ("13.1", "7900")."""
    version, _sep, build = (text or "").partition(":")
    if not version or not build:
        raise ValueError(f"--fake-installed wants VERSION:BUILD, not {text!r}")
    return version, build


def bump_declaration(swift_text, version, build):
    """The policy source with the declared version and build set; ValueError unless each is found exactly once."""
    out = swift_text
    for name, value in (("currentLogicVersion", version), ("currentLogicBuild", build)):
        pattern = re.compile(r'(static let ' + name + r'\s*=\s*")[^"]*(")')
        found = len(pattern.findall(out))
        if found != 1:
            raise ValueError(f"AXLocalePolicy.swift declares `{name}` {found} times, not once")
        out = pattern.sub(lambda m: m.group(1) + value + m.group(2), out)
    return out


def branch_for(version, build):
    return f"drift/logic-{version}-{build}"


def gate_command(inner, tag, log_dir):
    """Ask tmux for the exact shell PID. A separate wait client can fail while the shell is still live."""
    log, exit_file = os.path.join(log_dir, f"{tag}.log"), os.path.join(log_dir, f"{tag}.exit")
    # If the launch response is lost, the pane must never begin a campaign without a waiting owner.
    start = shlex.quote(exit_file + ".start")
    typed = (f'set +m; for i in {{1..30}}; do [ -s {start} ] && break; sleep 1; done; '
             f'[ "$(cat {start})" = "$$" ] || exit 1; '
             f"( {inner} ) > {shlex.quote(log)} 2>&1; echo $? > {shlex.quote(exit_file)}")
    send = shlex.join((*GATE, "new-window", "-d", "-t", "gate", "-n", tag, "-P", "-F", "#{pane_pid}", typed))
    return {"send": send, "log": log, "exit": exit_file}


def run_gate(gate):
    """Keep the live lock until the detached shell finishes. Never signal a process or close its pane."""
    os.makedirs(os.path.dirname(gate["log"]), exist_ok=True)
    for path in (gate["log"], gate["exit"], gate["exit"] + ".start"):
        try:
            os.remove(path)
        except FileNotFoundError:
            pass
    sent = subprocess.run(shlex.split(gate["send"]), capture_output=True, text=True)
    pid = sent.stdout.strip()
    if sent.returncode or not pid.isdigit() or int(pid) <= 1:
        return False
    try:
        if not live_lock.delegate(int(pid)):
            return False
        with open(gate["exit"] + ".start", "x", encoding="utf-8") as handle:
            handle.write(pid)
    finally:
        while live_lock.exclusive.pane_alive(int(pid), live_lock.exclusive.pid_alive) is not False:
            time.sleep(1)
    return os.path.isfile(gate["exit"])


def plan(installed, repo=REPO, agent_pid=None):
    """Every step the agent runs for a drift to `installed` (version, build), in order, as data."""
    version, build = installed
    branch = branch_for(version, build)
    tree = os.path.join(WORKTREES, f"drift-{version}-{build}")
    # Beside the checkout, not in it: a campaign starts by refusing any `git status --porcelain` output.
    log_dir = tree + ".logs"
    # No real campaign can acquire a missing lock. Keep a dry plan printable.
    lock = os.environ.get("LPM_LIVE_LOCK") or "<absolute path required>"
    q = shlex.quote
    steps = [
        {"step": "fetch", "run": f"git -C {q(repo)} fetch origin main"},
        {"step": "worktree", "run": f"git -C {q(repo)} worktree add -b {q(branch)} {q(tree)} origin/main"},
        {"step": "bump", "cwd": tree,
         "run": f"python3 Scripts/logic-build-drift.py --bump {q(version)} {q(build)}"},
        {"step": "canon", "cwd": tree, "run": "python3 Scripts/logic_canon.py build"},
        {"step": "declare", "cwd": tree,
         "run": "git commit -q -m " + q(f"feat(locale): declare Logic {version} ({build}) and re-ingest the canon")},
    ]
    for locale in LOCALES:
        steps.append({"step": f"campaign:{locale}", "locale": locale, "gate": gate_command(
            f"cd {q(tree)} && {GATE_ENV} LPM_LIVE_LOCK={q(lock)} LPM_LIVE_LOCK_INHERITED={agent_pid or os.getpid()} "
            f"Scripts/observations/locale-campaign.sh {locale} "
            f"--navigate --no-push", f"campaign-{locale}", log_dir)})
    steps.append({"step": "push", "cwd": tree,
                  "run": f"git lfs push origin CHECKED_COMMIT && git push origin CHECKED_COMMIT:refs/heads/{q(branch)}"})
    body = os.path.join(log_dir, "pr-body.md")
    title = f"feat(locale): declare Logic {version} ({build}) and re-ingest the canon"
    steps.append({"step": "pr", "cwd": tree, "body": body, "title": title,
                  "branch": branch, "run": f"gh pr create --base main --head {q(branch)} --title {q(title)} --body-file {q(body)}"})
    return {"branch": branch, "worktree": tree, "steps": steps, "repo": repo, "logic": f"{version} ({build})"}


def buzz_command(text):
    """`(argv, env)` of the message post: `BUZZ_IDENTITY=... buzz messages send --channel <id> --content <text>`."""
    return ["buzz", "messages", "send", "--channel", BUZZ_CHANNEL, "--content", text], {"BUZZ_IDENTITY": BUZZ_IDENTITY}


def failure_key(work):
    """Fingerprint the checkout and trusted tools, including uncommitted probe updates."""
    tree = Path(work["worktree"])
    if not (tree / ".git").exists():
        return None
    head = git_out("-C", str(tree), "rev-parse", "HEAD")
    digest = hashlib.sha256(Path(__file__).read_bytes())
    for name in HANDOFF_FILES:
        digest.update(hashlib.sha256(Path(HERE).parent.joinpath(name).read_bytes()).digest())
    binary = tree / ".build/release/LogicProMCP"
    if binary.is_file():
        with binary.open("rb") as stream:
            for block in iter(lambda: stream.read(1024 * 1024), b""):
                digest.update(block)
    return dict(head=head, branch=work["branch"], logic=work["logic"], tools=digest.hexdigest())


def save_failure(marker, record):
    marker.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.NamedTemporaryFile("w", dir=marker.parent, delete=False) as handle:
        json.dump(record, handle)
    os.replace(handle.name, marker)


def remember_failure(work, results, marker):
    # Publication failures have their own recovery path. Only suppress a
    # failed campaign, including a gate that died without a RESULT.
    for line in reversed(results):
        if not line.startswith("RESULT: FAIL "):
            continue
        failure = json.loads(line.split(" ", 2)[2])
        if failure.get("locale") not in LOCALES:
            break
        key = failure_key(work)
        if key is None:
            return
        reason = f"{failure['locale']} {failure.get('failed_step', 'gate')}: {failure.get('reason', 'failed')}"
        save_failure(marker, dict(key=key, locale=failure["locale"], failed_step=failure.get("failed_step", "gate"),
                                  reason=reason))
        return
    if marker.exists():
        marker.unlink()


def post_transition(work, results, poster):
    """Tool changes allow a retry. Only a changed cause or recovery warrants another notice."""
    state = Path(WORKTREES, ".logic-drift-notice.json")
    previous = json.loads(state.read_text()) if state.is_file() else {}
    failed = next((json.loads(line.split(" ", 2)[2]) for line in reversed(results)
                   if line.startswith("RESULT: FAIL ")), None)
    if failed is None and work.get("unpublished"):
        failed = {"failed_step": "publication", "reason": "unpublished"}
    tree = Path(work["worktree"])
    source = tree if (tree / ".git").exists() else Path(work["repo"])
    try:
        head = git_out("-C", str(source), "rev-parse", "HEAD")
    except GitError:
        head = None
    cause = dict(logic=work["logic"], commit=head)
    if failed is not None:
        cause.update(locale=failed.get("locale"), step=failed.get("failed_step", "gate"),
                     reason=failed.get("reason", "failed"))
    if previous == cause:
        return
    recovery = "RECOVERED — " if failed is None and "step" in previous else ""
    status = "UNPUBLISHED — " if work.get("unpublished") else ""
    logic = work["logic"]
    argv, env = buzz_command(f"{recovery}Logic {logic} drift on {work['branch']}: {status}{verdict(results, logic)}\n"
                             + "\n".join(results))
    reply = (poster or (lambda a, e: subprocess.run(a, env=dict(os.environ, **e))))(argv, env)
    if getattr(reply, "returncode", 0):
        raise RuntimeError("drift notification failed")
    save_failure(state, cause)


def agent(declared, installed_now, dry_run=False, repo=REPO, out=print, runner=None, lock=live_lock, poster=None):
    """Detect drift and answer it. 0: nothing to do, or answered. 10: deferred because Logic is busy."""
    if declared is None or installed_now is None:
        out("agent: nothing to compare (no declaration, or no Logic installed)")
        return 0
    target = (str(declared["version"]), str(declared["build"]))
    if tuple(installed_now) == target:
        out(f"agent: no drift; declared and installed are Logic {target[0]} ({target[1]})")
        return 0
    out(f"agent: DRIFT declared {target[0]} ({target[1]}), installed {installed_now[0]} ({installed_now[1]})")
    work = plan(installed_now, repo)
    holder = lock.holder()
    busy = holder is not None and not holder.get("stale")
    if dry_run:
        out(f"agent: dry run, nothing is executed. Branch {work['branch']} in {work['worktree']}")
        for step in work["steps"]:
            if "gate" in step:
                out(f"  {step['step']}: {step['gate']['send']}")
                out(f"      wait for that pane PID, then read the last line of {step['gate']['log']}")
            else:
                out(f"  {step['step']}: {step['run']}" + (f"   [in {step['cwd']}]" if step.get("cwd") else ""))
        out("  live lock: " + (f"HELD by {holder.get('owner')} -- a real run would defer (exit 10)" if busy else "free"))
        argv, env = buzz_command('Logic drift answered: one "RESULT: PASS|HOLD|FAIL {json}" line per locale')
        out("  buzz: " + " ".join(f"{k}={v}" for k, v in env.items()) + " " + " ".join(shlex.quote(a) for a in argv))
        return 10 if busy else 0
    if not lock.acquire("logic-build-drift", wait=0):
        held = lock.holder() or {}
        out(f"agent: HOLD -- another live run holds Logic ({held.get('owner')}, pid {held.get('pid')}); "
            f"nothing was touched, trying again at the next interval")
        return 10
    marker = Path(work["worktree"] + ".logs/campaign-failure.json")
    try:
        if marker.exists():
            saved = json.loads(marker.read_text())
            if not isinstance(saved, dict) or not isinstance(saved.get("reason"), str):
                raise ValueError("invalid campaign failure marker")
            if saved.get("key") and saved["key"] == failure_key(work):
                if not saved.get("announced"):
                    out(f"agent: HOLD -- {saved['reason']} (unchanged checkout, tools and Logic)")
                    saved["announced"] = True
                    save_failure(marker, saved)
                return 10
        try:
            if runner is None:
                state = pending(work)
                if state:
                    out(f"agent: resuming {work['branch']} ({state})")
                    work = resume(work, state)
            results = (runner or run_plan)(work, out)
        except (OSError, GitError, ValueError) as error:
            work["unpublished"] = True
            results = [campaign.result_line("FAIL", {"failed_step": "recovery", "reason": str(error)})]
        post_transition(work, results, poster)
        remember_failure(work, results, marker)
    finally:
        lock.release(pid=os.getpid())
    # Not published (push or pull request failed) is a failed run, whatever the RESULT lines say.
    return 1 if work.get("unpublished") else 0


class GitError(RuntimeError):
    """A failed observation cannot mean clean, absent, or safe to discard."""


def git_observation(argv, *, input_text=None, allow_negative=False):
    try:
        done = subprocess.run(["git", *argv], input=input_text, capture_output=True, text=True)
    except (OSError, UnicodeError) as error:
        raise GitError(f"cannot run git {shlex.join(argv)}: {error}") from error
    if done.returncode and not (allow_negative and done.returncode == 1):
        raise GitError(f"git {shlex.join(argv)} exited {done.returncode}: {done.stderr.strip()[:300]}")
    return done


def git_out(*argv, input_text=None):
    return git_observation(argv, input_text=input_text).stdout.strip()


def git_matches(*argv):
    # A negative ancestry test or a real diff returns 1. Other failures say nothing about the bytes.
    return git_observation(argv, allow_negative=True).returncode == 0


def remote_head(tree, branch):
    ref = f"refs/heads/{branch}"
    output = git_out("-C", tree, "ls-remote", "origin", ref)
    if not output:
        return None
    sha, _, name = output.partition("\t")
    if name != ref or not re.fullmatch("[0-9a-f]{40}", sha):
        raise GitError(f"invalid ls-remote result for {ref}")
    return sha


def logged_result(step):
    try:
        with open(step["gate"]["log"], encoding="utf-8") as handle:
            lines = handle.read().strip().splitlines()
    except (OSError, UnicodeError):
        lines = []
    return lines[-1] if lines and lines[-1].startswith("RESULT: ") else None


def pending(work):
    """Resume only the planned branch in its own worktree, never reset a partially completed sweep."""
    tree = work["worktree"]
    if not os.path.isdir(tree) or git_out("-C", tree, "rev-parse", "--abbrev-ref", "HEAD") != work["branch"]:
        return None
    head = git_out("-C", tree, "rev-parse", "HEAD")
    remote = remote_head(tree, work["branch"])
    if head and head == remote:
        # A previous version could push, then fail to create the PR without recording
        # pre-gate commits. Obtain fresh evidence on the existing branch only if it
        # has no open PR. An unavailable remote is never permission to amend it.
        if any(not os.path.isfile(s["gate"]["exit"] + ".before") for s in work["steps"] if "gate" in s):
            try:
                existing = subprocess.run(["gh", "pr", "list", "--head", work["branch"], "--base", "main",
                                           "--state", "open", "--json", "url"], cwd=tree, capture_output=True, text=True)
                if not existing.returncode and json.loads(existing.stdout) == []:
                    return "incomplete"
            except (ValueError, OSError):
                pass
        return "pushed"
    if head and all(has_log(s) for s in work["steps"] if "gate" in s):
        return "unpushed"
    if head and os.path.exists(tree + ".logs/declared"):
        with open(tree + ".logs/declared", encoding="utf-8") as handle:
            declared, parent, checked = handle.read().split()
        verify_declaration(tree, declared, parent, checked)
        if git_out("-C", tree, "merge-base", declared, head) == declared:
            return "incomplete"
    return None


def has_log(step):
    return bool(logged_result(step) and os.path.isfile(step["gate"]["exit"]))


def payload(line, logic):
    """Accept only a live, navigated result with a verdict implied by the reported counts."""
    if not line or not line.startswith(("RESULT: PASS ", "RESULT: HOLD ")):
        return None
    try:
        _, status, raw = line.split(" ", 2)
        data = json.loads(raw, object_pairs_hook=campaign.locale_holds.unique_keys)
        release, cells = data["logic"], data["cells"]
        holds, gaps = data["holds"], data["navigation_gaps"]
        if (data["result"] == status and data["locale"] in LOCALES and data["mode"] == "live-navigation"
                and f"{release['version']} ({release['build']})" == logic
                and data["pushed"] is False and not data.get("failed_step")
                and re.fullmatch(r"[0-9a-f]{40}", data["commit"])
                and re.fullmatch("[0-9a-f]{64}", data["holds_sha256"])
                and isinstance(holds, dict) and all(k in campaign.locale_holds.KINDS and type(n) is int and n > 0
                                                   for k, n in holds.items())
                and isinstance(gaps, list) and all(isinstance(g, str) and g for g in gaps)
                and campaign.valid_cells(cells)):
            complete = (not holds and not gaps and cells["current"] > 0 and not any(cells[k] for k in campaign.GAPS)
                        and data.get("atlas") != "first_reading" and not data.get("atlas_missing")
                        and not data.get("remeasure"))
            if complete == (status == "PASS"):
                return data
    except (KeyError, TypeError, ValueError):
        pass
    return None


@functools.lru_cache(maxsize=1)
def reading_guard(tree):
    """Run the same AX role, attribute, match and path rules as the ledger guard, in this worktree."""
    spec = importlib.util.spec_from_file_location("drift_label_guard", Path(REPO, "Scripts/check-locale-labels-json.py"))
    guard = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(guard)
    guard.OBS = os.path.join(tree, "docs/observations")
    return guard


def verify_cells(tree, locale, labels):
    guard = reading_guard(tree)
    for name, entry in labels.items():
        state = entry["coverage"][locale]
        if state not in ("measured", "identifier"):
            continue
        readings = {v: p for v, p in entry.get("provenance", {}).items() if p["locale"] == locale}
        cell = dict(entry, coverage={locale: state}, provenance=readings)
        problems = guard.provenance_problems(name, cell)
        # An explicit coverage citation must stand on its own. A variant in
        # the same locale could otherwise hide a broken coverage record.
        if locale in entry.get("coverage_records", {}):
            cell = dict(cell, provenance={})
        problems += guard.coverage_problems(name, cell, [locale], locale_labels.COVERAGE_VALUES)
        if problems:
            raise ValueError(problems[0])


def committed_readings(tree, data, fresh):
    """The recorded commit must have filed this locale's own readings, under the release it reports."""
    commit, locale = data["commit"], data["locale"]
    if fresh:
        if git_out("-C", tree, "rev-parse", "HEAD") != commit:
            return False
    elif not git_matches("-C", tree, "merge-base", "--is-ancestor", commit, "HEAD"):
        return False

    def read(path, rev=commit):
        return json.loads(git_out("-C", tree, "show", f"{rev}:{path}"),
                          object_pairs_hook=campaign.locale_holds.unique_keys)

    record_glob = f"docs/observations/*-{locale}-*-census.json"
    raw_glob = f"docs/observations/evidence/*-{locale}-*.census.jsonl"
    changed = ("-C", tree, "diff-tree", "--no-commit-id", "-r", "--name-only", "--no-renames",
               "--diff-filter=AMT", commit, "--")
    raw = git_out(*changed, raw_glob).splitlines()
    # Check availability before any ledger validation can mistake a missing
    # local object for a product defect and send this gate back into Logic.
    try:
        captures = {path: census_evidence.load(Path(tree, path)) for path in raw}
    except (OSError, UnicodeError, census_evidence.UnhydratedCensus, census_evidence.DamagedCensus) as exc:
        raise GitError(f"cannot read saved census for {locale}: {exc}") from exc

    # A later locale may narrow a shared role or invalidate an earlier reading.
    # Check both what the gate claimed and what is actually about to be published.
    labels = "docs/locale/ui-labels.json"
    ledger = "docs/locale/holds.json"
    original = read(labels, commit + "^")
    claimed = read(labels)
    campaign.verify_roles(original, claimed)
    filed_ledger, current = read(ledger), read(ledger, "HEAD")
    try:
        available = {Path(p).name for p in git_out("-C", tree, "ls-tree", "-r", "--name-only",
                                                     commit, "--", "docs/observations").splitlines()}
        inputs = campaign.observed_inputs(tree, locale, claimed["logic"], available=available)
    except (OSError, UnicodeError, census_evidence.UnhydratedCensus, census_evidence.DamagedCensus) as exc:
        raise GitError(f"cannot read the retained inputs for {locale}: {exc}") from exc
    facts = campaign.summary(locale, claimed, filed_ledger, inputs)
    latest = read(labels, "HEAD")
    campaign.verify_roles(claimed, latest)
    declared = locale_labels.declared_logic(Path(tree, "Sources/LogicProMCP/Accessibility/AXLocalePolicy.swift"))
    pin = read("docs/canon/MANIFEST.json", "HEAD")["logic"]
    if (not declared or any(declared[k] != v or pin[k] != v for k, v in facts["logic"].items())
            or any(data[key] != value for key, value in facts.items())
            or campaign.summary(locale, latest, current, inputs) != facts
            or filed_ledger["holds"][locale] != current["holds"][locale]
            or locale_labels.currency_summary(latest["labels"], [locale], facts["logic"],
                                              os.path.join(tree, "docs/observations"))[locale] != facts["cells"]):
        return False
    verify_cells(tree, locale, latest["labels"])
    if claimed["labels"] != latest["labels"]:
        verify_cells(tree, locale, claimed["labels"])
    paths = git_out(*changed, record_glob)
    filed = {"navigation-free": {}, "navigation": {}}
    for path in paths.splitlines():
        kind = "navigation" if path.endswith("-navigated-census.json") else "navigation-free"
        filed[kind][Path(path).stem] = read(path)
    # A fully unresolved navigation still files a verified report with no records.
    readings = {}
    for path, census in captures.items():
        if git_out("-C", tree, "cat-file", "--batch-check=%(objecttype)", input_text=f"{commit}:{path}\n") != "blob":
            return False
        kind = census["kind"]
        rel = Path(path).relative_to("docs/observations").as_posix()
        if (census["census"] and rel not in inputs["evidence"]):
            return False
        if (kind not in filed or kind in readings or census["host"].get("binding") == "unknown"
                or not records.verify_records(census, rel, filed[kind])):
            return False
        readings[kind] = census
    if readings.keys() != filed.keys():
        return False
    # The gate starts clean and makes exactly one commit. Its verified parent
    # has the menu vocabulary at navigation time, before any new translations.
    plan = require_compatible_worker(tree, capture=commit)
    gaps = campaign.check_pair(tree, readings, locale, facts["logic"], plan, original)
    if gaps != data["navigation_gaps"]:
        return False
    # Include newly added readings too. A diff limited to the original
    # paths would miss an unsupported surface added after a valid gate.
    return git_matches("-C", tree, "diff", "--quiet", commit, "--", record_glob, raw_glob)


def checked_result(work, step, fresh=False):
    """Apply the same checks before counting a live gate or a saved gate on publication retry."""
    locale = step["locale"]
    line = logged_result(step)
    reason = "missing or inconsistent campaign result"
    try:
        if line and line.startswith("RESULT: FAIL "):
            failure = json.loads(line.split(" ", 2)[2], object_pairs_hook=campaign.locale_holds.unique_keys)
            if failure["locale"] == locale and failure["result"] == "FAIL":
                return line
        data = payload(line, work["logic"])
        if data and data["locale"] == locale:
            reason = "campaign exit was missing or inconsistent"
            code = "0" if data["result"] == "PASS" else "10"
            with open(step["gate"]["exit"], encoding="utf-8") as handle:
                actual = handle.read().strip()
            if actual == code:
                reason = "campaign readings do not match a new commit by this gate"
                with open(step["gate"]["exit"] + ".before", encoding="utf-8") as handle:
                    before = handle.read().strip()
                tree, commit = work["worktree"], data["commit"]
                if (re.fullmatch("[0-9a-f]{40}", before) and before != commit
                        and git_out("-C", tree, "cat-file", "--batch-check=%(objecttype)",
                                    input_text=commit + "\n") == "commit"
                        and git_out("-C", tree, "show", "-s", "--format=%P", commit) == before
                        and committed_readings(tree, data, fresh)):
                    return line
    except (OSError, KeyError, ValueError, TypeError, IndexError, AttributeError) as error:
        reason += f": {str(error)[:200]}"
    return campaign.result_line("FAIL", {"locale": locale, "reason": reason})


def resume(work, state="pushed"):
    """The publication steps left, with the checked RESULT lines the campaigns logged."""
    require_compatible_worker(work["worktree"])
    gates = [s for s in work["steps"] if "gate" in s]
    remaining, logged = [], []
    for step in gates:
        result = checked_result(work, step)
        # An interrupted retry may already have committed its last non-Korean
        # locale, but not yet relaunched Korean. Invalidate the old Korean result
        # before starting any retry so the next owner also knows to finish it.
        if state != "pushed" and (result.startswith("RESULT: FAIL ") or (remaining and step["locale"] == "ko-KR")):
            remaining.append(step)
        else:
            logged.append(result)
    keep = ("pr",) if state == "pushed" else ("push", "pr")
    return dict(work, steps=remaining + [s for s in work["steps"] if s["step"] in keep],
                logged=logged, gates=gates)


def verdict(results, logic):
    """Count only unambiguous results. Canon-derived cells are coverage, not live measurements."""
    passed, seen, duplicate = {}, set(), set()
    for line in results:
        try:
            locale = json.loads(line.split(" ", 2)[2])["locale"]
        except (IndexError, KeyError, TypeError, ValueError):
            continue
        if locale not in LOCALES:
            continue
        if locale in seen:
            duplicate.add(locale)
        seen.add(locale)
        data = payload(line, logic)
        if data and data["result"] == "PASS":
            passed[locale] = data["cells"]
    for loc in duplicate:
        passed.pop(loc, None)
    missing = [loc for loc in LOCALES if loc not in passed]
    if not missing:
        current = sum(c["current"] for c in passed.values())
        derived = sum(c["derived"] for c in passed.values())
        return (f"Logic {logic} label campaigns: all {len(LOCALES)} locales PASS, "
                f"{current} cells measured live, {derived} derived from the canon")
    return (f"Logic {logic} NOT fully verified: {len(LOCALES) - len(missing)}/{len(LOCALES)} locales PASS, "
            f"not yet: {', '.join(missing)}")


def pr_body(results, cited, branch):
    """The drift pull request's body: every campaign RESULT line, and a citation the branch's records carry."""
    logic = branch.split("drift/logic-", 1)[-1].replace("-", " (", 1) + ")"
    lines = [f"Logic drift answered on `{branch}` by the drift agent: the declaration is bumped, the canon",
             "re-ingested and every locale campaign run on the installed Logic.", "",
             f"**{verdict(results, logic)}**", "", "## Campaign results", ""]
    lines += [f"- `{line}`" for line in results] or ["- no campaign left a RESULT line"]
    if cited:
        ref, value = cited
        lines += ["", "The records this branch writes cite Logic's own bytes, for example:", "", ref, "", value]
    return "\n".join(lines) + "\n"


def citations_in(doc):
    """Every `(reference, value)` a record states together: `{"ref", "value"}` or `{"ref", "values": [...]}`."""
    if isinstance(doc, dict):
        ref = doc.get("ref")
        if isinstance(ref, str) and ref.startswith("logic-canon://"):
            values = doc.get("values") if isinstance(doc.get("values"), list) else [doc.get("value")]
            for value in values:
                if isinstance(value, str) and value.strip():
                    yield ref, value
        for child in doc.values():
            yield from citations_in(child)
    elif isinstance(doc, list):
        for child in doc:
            yield from citations_in(child)


def first_citation(tree):
    """A reference and its value from an observation record the branch adds or replaces against origin/main."""
    names = git_out("-C", tree, "diff", "--name-only", "--diff-filter=AMR", "origin/main...HEAD", "--",
                    "docs/observations").splitlines()
    for rel in names:
        if rel.endswith(".json"):
            try:
                with open(os.path.join(tree, rel), encoding="utf-8") as handle:
                    found = next(citations_in(json.load(handle)), None)
            except (OSError, ValueError):
                continue
            if found:
                return found
    return None


def open_pr(step, results, head):
    """Write the body, run CI's body check on it, and open the pull request. None, or why it was not opened."""
    tree, branch = step["cwd"], step["branch"]
    os.makedirs(os.path.dirname(step["body"]), exist_ok=True)
    with open(step["body"], "w", encoding="utf-8") as handle:
        handle.write(pr_body(results, first_citation(tree), branch))
    changed = step["body"] + ".changed"
    with open(changed, "w", encoding="utf-8") as handle:
        handle.write(git_out("-C", tree, "diff", "--name-only", f"origin/main...{head}") + "\n")
    try:
        if remote_head(tree, branch) != head:
            return "remote branch does not match the checked commit"
        # Only an open PR from this branch into main, at this very commit, is the one this run would open.
        lookup = ["gh", "pr", "list", "--head", branch, "--base", "main", "--state", "open",
                  "--json", "url,headRefOid,isCrossRepository", "-q",
                  f'.[] | select(.headRefOid == "{head}" and .isCrossRepository == false) | .url']
        existing = subprocess.run(lookup, cwd=tree, capture_output=True, text=True)
        if existing.returncode:
            return existing.stderr.strip()[:300] or "cannot verify open pull requests"
        if existing.stdout.strip():
            return None
        for argv in ([sys.executable, "Scripts/check-canon-citations.py", "--text", step["body"], "--changed", changed],
                     ["gh", "pr", "create", "--base", "main", "--head", branch, "--title", step["title"],
                      "--body-file", step["body"]]):
            if argv[0] == "gh" and remote_head(tree, branch) != head:
                return "remote branch changed before PR creation"
            done = subprocess.run(argv, cwd=tree, capture_output=True, text=True)
            if done.returncode != 0:
                return (done.stderr or done.stdout).strip()[:300] or f"{argv[1]} exited {done.returncode}"
        readback = subprocess.run(lookup, cwd=tree, capture_output=True, text=True)
        if readback.returncode or not readback.stdout.strip() or remote_head(tree, branch) != head:
            return "could not confirm an open pull request on the checked commit"
    except OSError as exc:
        return str(exc)
    return None


def remember_gate(tree, before, result, logic):
    """Keep the verified edge if a later retry replaces this locale's log."""
    data = payload(result, logic)
    if not data:
        raise GitError("cannot retain an unverified gate")
    path = Path(tree + ".logs", "verified-" + data["commit"])
    path.write_text(before + " " + data["locale"] + "\n", encoding="utf-8")


def retained_readings(tree):
    """Only earlier complete captures the final readings cannot replace."""
    _, kept = census_pack.prune(tree, dry_run=True, repoint=True)
    if not kept:
        return set()
    owners = census_evidence.owners(os.path.join(tree, "docs", "observations"))
    result = set()
    for rel, required in kept:
        if required:
            result.add(rel)
            result.update(os.path.relpath(path, tree) for path, _ in owners[os.path.join(tree, rel)])
    return result


def declaration_tree(tree, parent):
    """Stage only the release declaration and the canon extractor's generated files."""
    paths = ["Sources/LogicProMCP/Accessibility/AXLocalePolicy.swift",
             "docs/qualification/not-qualified-logic13.json", "docs/qualification/NOT_QUALIFIED_ON_LOGIC13.md",
             "docs/canon/MANIFEST.json"]
    manifest = json.loads(Path(tree, paths[-1]).read_text(encoding="utf-8"))
    for artifact in manifest["artifacts"]:
        if not re.fullmatch(r"(?:index/[\w.-]+\.tsv|absence/[\w.-]+\.u32|ledger/(?:presence|casefold)\.tsv)", artifact):
            raise GitError("unexpected canon artifact path")
        paths.append("docs/canon/" + artifact)
    if git_out("-C", tree, "rev-parse", "HEAD") != parent:
        raise GitError("release declaration parent changed")
    git_out("-C", tree, "add", "--", *paths)
    checked = git_out("-C", tree, "write-tree")
    changed = git_out("-C", tree, "diff", "--no-renames", "--name-only", parent, checked, "--").splitlines()
    if (not changed or set(changed) - set(paths) or not git_matches("-C", tree, "diff", "--quiet", checked, "--")
            or git_out("-C", tree, "ls-files", "--others", "--exclude-standard")):
        raise GitError("unrelated edit while declaring the release")
    return checked


def verify_declaration(tree, declared, parent, checked):
    if (not all(re.fullmatch("[0-9a-f]{40}", value) for value in (declared, parent, checked))
            or git_out("-C", tree, "show", "-s", "--format=%P %T", declared) != f"{parent} {checked}"):
        raise GitError("release declaration does not match the fetched parent and checked tree")


def check_publication(work, head, results):
    """Every intervening commit needs a gate. Old retries may not add unverified records."""
    tree = work["worktree"]
    logs = Path(tree + ".logs")
    declared, parent, checked = (logs / "declared").read_text(encoding="utf-8").split()
    verify_declaration(tree, declared, parent, checked)
    current = {}
    for result in results:
        data = payload(result, work["logic"])
        if not data:
            raise GitError("invalid publication result")
        current[data["commit"]] = data["locale"]
    if (head not in current or len(current) != len(LOCALES) or set(current.values()) != set(LOCALES)):
        raise GitError("unowned publication tip or incomplete locale results")

    def additions(parent, commit):
        # prune --repoint removes superseded records. Only files still
        # present in the published tree can be claimed as new evidence.
        changes = git_out("-C", tree, "diff", "--name-status", "--no-renames",
                          "--diff-filter=AMT", parent, commit, "--", "docs/observations")
        names = set()
        for line in changes.splitlines():
            status, _, path = line.partition("\t")
            if status not in ("A", "M") or not path:
                raise GitError("unexpected observation change during the campaign")
            if path != "docs/observations/RATCHETS.json":
                names.add(path)
        return names

    history = git_out("-C", tree, "rev-list", "--parents", "--reverse", declared + ".." + head)
    previous = declared
    verified, prior = set(), []
    for edge in history.splitlines():
        commit, *parents = edge.split()
        if parents != [previous]:
            raise GitError("publication history is not a chain from the declared release")
        if commit in current:
            locale = current.pop(commit)
            for name in additions(previous, commit):
                if not re.fullmatch(rf"docs/observations/(?:[^/]+-{locale}-.+-census\.json|"
                                    rf"evidence/[^/]+-{locale}-(?:navigation-free|navigation)\.census\.jsonl)", name):
                    raise GitError(f"unowned reading in {locale}: {name}")
                verified.add(name)
        else:
            proof = logs / ("verified-" + commit)
            receipt = proof.read_text(encoding="utf-8") if proof.is_file() else ""
            locale = next((loc for loc in LOCALES if receipt == previous + " " + loc + "\n"), None)
            if not locale:
                raise GitError(f"unowned campaign commit {commit}")
            prior.append((previous, commit, locale))
        previous = commit
    outside = additions(declared, head) - verified
    if outside and prior:
        # A partial retry can lawfully retain a different opener or an
        # unchanged citation. Do not extend that permission to other edits.
        needed = retained_readings(tree)
        for parent, commit, locale in prior:
            for name in outside & needed & additions(parent, commit):
                if (f"-{locale}-" in Path(name).name
                        and git_matches("-C", tree, "diff", "--quiet", commit, head, "--", name)):
                    outside.remove(name)
    if current or previous != head or outside:
        raise GitError("publication includes readings outside the final verified gates")


def run_plan(work, out):
    """Execute the plan; return each campaign's RESULT line (a FAIL line stands in for one that left none)."""
    results = list(work.get("logged") or [])
    try:
        _run_plan(work, out, results)
    except (OSError, GitError, ValueError) as error:
        work["unpublished"] = True
        results.append(campaign.result_line("FAIL", {"failed_step": "drift", "reason": str(error)}))
    return results


def _run_plan(work, out, results):
    gates = work.get("gates") or [s for s in work["steps"] if "gate" in s]
    checked_head = fetched = None
    if work.get("gates") and any("gate" in s for s in work["steps"]):
        require_compatible_worker(work["worktree"])
        for step in gates:
            if step["locale"] == "ko-KR":
                Path(step["gate"]["exit"] + ".before").unlink(missing_ok=True)
    for step in work["steps"]:
        out(f"agent: {step['step']}")
        if "gate" in step:
            require_compatible_worker(work["worktree"])
            before = git_out("-C", work["worktree"], "rev-parse", "HEAD")
            with open(step["gate"]["exit"] + ".before", "w", encoding="utf-8") as handle:
                handle.write(before)
            if not re.fullmatch("[0-9a-f]{40}", before) or not run_gate(step["gate"]):
                results.append(campaign.result_line("FAIL", {"locale": step["locale"], "reason": "Aqua gate failed"}))
                work["unpublished"] = True
                break
            result = checked_result(work, step, fresh=True)
            results.append(result)
            if result.startswith("RESULT: FAIL "):
                work["unpublished"] = True
                break
            remember_gate(work["worktree"], before, result, work["logic"])
            continue
        if step["step"] == "push" and not first_citation(step["cwd"]):
            # Preserve the branch and readings for diagnosis even when no citation is readable.
            work["unpublished"] = True
            results.append('RESULT: FAIL {"failed_step":"push","reason":"no campaign produced citable evidence; nothing was pushed"}')
            break
        if step["step"] in ("push", "pr"):
            tree = step["cwd"]
            require_compatible_worker(tree)
            head = git_out("-C", tree, "rev-parse", "HEAD")
            if checked_head is None:
                if git_out("-C", tree, "status", "--porcelain"):
                    raise ValueError("publication worktree has uncommitted changes")
                if gates:
                    results[:] = [checked_result(work, s) for s in gates]
                    if any(line.startswith("RESULT: FAIL ") for line in results):
                        work["unpublished"] = True
                        break
                    check_publication(work, head, results)
                    # Regenerate from Swift and the canon in the exact publication tree.
                    env = os.environ.copy()
                    env.pop("LPM_OBSERVATIONS_DIR", None)
                    check = subprocess.run([sys.executable, "Scripts/check-locale-labels-json.py"], cwd=tree,
                                           capture_output=True, text=True, env=env)
                    if check.returncode:
                        raise ValueError((check.stdout or check.stderr).strip()[:300] or "invalid label evidence")
                base = git_out("-C", tree, "merge-base", head, "origin/main")
                if (not base or subprocess.run([campaign.PREFLIGHT, tree, base, head], cwd=tree).returncode
                        or git_out("-C", tree, "status", "--porcelain")):
                    work["unpublished"] = True
                    results.append(campaign.result_line("FAIL", {"failed_step": "preflight",
                                                                  "reason": "publication preflight refused"}))
                    break
                checked_head = head
            if (git_out("-C", tree, "rev-parse", "HEAD") != checked_head
                    or git_out("-C", tree, "rev-parse", "--abbrev-ref", "HEAD") != work["branch"]):
                work["unpublished"] = True
                results.append(campaign.result_line("FAIL", {"failed_step": step["step"], "reason": "HEAD changed"}))
                break
            stage = step["step"]
            require_compatible_worker(tree)
            try:
                if stage == "pr":
                    stage = "lfs"
                    campaign.verify_remote_evidence(tree, checked_head)
                    stage = "pr"
                    why = open_pr(step, results, checked_head)
                    if why:
                        raise GitError(why)
                else:
                    # Never resolve a symbolic name again after preflight, even if LFS takes hours.
                    ref = f"refs/heads/{work['branch']}"
                    stage = "lfs"
                    git_out("-C", tree, "lfs", "push", "origin", checked_head)
                    campaign.verify_remote_evidence(tree, checked_head)
                    stage = "push"
                    git_out("-C", tree, "push", "origin", f"{checked_head}:{ref}")
                    stage = "readback"
                    if remote_head(tree, work["branch"]) != checked_head:
                        raise GitError(f"{ref} does not point to the checked commit after push")
            except (OSError, GitError, ValueError) as error:
                work["unpublished"] = True
                results.append(campaign.result_line("FAIL", {"failed_step": stage, "reason": str(error)}))
                break
            continue
        command = step["run"]
        if step["step"] == "worktree":
            if not fetched or not command.endswith(" origin/main"):
                raise GitError("missing fetched main for the drift worktree")
            command = command.removesuffix("origin/main") + fetched
        if step["step"] == "declare":
            checked = declaration_tree(step["cwd"], fetched)
        done = subprocess.run(command, shell=True, cwd=step.get("cwd"), capture_output=True, text=True)
        if step["step"] == "fetch" and done.returncode == 0:
            fetched = git_out("-C", work["repo"], "rev-parse", "FETCH_HEAD^{commit}")
            if not re.fullmatch("[a-f0-9]{40}", fetched) or fetched != git_out(
                    "-C", work["repo"], "rev-parse", "refs/remotes/origin/main"):
                raise GitError("cannot identify the fetched main")
        if step["step"] == "declare" and done.returncode == 0:
            tree = step["cwd"]
            declared = git_out("-C", tree, "rev-parse", "HEAD")
            verify_declaration(tree, declared, fetched, checked)
            if git_out("-C", tree, "status", "--porcelain"):
                raise GitError("worktree changed during the release declaration")
            os.makedirs(tree + ".logs", exist_ok=True)
            for gate_step in gates:
                for key in ("log", "exit"):
                    try:
                        os.remove(gate_step["gate"][key])
                    except FileNotFoundError:
                        pass
            with open(tree + ".logs/declared", "w", encoding="utf-8") as handle:
                handle.write(f"{declared} {fetched} {checked}")
        if done.returncode != 0:
            results.append('RESULT: FAIL {"failed_step":"%s","reason":%s}' % (step["step"], json.dumps(done.stderr.strip()[:300])))
            if step["step"] in ("fetch", "worktree", "bump", "canon", "declare"):
                work["unpublished"] = True
                break
