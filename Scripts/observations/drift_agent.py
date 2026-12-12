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
import json
import os
import plistlib
import re
import shlex
import subprocess
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.dirname(os.path.dirname(HERE))
sys.path.insert(0, HERE)
import live_lock  # noqa: E402
import locale_campaign as campaign  # noqa: E402
from locale_campaign import LOCALES  # noqa: E402
import census_evidence  # noqa: E402

AGENT_LABEL = "ai.lpm.logic-build-drift"
AGENT_PLIST = os.path.expanduser(f"~/Library/LaunchAgents/{AGENT_LABEL}.plist")
LOGIC_PLIST = "/Applications/Logic Pro.app/Contents/Info.plist"
BUZZ_CHANNEL = "6dcb2a67-b130-4c3c-8280-c32756a1c26a"
BUZZ_IDENTITY = "cto-logic-pro-mcp"
GATE = ("tmux", "-L", "logic-aqua")
WORKTREES = os.path.expanduser("~/worktrees/logic-pro-mcp")
INTERVAL_SECONDS = 3600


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
        "EnvironmentVariables": {"PATH": "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:" + os.path.expanduser("~/.local/bin")},
    }
    return plistlib.dumps(payload).decode("utf-8")


def install(repo=REPO, plist_path=AGENT_PLIST, load=True):
    """Write the plist and load it. Returns the launchctl commands (run, or only listed with load=False)."""
    os.makedirs(os.path.dirname(plist_path), exist_ok=True)
    with open(plist_path, "w", encoding="utf-8") as handle:
        handle.write(plist_text(repo))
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
    """`inner` run in the Aqua tmux gate, and the command that waits for it."""
    log, exit_file = os.path.join(log_dir, f"{tag}.log"), os.path.join(log_dir, f"{tag}.exit")
    channel = f"lpm-drift-{os.getpid()}-{tag}"
    typed = (f"( {inner} ) > {shlex.quote(log)} 2>&1; echo $? > {shlex.quote(exit_file)}; "
             f"{' '.join(GATE)} wait-for -S {channel}")
    send = " ".join(shlex.quote(a) for a in (*GATE, "new-window", "-d", "-t", "gate", "-n", tag, typed))
    return {"send": send, "wait": " ".join(shlex.quote(a) for a in (*GATE, "wait-for", channel)),
            "log": log, "exit": exit_file}


def plan(installed, repo=REPO, agent_pid=None):
    """Every step the agent runs for a drift to `installed` (version, build), in order, as data."""
    version, build = installed
    branch = branch_for(version, build)
    tree = os.path.join(WORKTREES, f"drift-{version}-{build}")
    # Beside the checkout, not in it: a campaign starts by refusing any `git status --porcelain` output.
    log_dir = tree + ".logs"
    q = shlex.quote
    # Navigation is part of a campaign once the navigation census exists in the tree being driven.
    navigate = " --navigate" if os.path.exists(os.path.join(repo, "Scripts", "observations", "nav-census.py")) else ""
    steps = [
        {"step": "fetch", "run": f"git -C {q(repo)} fetch origin main"},
        {"step": "worktree", "run": f"git -C {q(repo)} worktree add -B {q(branch)} {q(tree)} origin/main"},
        {"step": "bump", "cwd": tree,
         "run": f"python3 Scripts/logic-build-drift.py --bump {q(version)} {q(build)}"},
        {"step": "canon", "cwd": tree, "run": "python3 Scripts/logic_canon.py build"},
        {"step": "declare", "cwd": tree,
         "run": "git add -A && git commit -q -m " + q(f"feat(locale): declare Logic {version} ({build}) and re-ingest the canon")},
    ]
    for locale in LOCALES:
        steps.append({"step": f"campaign:{locale}", "locale": locale, "gate": gate_command(
            f"cd {q(tree)} && LPM_LIVE_LOCK={q(live_lock.lock_path())} LPM_LIVE_LOCK_INHERITED={agent_pid or os.getpid()} "
            f"Scripts/observations/locale-campaign.sh {locale} "
            f"{navigate.strip()} --no-push", f"campaign-{locale}", log_dir)})
    steps.append({"step": "push", "cwd": tree, "run": "git lfs push origin HEAD && git push -u origin HEAD"})
    body = os.path.join(log_dir, "pr-body.md")
    title = f"feat(locale): declare Logic {version} ({build}) and re-ingest the canon"
    steps.append({"step": "pr", "cwd": tree, "body": body, "title": title,
                  "branch": branch, "run": f"gh pr create --base main --head {q(branch)} --title {q(title)} --body-file {q(body)}"})
    return {"branch": branch, "worktree": tree, "steps": steps, "repo": repo, "logic": f"{version} ({build})"}


def buzz_command(text):
    """`(argv, env)` of the message post: `BUZZ_IDENTITY=... buzz messages send --channel <id> --content <text>`."""
    return ["buzz", "messages", "send", "--channel", BUZZ_CHANNEL, "--content", text], {"BUZZ_IDENTITY": BUZZ_IDENTITY}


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
                out(f"      then: {step['gate']['wait']}   (its RESULT line is the last line of {step['gate']['log']})")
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
    try:
        if runner is None:
            state = pending(work)
            if state:
                out(f"agent: {work['branch']} was {state}; resuming at the " + ("pull request" if state == "pushed" else "push"))
                work = resume(work, state)
        results = (runner or run_plan)(work, out)
    finally:
        lock.release(pid=os.getpid())
    logic = f"{installed_now[0]} ({installed_now[1]})"
    argv, env = buzz_command(f"Logic {logic} drift on {work['branch']}: {verdict(results, logic)}\n" + "\n".join(results))
    (poster or (lambda a, e: subprocess.run(a, env=dict(os.environ, **e))))(argv, env)
    # Not published (push or pull request failed) is a failed run, whatever the RESULT lines say.
    return 1 if work.get("unpublished") else 0


def git_out(*argv):
    return subprocess.run(["git", *argv], capture_output=True, text=True).stdout.strip()


def logged_result(step):
    try:
        with open(step["gate"]["log"], encoding="utf-8") as handle:
            lines = handle.read().strip().splitlines()
    except (OSError, UnicodeError):
        lines = []
    return lines[-1] if lines and lines[-1].startswith("RESULT: ") else None


def pending(work):
    """`pushed` (only the PR is left), `unpushed` (every campaign ran, the push did not land), or None.

    Only the planned branch checked out in the planned worktree counts; anything else starts over.
    """
    tree = work["worktree"]
    if not os.path.isdir(tree) or git_out("-C", tree, "rev-parse", "--abbrev-ref", "HEAD") != work["branch"]:
        return None
    head = git_out("-C", tree, "rev-parse", "HEAD")
    remote = git_out("-C", tree, "ls-remote", "origin", f"refs/heads/{work['branch']}").split("\t")[0]
    if head and head == remote:
        return "pushed"
    if head and all(logged_result(s) for s in work["steps"] if "gate" in s):
        return "unpushed"
    return None


def pass_payload(line, logic):
    """A PASS must describe a live, navigated run of the requested release with no outstanding gaps."""
    if not line or not line.startswith("RESULT: PASS "):
        return None
    try:
        data = json.loads(line[len("RESULT: PASS "):])
        release, cells = data["logic"], data["cells"]
        if (data["result"] == "PASS" and data["locale"] in LOCALES and data["mode"] == "live-navigation"
                and f"{release['version']} ({release['build']})" == logic
                and data["pushed"] is False and not data.get("failed_step")
                and re.fullmatch(r"[0-9a-f]{40}", data["commit"])
                and data["holds"] == {} and campaign.valid_cells(cells) and not any(cells[k] for k in campaign.GAPS)):
            return data
    except (KeyError, TypeError, ValueError):
        pass
    return None


def committed_readings(tree, data, fresh):
    """The recorded commit must have filed this locale's own readings, under the release it reports."""
    commit, locale = data["commit"], data["locale"]
    if fresh:
        if git_out("-C", tree, "rev-parse", "HEAD") != commit:
            return False
    elif subprocess.run(["git", "-C", tree, "merge-base", "--is-ancestor", commit, "HEAD"],
                        capture_output=True).returncode:
        return False

    def read(path):
        return json.loads(git_out("-C", tree, "show", f"{commit}:{path}"))

    facts = campaign.summary(locale, read("docs/locale/ui-labels.json"), read("docs/locale/holds.json"))
    if any(data[key] != value for key, value in facts.items()):
        return False
    paths = git_out("-C", tree, "diff-tree", "--no-commit-id", "-r", "--name-only", "--diff-filter=AM",
                    commit, "--", f"docs/observations/*-{locale}-*-census.json")
    evidence = {}
    for path in paths.splitlines():
        record = read(path)
        host = record["host"]
        if (host["locale"] != locale or any(host[key] != value for key, value in facts["logic"].items())
                or host.get("binding") == "unknown" or record["observations"][0]["rows"] <= 0):
            return False
        kind = "navigation" if path.endswith("-navigated-census.json") else "navigation-free"
        for rel in record["evidence"]:
            if re.fullmatch(rf"evidence/[^/]+-{locale}-{kind}\.census\.jsonl", rel):
                evidence["docs/observations/" + rel] = kind
    if set(evidence.values()) != {"navigation-free", "navigation"}:
        return False
    # Read the materialized LFS rows. A record alone cannot tell whether a census was
    # truncated, filed under the wrong language, or replaced after the reported commit.
    for path, kind in evidence.items():
        if subprocess.run(["git", "-C", tree, "cat-file", "-e", f"{commit}:{path}"], capture_output=True).returncode:
            return False
        census = census_evidence.load(os.path.join(tree, path))
        host = census["host"]
        if (not census["census"] or census["kind"] != kind or host["locale"] != locale
                or any(host[key] != value for key, value in facts["logic"].items())):
            return False
    return subprocess.run(["git", "-C", tree, "diff", "--quiet", commit, "--", *paths.splitlines(), *evidence],
                          capture_output=True).returncode == 0


def checked_result(work, step, fresh=False):
    """Apply the same checks before counting a live gate or a saved gate on publication retry."""
    locale = step["locale"]
    line = logged_result(step)
    if line and line.startswith(("RESULT: FAIL ", "RESULT: HOLD ")):
        return line
    reason = "missing or inconsistent campaign result"
    try:
        data = pass_payload(line, work["logic"])
        if data and data["locale"] == locale:
            reason = "campaign exit was missing or unsuccessful"
            with open(step["gate"]["exit"], encoding="utf-8") as handle:
                if handle.read().strip() == "0":
                    reason = "campaign readings do not match the recorded commit on this branch"
                    if committed_readings(work["worktree"], data, fresh):
                        return line
    except (OSError, KeyError, ValueError, TypeError, IndexError, AttributeError):
        pass
    return campaign.result_line("FAIL", {"locale": locale, "reason": reason})


def resume(work, state="pushed"):
    """The publication steps left, with the checked RESULT lines the campaigns logged."""
    logged = [checked_result(work, s) for s in work["steps"] if "gate" in s]
    keep = ("pr",) if state == "pushed" else ("push", "pr")
    return dict(work, steps=[s for s in work["steps"] if s["step"] in keep], logged=logged)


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
        data = pass_payload(line, logic)
        if data:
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
    names = subprocess.run(["git", "-C", tree, "diff", "--name-only", "--diff-filter=AMR", "origin/main...HEAD", "--",
                            "docs/observations"], capture_output=True, text=True).stdout.split()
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


def open_pr(step, results):
    """Write the body, run CI's body check on it, and open the pull request. None, or why it was not opened."""
    tree, branch = step["cwd"], step["branch"]
    os.makedirs(os.path.dirname(step["body"]), exist_ok=True)
    with open(step["body"], "w", encoding="utf-8") as handle:
        handle.write(pr_body(results, first_citation(tree), branch))
    changed = step["body"] + ".changed"
    with open(changed, "w", encoding="utf-8") as handle:
        handle.write(subprocess.run(["git", "-C", tree, "diff", "--name-only", "origin/main...HEAD"],
                                    capture_output=True, text=True).stdout)
    try:
        head = subprocess.run(["git", "-C", tree, "rev-parse", "HEAD"], capture_output=True, text=True).stdout.strip()
        # Only an open PR from this branch into main, at this very commit, is the one this run would open.
        existing = subprocess.run(["gh", "pr", "list", "--head", branch, "--base", "main", "--state", "open",
                                   "--json", "url,headRefOid", "-q", f'.[] | select(.headRefOid == "{head}") | .url'],
                                  cwd=tree, capture_output=True, text=True)
        if existing.returncode == 0 and existing.stdout.strip():
            return None
        for argv in ([sys.executable, "Scripts/check-canon-citations.py", "--text", step["body"], "--changed", changed],
                     ["gh", "pr", "create", "--base", "main", "--head", branch, "--title", step["title"],
                      "--body-file", step["body"]]):
            done = subprocess.run(argv, cwd=tree, capture_output=True, text=True)
            if done.returncode != 0:
                return (done.stderr or done.stdout).strip()[:300] or f"{argv[1]} exited {done.returncode}"
    except OSError as exc:
        return str(exc)
    return None


def run_plan(work, out):
    """Execute the plan; return each campaign's RESULT line (a FAIL line stands in for one that left none)."""
    results = list(work.get("logged") or [])
    for step in work["steps"]:
        out(f"agent: {step['step']}")
        if "gate" in step:
            gate = step["gate"]
            os.makedirs(os.path.dirname(gate["log"]), exist_ok=True)
            for path in (gate["log"], gate["exit"]):
                try:
                    os.remove(path)
                except FileNotFoundError:
                    pass
            if subprocess.run(gate["send"], shell=True).returncode or subprocess.run(gate["wait"], shell=True).returncode:
                results.append(campaign.result_line("FAIL", {"locale": step["locale"], "reason": "Aqua gate failed"}))
                work["unpublished"] = True
                break
            results.append(checked_result(work, step, fresh=True))
            continue
        if step["step"] == "push" and not first_citation(step["cwd"]):
            # Nothing citable means no campaign produced evidence: publish nothing, and drop the tree so
            # the next run starts over instead of resuming a branch with only a declaration on it.
            work["unpublished"] = True
            results.append('RESULT: FAIL {"failed_step":"push","reason":"no campaign produced citable evidence; nothing was pushed"}')
            subprocess.run(["git", "-C", work.get("repo", REPO), "worktree", "remove", "--force", step["cwd"]],
                           capture_output=True, text=True)
            break
        if step["step"] == "pr":
            why = open_pr(step, results)
            if why:
                work["unpublished"] = True
                results.append('RESULT: FAIL {"failed_step":"pr","reason":%s}' % json.dumps(why))
            continue
        done = subprocess.run(step["run"], shell=True, cwd=step.get("cwd"), capture_output=True, text=True)
        if done.returncode != 0:
            results.append('RESULT: FAIL {"failed_step":"%s","reason":%s}' % (step["step"], json.dumps(done.stderr.strip()[:300])))
            if step["step"] in ("fetch", "worktree", "bump", "canon", "declare", "push"):
                work["unpublished"] = True
                break
    return results
