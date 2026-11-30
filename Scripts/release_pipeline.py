#!/usr/bin/env python3
"""The whole release as one resumable command: Scripts/release-pipeline.sh vX.Y.Z [options].

    --from STAGE   start at STAGE (default: preflight)
    --until STAGE  stop after STAGE (default: verify)
    --pr N         the pull request `land` brings in (default: the one from release/vX.Y.Z)
    --dry-run      every read and local computation; no push, PR, dispatch, tag, merge or deploy

Stages, in order. Each decides "already done" from the world (git refs, the GitHub API, files at
origin/main, public URLs), never from a record this program wrote, and ends with one line

    RESULT stage=<name> status=<done|skipped|held|failed> detail=<short>

(`verify` prints one such line per fact it reads back.) Exit 0 unless a stage failed (1) or was
held (3). Re-running the same command resumes: finished stages answer `skipped`.

    preflight         clean main == origin/main, gh auth, version > latest stable, tag absent, no hold
    cut               release/vX from origin/main: bump version pins, CHANGELOG, checks, push, PR
    land              PR onto main: update branch, CI of the exact head, native, merge commit
    candidate         dispatch release.yml for origin/main's head; wait; read the run id back
    qualify-and-tag   Scripts/release.sh qualifies once; tag only for that sha and run, no hold
    publish-verify    the tag-push run, then release/Latest/assets/archive sha256 against SHA256SUMS
    metadata          Formula, server.json, README published wording, pinned test; PR; land
    registry          dispatch publish-mcp.yml for the merged sha; wait; read the registry back
    docs              README "What changed" from CHANGELOG, roadmap issue states; PR; land
    site              the landing site's facts file and deploy (see the stage for what the site lacks)
    verify            read the world back: tag, release, Formula, registry, README, site
"""
import contextlib
import datetime
import hashlib
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import time
import urllib.request
from pathlib import Path

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import release_notes  # noqa: E402

REPO = "MongLong0214/logic-pro-mcp"
SITE_REPO = "MongLong0214/logic-pro-mcp-site"
SITE_URL = "https://logicpromcp.com"
REGISTRY_URL = "https://registry.modelcontextprotocol.io/v0/servers"
REGISTRY_NAME = "io.github.MongLong0214/logic-pro-mcp"
ASSET = "LogicProMCP-macOS-universal.tar.gz"
ROOT = Path(__file__).resolve().parent.parent
GH = os.environ.get("LPM_GH_BIN", "gh")
SEMVER = re.compile(r"^v(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$")
STAGES = ["preflight", "cut", "land", "candidate", "qualify-and-tag", "publish-verify",
          "metadata", "registry", "docs", "site", "verify"]
DEVELOPER_DIR = "/Library/Developer/CommandLineTools"
POLL_LIMIT = int(os.environ.get("LPM_POLL_LIMIT_SECONDS", str(8 * 3600)))
sleep = time.sleep  # a test seam


class Stop(Exception):
    def __init__(self, status, detail):
        super().__init__(detail)
        self.status, self.detail = status, detail


class Ctx:
    def __init__(self, version, dry, root=ROOT, pr=None):
        self.version, self.ver, self.dry, self.root, self.pr = version, version[1:], dry, Path(root), pr
        self.date = os.environ.get("LPM_RELEASE_DATE") or datetime.date.today().isoformat()
        self.work = Path(os.environ.get("LPM_WORK_DIR") or tempfile.gettempdir()) / f"lpm-release-{self.ver}"
        self.branch = f"release/{version}"


# ---------------------------------------------------------------- process helpers

def run(argv, cwd=None, check=True, env=None, stdin=None):
    done = subprocess.run([str(a) for a in argv], cwd=cwd, text=True, capture_output=True,
                          env={**os.environ, **(env or {})}, input=stdin)
    if check and done.returncode != 0:
        raise Stop("failed", f"{Path(str(argv[0])).name} {argv[1] if len(argv) > 1 else ''}: {last_line(done)}"[:160])
    return done


def last_line(done):
    lines = ((done.stderr or "") + (done.stdout or "")).strip().splitlines()
    return lines[-1] if lines else f"exit {done.returncode}"


def git(args, cwd, check=True):
    return run(["git", "-C", cwd, *args], check=check)


def gh(args, check=True, stdin=None):
    return run([GH, *args], check=check, stdin=stdin)


def gh_json(args):
    """JSON from gh, retried on a 5xx from GitHub (a 502 is the weather, not an answer)."""
    for attempt in range(3):
        done = gh(args, check=False)
        if done.returncode == 0:
            return json.loads(done.stdout or "null")
        if not re.search(r"HTTP 5\d\d", done.stderr) or attempt == 2:
            break
        sleep(5)
    raise Stop("failed", f"gh {' '.join(args[:3])}: {done.stderr.strip()[-100:]}")


def gh_json_or_none(args):
    """Like gh_json, but a 404 is the answer `None`."""
    done = gh(args, check=False)
    if done.returncode == 0:
        return json.loads(done.stdout or "null")
    if "HTTP 404" in done.stderr or "Not Found" in done.stderr:
        return None
    raise Stop("failed", f"gh {' '.join(args[:3])}: {done.stderr.strip()[-100:]}")


def poll(what, probe, interval=30, limit=None):
    """Call probe() until it returns something other than None; a virtual clock keeps tests fast."""
    waited, limit = 0, POLL_LIMIT if limit is None else limit
    while True:
        value = probe()
        if value is not None:
            return value
        if waited >= limit:
            raise Stop("failed", f"timeout waiting for {what}")
        sleep(interval)
        waited += interval


def http_get(url):
    request = urllib.request.Request(url, headers={"User-Agent": "release-pipeline"})
    with urllib.request.urlopen(request, timeout=30) as response:
        return response.read().decode("utf-8", "replace")


def sha256_file(path):
    digest = hashlib.sha256()
    with open(path, "rb") as handle:
        for chunk in iter(lambda: handle.read(1 << 20), b""):
            digest.update(chunk)
    return digest.hexdigest()


def vtuple(version):
    return tuple(int(part) for part in version.lstrip("v").split("."))


# ---------------------------------------------------------------- the world

def fetch(ctx):
    git(["fetch", "--quiet", "origin", "main", "--tags"], ctx.root)


def main_head(ctx):
    return git(["rev-parse", "origin/main"], ctx.root).stdout.strip()


def main_file(ctx, path):
    done = git(["show", f"origin/main:{path}"], ctx.root, check=False)
    return done.stdout if done.returncode == 0 else None


def server_version(text):
    match = re.search(r'static let serverVersion = "([^"]+)"', text or "")
    return match.group(1) if match else None


def formula_version(text):
    match = re.search(r'^\s*version\s+"([^"]+)"', text or "", re.M)
    return match.group(1) if match else None


def latest_stable():
    release = gh_json_or_none(["api", f"repos/{REPO}/releases/latest"])
    return release["tag_name"] if release else None


def remote_tag(ctx):
    """(tag object sha, peeled commit sha) on origin, or None."""
    out = git(["ls-remote", "--tags", "origin", f"refs/tags/{ctx.version}", f"refs/tags/{ctx.version}^{{}}"],
              ctx.root).stdout.split("\n")
    refs = {line.split()[1]: line.split()[0] for line in out if line.strip()}
    base = f"refs/tags/{ctx.version}"
    if base not in refs:
        return None
    return refs[base], refs.get(base + "^{}", refs[base])


def release_of(ctx):
    return gh_json_or_none(["api", f"repos/{REPO}/releases/tags/{ctx.version}"])


def pr_for_branch(branch):
    prs = gh_json(["pr", "list", "-R", REPO, "--head", branch, "--state", "all",
                   "--json", "number,state,headRefOid,mergeCommit", "--limit", "5"])
    return max(prs, key=lambda pr: pr["number"]) if prs else None


def hold_reason(root):
    """The reason a hold stops the tag, or None. RELEASE_HOLD (CI) or `.release-hold` at the root."""
    if os.environ.get("RELEASE_HOLD"):
        return os.environ["RELEASE_HOLD"]
    path = Path(root) / ".release-hold"
    if path.exists():
        lines = [line.strip() for line in path.read_text(encoding="utf-8").splitlines() if line.strip()]
        return lines[0] if lines else "held (.release-hold has no reason line)"
    return None


def dispatch_runs(workflow, sha):
    data = gh_json(["api", f"repos/{REPO}/actions/workflows/{workflow}/runs"
                    f"?event=workflow_dispatch&head_sha={sha}&per_page=30"])
    return sorted((run for run in data.get("workflow_runs", []) if run.get("head_sha") == sha),
                  key=lambda run: run["created_at"])


@contextlib.contextmanager
def worktree(ctx, name, ref):
    path = ctx.work / name
    shutil.rmtree(path, ignore_errors=True)
    ctx.work.mkdir(parents=True, exist_ok=True)
    git(["worktree", "prune"], ctx.root)
    git(["worktree", "add", "--quiet", "--detach", str(path), ref], ctx.root)
    try:
        yield str(path)
    finally:
        git(["worktree", "remove", "--force", str(path)], ctx.root, check=False)


# ---------------------------------------------------------------- 2. cut: what changes

# Version references that are history or evidence, never a pin of the version being cut.
HISTORICAL = ("CHANGELOG.md", "Formula/", "server.json", "README.md", "docs/observations/",
              "docs/qualification/", "docs/roadmap/", "docs/demo/", "docs/media/", "Scripts/demo/",
              "Scripts/ci-verify-formula-sha.sh", "Scripts/test_")
PLACEHOLDER = re.compile(r"^- No caller-facing changes have landed after the v\S+ source candidate\.$")


def grep_files(root, needle, paths, tree=None):
    args = ["grep", "-l", "-F", needle] + ([tree] if tree else []) + ["--", *paths]
    out = git(args, str(root), check=False).stdout.split("\n")
    return {line.split(":", 1)[1] if tree else line for line in out if line.strip()}


def discover(root, old, old_date, tree=None):
    """{path: kinds} for every file the cut edits, found from the previous version string and date.

    A tracked file that still contains the previous version is a pin unless it is history; a
    release-date stamp in Sources or Tests is a pin of the changelog date. VersionConsistencyTests
    also holds counterexamples written relative to the version, so it is rewritten as a matrix.
    """
    found = {}
    for path in grep_files(root, old, ["."], tree):
        if not path.startswith(HISTORICAL):
            found.setdefault(path, set()).add("matrix" if path.endswith("VersionConsistencyTests.swift") else "replace")
    for path in grep_files(root, f"{old_date}T00:00:00Z", ["Sources", "Tests"], tree):
        found.setdefault(path, set()).add("stamp")
    found["README.md"] = {"readme"}
    found["CHANGELOG.md"] = {"changelog"}
    return found


def bump_versions(v):
    major, minor, patch = vtuple(v)
    return {"patch": f"{major}.{minor}.{patch + 1}", "minor": f"{major}.{minor + 1}.0", "major": f"{major + 1}.0.0"}


def replace_version(text, old, new):
    return re.sub(rf"(?<![0-9.]){re.escape(old)}(?![0-9]|\.[0-9])", new, text)


def matrix_version(text, old, new):
    """Counterexamples are written as the version, and the next patch, minor and major above it."""
    ours, theirs = bump_versions(old), bump_versions(new)
    mapping = {old: new, **{ours[key]: theirs[key] for key in ours}}
    pattern = "|".join(re.escape(key) for key in sorted(mapping, key=len, reverse=True))
    return re.sub(rf"(?<![0-9.])({pattern})(?![0-9]|\.[0-9])", lambda m: mapping[m.group(1)], text)


def readme_cut(text, old, new):
    text, rows = re.subn(rf"(\| Server version \| ){re.escape(old)}( \(`ServerConfig\.serverVersion`\))",
                         rf"\g<1>{new}\2", text)
    text, sentence = re.subn(rf"(The source is at ){re.escape(old)}(, which is not published yet)",
                             rf"\g<1>{new}\2", text)
    if rows != 1 or sentence != 1:
        raise Stop("failed", f"README source-version pins not found (row={rows} sentence={sentence})")
    return text


def changelog_cut(text, version, date):
    """Move [Unreleased] into a dated section and leave the placeholder line a test requires."""
    heading = re.search(r"^## \[Unreleased\][ \t]*$", text, re.M)
    if not heading:
        raise Stop("failed", "CHANGELOG has no ## [Unreleased]")
    after = text[heading.end():]
    end = re.search(r"^(---[ \t]*$|## )", after, re.M)
    body = after[: end.start()] if end else after
    rest = after[end.start():] if end else ""
    entries = "\n".join(line for line in body.strip().splitlines() if not PLACEHOLDER.match(line)).strip()
    if not any(re.match(r"^[-*] ", line) for line in entries.splitlines()):
        raise Stop("failed", "unreleased-empty: nothing under ## [Unreleased] to release")
    if not rest.startswith("---"):
        rest = "---\n\n" + rest
    placeholder = f"- No caller-facing changes have landed after the v{version} source candidate."
    return (text[: heading.end()] + f"\n\n{placeholder}\n\n---\n\n## [{version}] — {date}\n\n"
            + entries + "\n\n" + rest)


def apply_cut(root, ctx, old, old_date, tree=None):
    """Edit the tree under `root`; returns the changed paths."""
    plan = discover(root, old, old_date, tree)
    changed = []
    for path, kinds in sorted(plan.items()):
        target = Path(root) / path
        text = target.read_text(encoding="utf-8")
        new = text
        if "replace" in kinds:
            new = replace_version(new, old, ctx.ver)
        if "matrix" in kinds:
            new = matrix_version(new, old, ctx.ver)
        if "stamp" in kinds:
            new = new.replace(f"{old_date}T00:00:00Z", f"{ctx.date}T00:00:00Z")
        if "readme" in kinds:
            new = readme_cut(new, old, ctx.ver)
        if "changelog" in kinds:
            new = changelog_cut(new, ctx.ver, ctx.date)
        if new == text:
            raise Stop("failed", f"{path}: found as a pin but nothing changed")
        target.write_text(new, encoding="utf-8")
        changed.append(path)
    return changed


def previous_release_date(changelog, old):
    for number, date, _ in release_notes.sections(changelog):
        if number == old:
            return date
    raise Stop("failed", f"CHANGELOG has no dated section for {old}")


# ---------------------------------------------------------------- 2. cut: what is checked

READERS = (r"(CHANGELOG|README|SETUP)\.md|server\.json|manifest\.json|Formula/|docs/|serverVersion|"
           r"versionReleaseTimestamp|Starting logic-pro-mcp v|readRepoFile\(|scriptContents\(")


def derive_test_filter(root):
    """A --filter regex naming every suite and top-level test of each test file that reads repo docs.

    The files are found by grepping the test tree for the readers of CHANGELOG, README, SETUP,
    server.json, manifest.json, the Formula, docs/, the version and the release timestamp.
    """
    out = git(["grep", "-lE", READERS, "--", "Tests"], str(root), check=False).stdout.split("\n")
    names = set()
    for path in (line for line in out if line.endswith(".swift")):
        lines = (Path(root) / path).read_text(encoding="utf-8").splitlines()
        for index, line in enumerate(lines):
            decl = re.match(r"^(?:final\s+)?(?:struct|class|enum|actor)\s+(\w+)", line)
            fn = re.match(r"^(?:private\s+|fileprivate\s+)?(?:@Test\b[^\n]*?\s)?func\s+(\w+)\(", line)
            if decl:
                names.add(decl.group(1))
            elif fn and ("@Test" in line or (index and lines[index - 1].lstrip().startswith("@Test"))):
                names.add(fn.group(1))
    if not names:
        raise Stop("failed", "no test reads CHANGELOG/README/version files: filter derivation is broken")
    return "|".join(sorted(names))


def ci_doc_checks(ci_yml):
    """The `python3 Scripts/...` lines of the step CI names 'Verify pinned Apple corpus...'."""
    step = ci_yml.split("- name: Verify pinned Apple corpus, citations and every declared locale", 1)
    if len(step) != 2:
        raise Stop("failed", "ci.yml no longer has the doc-check step this pipeline reads")
    body = step[1].split("\n      - name:", 1)[0]
    return [line.strip() for line in body.splitlines() if line.strip().startswith("python3 Scripts/")]


def cut_checks(ctx, wt, body_path, changed):
    """(label, argv, env) for the pre-cut check set, in order."""
    env = {"DEVELOPER_DIR": DEVELOPER_DIR}
    ci = (Path(wt) / ".github/workflows/ci.yml").read_text(encoding="utf-8")
    token = gh(["auth", "token"], check=False).stdout.strip()
    changed_file = Path(ctx.work) / "pr-changed.txt"
    changed_file.write_text("\n".join(sorted(changed)) + "\n", encoding="utf-8")
    checks = [
        ("build", ["swift", "build", "--build-tests", "--package-path", wt], env),
        ("tests", ["swift", "test", "--package-path", wt, "--no-parallel", "--filter",
                   derive_test_filter(wt)], env),
        ("formula", ["bash", "Scripts/ci-verify-formula-sha.sh"], {"GH_TOKEN": token}),
        ("registry", ["python3", "Scripts/check-registry-metadata-matches-the-release.py"], {}),
    ]
    checks += [(line.split("python3 ", 1)[1], line.split(), {"CI": "1"}) for line in ci_doc_checks(ci)]
    checks.append(("pr-body", ["python3", "Scripts/check-canon-citations.py", "--text", str(body_path),
                               "--changed", str(changed_file)], {}))
    return checks


def cut_body(ctx, old, changed, results):
    notes = [f"- `{path}`" for path in changed]
    checks = "\n".join(f"- `{label}`: {state}" for label, state in results)
    return (f"## Summary\n\nSource cut for {ctx.version}, generated by `Scripts/release-pipeline.sh`: every file "
            f"that pinned {old} moves to {ctx.ver}, and `## [Unreleased]` becomes `## [{ctx.ver}] — {ctx.date}` "
            f"with the placeholder line `Issue425ContractTests` requires left under it. "
            f"`Formula/logic-pro-mcp.rb` and `server.json` are not touched; the metadata pull request after "
            f"publication moves them.\n\n## Files bumped\n\n" + "\n".join(notes) + f"\n\n## Checks\n\n{checks}\n\n"
            "No Logic drive; this states no fact about Logic.\n")


def stage_preflight(ctx):
    reason = hold_reason(ctx.root)
    if reason:
        raise Stop("held", f"hold: {reason}")
    fetch(ctx)
    root = str(ctx.root)
    if git(["branch", "--show-current"], root).stdout.strip() != "main":
        raise Stop("failed", "checkout is not on main")
    dirty = [line for line in git(["status", "--porcelain"], root).stdout.splitlines()
             if not line.endswith(".release-hold")]
    if dirty:
        raise Stop("failed", "working tree is not clean")
    if git(["rev-parse", "HEAD"], root).stdout != git(["rev-parse", "origin/main"], root).stdout:
        raise Stop("failed", "main != origin/main")
    if gh(["auth", "status"], check=False).returncode != 0:
        raise Stop("failed", "gh is not authenticated")
    latest = latest_stable()
    if latest and vtuple(ctx.version) <= vtuple(latest):
        raise Stop("failed", f"{ctx.version} is not greater than latest stable {latest}")
    if git(["tag", "--list", ctx.version], root).stdout.strip() or remote_tag(ctx):
        raise Stop("failed", f"tag {ctx.version} exists; resume with --from publish-verify")
    return "done", f"main==origin/main {main_head(ctx)[:8]} latest={latest} no-hold"


def stage_cut(ctx):
    fetch(ctx)
    old = server_version(main_file(ctx, "Sources/LogicProMCP/Server/ServerConfig.swift"))
    state = None
    if old == ctx.ver:
        state = f"main-already-at-{ctx.ver}"
    else:
        pr = pr_for_branch(ctx.branch)
        if pr:
            state = f"pr#{pr['number']}-{pr['state'].lower()}"
        elif git(["ls-remote", "--heads", "origin", ctx.branch], str(ctx.root)).stdout.strip():
            state = "branch-pushed-without-pr"
    if old == ctx.ver:
        return "skipped", state
    if state and not ctx.dry:
        if state == "branch-pushed-without-pr":
            return open_cut_pr(ctx, old, [], [("(branch pushed by an earlier run)", "not re-run")])
        return "skipped", state
    if vtuple(ctx.version) <= vtuple(old):
        raise Stop("failed", f"main is at {old}; {ctx.version} is not greater")
    changelog = main_file(ctx, "CHANGELOG.md")
    old_date = previous_release_date(changelog, old)
    with worktree(ctx, "cut", "origin/main") as wt:
        changed = apply_cut(wt, ctx, old, old_date)
        stat = git(["diff", "--stat"], wt).stdout.strip().splitlines()
        patch = ctx.work / f"cut-{ctx.version}.patch"
        patch.write_text(git(["diff"], wt).stdout, encoding="utf-8")
        if ctx.dry:
            for line in stat:
                print(f"# {line}")
            return "skipped", f"dry-run: {stat[-1].strip() if stat else 'no change'}; patch {patch}; world={state or 'no-branch'}"
        body = ctx.work / f"cut-{ctx.version}-body.md"
        results = []
        body.write_text(cut_body(ctx, old, changed, [("(pending)", "")]), encoding="utf-8")
        for label, argv, env in cut_checks(ctx, wt, body, changed):
            done = run(argv, cwd=wt, check=False, env=env)
            if done.returncode != 0:
                raise Stop("failed", f"pre-cut check '{label}' failed: {last_line(done)}"[:160])
            results.append((label, "pass"))
        body.write_text(cut_body(ctx, old, changed, results), encoding="utf-8")
        git(["checkout", "--quiet", "-b", ctx.branch], wt)
        git(["add", "-A"], wt)
        git(["commit", "--quiet", "-m", f"release: cut source {ctx.version}"], wt)
        git(["push", "--quiet", "origin", ctx.branch], wt)
    return open_cut_pr(ctx, old, changed, results)


def open_cut_pr(ctx, old, changed, results):
    body = ctx.work / f"cut-{ctx.version}-body.md"
    if not body.exists():
        body.write_text(cut_body(ctx, old, changed, results), encoding="utf-8")
    url = gh(["pr", "create", "-R", REPO, "--base", "main", "--head", ctx.branch,
              "--title", f"release: cut source {ctx.version}", "--body-file", str(body)]).stdout.strip()
    return "done", f"pr {url}"


# ---------------------------------------------------------------- 3. land

def prepare_logic():
    """Close the project, copy the qualification fixture afresh, open it, and focus Logic."""
    fixture, focus = os.environ.get("LPM_QUAL_FIXTURE"), os.environ.get("LPM_FOCUS_BIN")
    if not fixture or not focus:
        raise Stop("failed", "set LPM_QUAL_FIXTURE (a .logicx) and LPM_FOCUS_BIN to prepare Logic")
    menu, file_menu = os.environ.get("LPM_LOGIC_CLOSE_ITEM", "프로젝트 닫기"), os.environ.get("LPM_LOGIC_FILE_MENU", "파일")
    discard = os.environ.get("LPM_LOGIC_DISCARD_BUTTON", "저장하지 않음")
    lock = os.environ.get("LPM_LOGIC_LOCK")
    while lock and os.path.isdir(lock):
        sleep(20)
    script = 'tell application "System Events" to tell process "Logic Pro"'
    run(["osascript", "-e", script, "-e", "try", "-e",
         f'click menu item "{menu}" of menu 1 of menu bar item "{file_menu}" of menu bar 1',
         "-e", "end try", "-e", "end tell"], check=False)
    sleep(3)
    run(["osascript", "-e", script, "-e", "try", "-e", f'click button "{discard}" of window 1',
         "-e", "end try", "-e", "end tell"], check=False)
    sleep(3)
    copy = Path(tempfile.gettempdir()) / "lpm-qualification-fixture.logicx"
    shutil.rmtree(copy, ignore_errors=True)
    run(["ditto", fixture, str(copy)])
    run(["open", "-a", "Logic Pro", str(copy)])
    sleep(15)
    if run([focus], check=False).returncode != 0:
        sleep(5)
        run([focus])


def classify_native(output):
    """None for a test failure or an unknown one; else the environmental cause worth one retry."""
    test_failed = re.search(r"✘ Test|Test run with \d+ tests? .*failed|Test Case .* failed|with \d+ failures?", output)
    if re.search(r"logic_not_frontmost|not frontmost|frontmost_observation", output):
        return "frontmost-app-not-logic"
    if re.search(r"HTTP Error 5\d\d|HTTPError.*\b5\d\d\b|Bad Gateway|Service Unavailable", output) and not test_failed:
        return "github-5xx"
    return None


def run_native(ctx, merge_sha, run_id, trusted, candidate):
    """(exit code, output) of one native qualification through ci-native-qualify.sh."""
    token = gh(["auth", "token"]).stdout.strip()
    done = run(["bash", "Scripts/ci-native-qualify.sh", merge_sha, str(run_id), candidate],
               cwd=trusted, check=False, stdin=token + "\n")
    (ctx.work / f"native-{run_id}.log").write_text(done.stdout + done.stderr, encoding="utf-8")
    return done.returncode, done.stdout + done.stderr


def branch_has_main(ctx, head):
    return git(["merge-base", "--is-ancestor", "origin/main", head], str(ctx.root), check=False).returncode == 0


def merge_ref_for(ctx, pr, head):
    """refs/pull/N/merge, accepted only once GitHub computed it for exactly this head."""
    def probe():
        git(["fetch", "--quiet", "--force", "origin", f"refs/pull/{pr}/merge:refs/remotes/pr/{pr}-merge"], str(ctx.root))
        merged = git(["rev-parse", f"refs/remotes/pr/{pr}-merge"], str(ctx.root)).stdout.strip()
        parent = git(["rev-parse", f"{merged}^2"], str(ctx.root), check=False).stdout.strip()
        return merged if parent == head else None
    return poll(f"merge ref of #{pr} for {head[:8]}", probe, interval=20, limit=600)


def pr_view(pr):
    return gh_json(["pr", "view", str(pr), "-R", REPO, "--json",
                    "state,headRefOid,headRefName,mergeCommit,statusCheckRollup"])


def newest_pr_run(head):
    data = gh_json(["api", f"repos/{REPO}/actions/runs?head_sha={head}&event=pull_request&per_page=10"])
    runs = sorted(data.get("workflow_runs", []), key=lambda run: run["created_at"])
    return runs[-1] if runs else None


def checks_state(view):
    pending, bad = [], []
    for check in view.get("statusCheckRollup") or []:
        value = check.get("conclusion") or check.get("state") or check.get("status") or ""
        name = check.get("name") or check.get("context")
        if value in ("", "IN_PROGRESS", "QUEUED", "PENDING", "EXPECTED"):
            pending.append(name)
        elif value not in ("SUCCESS", "SKIPPED", "NEUTRAL"):
            bad.append(name)
    return pending, bad


def land(ctx, pr):
    """Bring PR onto main with a merge commit. Returns (status, detail)."""
    view = pr_view(pr)
    if view["state"] == "MERGED":
        return "skipped", f"#{pr} merged {(view.get('mergeCommit') or {}).get('oid', '')[:8]}"
    if view["state"] != "OPEN":
        raise Stop("failed", f"#{pr} is {view['state']}")
    if ctx.dry:
        return "skipped", f"dry-run: would update #{pr}, wait CI of its head, run native, merge"
    fetch(ctx)
    head = view["headRefOid"]
    if not branch_has_main(ctx, head):
        if gh(["pr", "update-branch", str(pr), "-R", REPO], check=False).returncode != 0:
            raise Stop("failed", f"update-branch-failed for #{pr}; bring it onto main by hand")
        head = poll("new head after update-branch",
                    lambda: pr_view(pr)["headRefOid"] if pr_view(pr)["headRefOid"] != head else None, interval=10, limit=600)
        fetch(ctx)
    ci = poll(f"a CI run for {head[:8]}", lambda: newest_pr_run(head), interval=20, limit=1800)
    if ci["status"] == "completed" and ci["conclusion"] in ("failure", "cancelled", "timed_out"):
        if gh(["run", "rerun", str(ci["id"]), "-R", REPO, "--failed"], check=False).returncode != 0:
            raise Stop("failed", f"run {ci['id']} ended {ci['conclusion']} and its failed jobs cannot be rerun")
        sleep(30)

    def release_build():
        detail = gh_json(["run", "view", str(ci["id"]), "-R", REPO, "--json", "status,conclusion,jobs"])
        jobs = [job for job in detail["jobs"] if job["name"] == "release-build"]
        if jobs and jobs[0].get("conclusion") == "success":
            return detail
        if detail["status"] == "completed":
            raise Stop("failed", f"run {ci['id']} ended {detail.get('conclusion')} before native")
        return None
    poll("release-build", release_build)
    merged = merge_ref_for(ctx, pr, head)
    with worktree(ctx, "trusted-main", "origin/main") as trusted_wt, worktree(ctx, f"candidate-{pr}", merged) as candidate_wt:
        for attempt in (1, 2):
            prepare_logic()
            code, output = run_native(ctx, merged, ci["id"], trusted_wt, candidate_wt)
            if code == 0:
                break
            cause = classify_native(output)
            if cause is None:
                raise Stop("failed", f"native failed (exit {code}) and it is not an environmental cause; not retried")
            if attempt == 2:
                raise Stop("failed", f"native failed twice, both times: {cause}")
    pending = poll("all checks of the head", lambda: (lambda p, b: (p, b) if not p else None)(*checks_state(pr_view(pr))))
    bad = pending[1]
    if bad:
        raise Stop("failed", f"checks not green: {','.join(bad)}"[:160])
    current = pr_view(pr)["headRefOid"]
    if gh(["pr", "merge", str(pr), "-R", REPO, "--merge", "--match-head-commit", current], check=False).returncode != 0:
        raise Stop("failed", f"merge of #{pr} refused at {current[:8]}")
    final = pr_view(pr)
    oid = (final.get("mergeCommit") or {}).get("oid")
    fetch(ctx)
    if final["state"] != "MERGED" or not oid or git(["rev-parse", f"{oid}^2"], str(ctx.root)).stdout.strip() != current \
            or git(["merge-base", "--is-ancestor", oid, "origin/main"], str(ctx.root), check=False).returncode != 0:
        raise Stop("failed", f"#{pr} merge commit {str(oid)[:8]} is not a merge of {current[:8]} on main")
    return "done", f"#{pr} merged as {oid[:8]}"


def stage_land(ctx):
    pr = ctx.pr
    if pr is None:
        found = pr_for_branch(ctx.branch)
        if not found:
            if server_version(main_file(ctx, "Sources/LogicProMCP/Server/ServerConfig.swift")) == ctx.ver:
                return "skipped", "main already carries the cut"
            if ctx.dry:
                return "skipped", f"dry-run: no PR for {ctx.branch} yet; land runs once cut opens it"
            raise Stop("failed", f"no pull request from {ctx.branch}")
        pr = found["number"]
    return land(ctx, pr)


# ---------------------------------------------------------------- 4-5. candidate, qualify, tag

def candidate_run(ctx, sha):
    """The successful release.yml dispatch run for exactly sha, or None."""
    wins = [run for run in dispatch_runs("release.yml", sha) if run["conclusion"] == "success"]
    return wins[-1] if wins else None


def stage_candidate(ctx):
    fetch(ctx)
    at = server_version(main_file(ctx, "Sources/LogicProMCP/Server/ServerConfig.swift"))
    sha = main_head(ctx)
    if remote_tag(ctx):
        return "skipped", "tag exists"
    if at != ctx.ver:
        if ctx.dry:
            return "skipped", f"dry-run: main is at {at}; once the cut lands would dispatch release.yml for main's head"
        raise Stop("failed", f"origin/main carries {at}, not {ctx.ver}")
    done = candidate_run(ctx, sha)
    if done:
        return "skipped", f"run {done['id']} success for {sha[:8]}"
    if ctx.dry:
        return "skipped", f"dry-run: would dispatch release.yml release_version={ctx.version} candidate_sha={sha[:8]}"
    for attempt in range(3):
        known = {run["id"] for run in dispatch_runs("release.yml", sha)}
        live = [run for run in dispatch_runs("release.yml", sha) if run["status"] != "completed"]
        if not live:
            gh(["workflow", "run", "release.yml", "-R", REPO, "--ref", "main",
                "-f", f"release_version={ctx.version}", "-f", f"candidate_sha={sha}"])
        started = poll("the dispatched run to appear", lambda: next(
            (run for run in dispatch_runs("release.yml", sha) if run["id"] not in known), None) or (live[0] if live else None),
            interval=10, limit=600)
        ended = poll(f"run {started['id']}", lambda: (lambda r: r if r["status"] == "completed" else None)(
            gh_json(["api", f"repos/{REPO}/actions/runs/{started['id']}"])))
        if ended["conclusion"] == "success":
            back = candidate_run(ctx, sha)
            if not back or back["id"] != ended["id"]:
                raise Stop("failed", f"run {ended['id']} not read back from the API")
            return "done", f"run {ended['id']} attempt {ended['run_attempt']} for {sha[:8]}"
    raise Stop("failed", f"release.yml dispatch failed {attempt + 1} times for {sha[:8]}")


def parse_binding(output):
    line = next((l for l in output.splitlines() if l.startswith("QUALIFIED_BINDING ")), None)
    if not line:
        raise Stop("failed", "release.sh printed no QUALIFIED_BINDING line")
    return dict(item.split("=", 1) for item in line.split()[1:])


def release_sh(ctx, run_id, env):
    return run(["bash", "Scripts/release.sh", ctx.version, str(run_id)], cwd=str(ctx.root), check=False, env=env)


def stage_qualify_and_tag(ctx):
    fetch(ctx)
    sha = main_head(ctx)
    tag = remote_tag(ctx)
    if tag:
        return "skipped", f"tag {ctx.version} on origin at {tag[1][:8]}"
    done = candidate_run(ctx, sha)
    if not done and ctx.dry:
        return "skipped", f"dry-run: no candidate run for {sha[:8]} yet; would qualify it once, then tag unless held"
    if not done:
        raise Stop("failed", f"no successful candidate run for {sha[:8]}; run stage candidate")
    if ctx.dry:
        reason = hold_reason(ctx.root)
        return "skipped", (f"dry-run: would prepare Logic, qualify run {done['id']} once, then tag "
                           f"{'(HELD: ' + reason + ')' if reason else 'if no hold appears'}")
    prepare_logic()
    qualified = release_sh(ctx, done["id"], {"DRY_RUN": "1"})
    if qualified.returncode != 0:
        raise Stop("failed", f"qualification failed (exit {qualified.returncode}): "
                             f"{(qualified.stderr or qualified.stdout).strip().splitlines()[-1:]}"[:160])
    binding = parse_binding(qualified.stdout)
    if binding["sha"] != sha or binding["run_id"] != str(done["id"]):
        raise Stop("failed", f"qualified {binding['sha'][:8]} run {binding['run_id']}, wanted {sha[:8]} run {done['id']}")
    reason = hold_reason(ctx.root)
    if reason:
        raise Stop("held", f"qualified {sha[:8]}; tag withheld: {reason}")
    expect = " ".join([binding["sha"], binding["attempt"], binding["artifact_id"], binding["digest"], binding["manifest_sha256"]])
    tagged = release_sh(ctx, done["id"], {"SKIP_QUALIFICATION": "1", "EXPECT_BINDING": expect})
    if tagged.returncode == 3:
        raise Stop("held", f"qualified {sha[:8]}; tag withheld: {tagged.stderr.strip()[-100:]}")
    if tagged.returncode != 0:
        raise Stop("failed", f"tagging failed (exit {tagged.returncode}): {tagged.stderr.strip().splitlines()[-1:]}"[:160])
    pushed = remote_tag(ctx)
    if not pushed or pushed[1] != sha:
        raise Stop("failed", "tag is not on origin at the qualified sha")
    return "done", f"{ctx.version} -> {sha[:8]} run {done['id']}"


# ---------------------------------------------------------------- 6. publish-verify

def verify_release(ctx):
    """Raise Stop unless the release is published, Latest, complete and its archive matches SHA256SUMS."""
    release = release_of(ctx)
    if not release:
        raise Stop("failed", "no GitHub release for the tag")
    if release.get("draft") or release.get("prerelease"):
        raise Stop("failed", "release is a draft or a prerelease")
    latest = latest_stable()
    if latest != ctx.version:
        raise Stop("failed", f"Latest is {latest}, not {ctx.version}")
    names = {asset["name"] for asset in release.get("assets", [])}
    missing = {"LogicProMCP", ASSET, "LogicProMCP-macOS-arm64.tar.gz", "RELEASE-METADATA.json", "SHA256SUMS.txt"} - names
    if missing:
        raise Stop("failed", f"release lacks assets: {','.join(sorted(missing))}")
    with tempfile.TemporaryDirectory() as tmp:
        gh(["release", "download", ctx.version, "-R", REPO, "--dir", tmp, "-p", ASSET, "-p", "SHA256SUMS.txt"])
        sums = dict(line.split()[::-1] for line in (Path(tmp) / "SHA256SUMS.txt").read_text().splitlines() if line.strip())
        actual = sha256_file(Path(tmp) / ASSET)
    if sums.get(ASSET) != actual:
        raise Stop("failed", f"archive sha256 {actual[:12]} != SHA256SUMS {str(sums.get(ASSET))[:12]}")
    return actual


def tag_runs(tag):
    data = gh_json(["api", f"repos/{REPO}/actions/workflows/release.yml/runs?event=push&head_sha={tag[1]}&per_page=10"])
    return sorted(data.get("workflow_runs", []), key=lambda run: run["created_at"])


def stage_publish_verify(ctx):
    tag = remote_tag(ctx)
    if not tag:
        if ctx.dry:
            return "skipped", "dry-run: no tag yet; would wait for the tag-push run, then verify release and archive"
        raise Stop("failed", "tag is not on origin")
    if ctx.dry:
        runs = tag_runs(tag)
        return "skipped", f"dry-run: tag run {runs[-1]['id'] if runs else 'not started'}; would verify release and archive"
    first = poll("the tag-push run", lambda: (tag_runs(tag) or [None])[-1], interval=20, limit=1800)
    ended = poll(f"tag run {first['id']}", lambda: (lambda r: r if r["status"] == "completed" else None)(
        gh_json(["api", f"repos/{REPO}/actions/runs/{first['id']}"])))
    if ended["conclusion"] != "success":
        raise Stop("failed", f"tag run {ended['id']} ended {ended['conclusion']}")
    return "done", f"run {ended['id']}; archive sha256 {verify_release(ctx)[:12]} = SHA256SUMS"


# ---------------------------------------------------------------- 7. metadata

def formula_cut(text, ver, sha):
    text, v = re.subn(r'^(\s*version\s+")[^"]+(")', rf"\g<1>{ver}\2", text, count=1, flags=re.M)
    text, s = re.subn(r'^(\s*sha256\s+")[0-9a-f]{64}(")', rf"\g<1>{sha}\2", text, count=1, flags=re.M)
    if v != 1 or s != 1:
        raise Stop("failed", "Formula version/sha256 lines not found")
    return text


def readme_published(text, old, new):
    """README wording for a published stable, as PR #1595 wrote it for 3.19.0."""
    rules = [
        (rf"published_stable-v{re.escape(old)}-", f"published_stable-v{new}-"),
        (rf"(\| Server version \| {re.escape(new)} \(`ServerConfig\.serverVersion`\))(?:, not yet published)?( \|)", r"\1\2"),
        (rf"\*\*Current published stable\*\*: \[`v{re.escape(old)}`\]\((\S+?)/tag/v{re.escape(old)}\)",
         rf"**Current published stable**: [`v{new}`](\1/tag/v{new})"),
        (rf"^`v{re.escape(old)}` is the current published stable\..*$",
         f"`v{new}` is the current published stable. The Formula and `server.json` name it, and the installer URLs "
         f"below pin it. The {new} installer line is also in [docs/SETUP.md](docs/SETUP.md)."),
        (rf"/v{re.escape(old)}/Scripts/install\.sh", f"/v{new}/Scripts/install.sh"),
        (rf"names the published registry release \(`v{re.escape(old)}`\)", f"names the published registry release (`v{new}`)"),
    ]
    for index, (pattern, replacement) in enumerate(rules):
        text, count = re.subn(pattern, replacement, text, flags=re.M)
        if count == 0 and index != 1:
            raise Stop("failed", f"README published-stable wording not found: {pattern[:50]}")
    return text


def pr_stage(ctx, name, branch, title, edit, checks, body):
    """Shared by metadata and docs: resume an open PR, else edit a worktree of origin/main and open one."""
    found = pr_for_branch(branch)
    if found and found["state"] != "CLOSED":
        return land(ctx, found["number"])
    if ctx.dry:
        with worktree(ctx, name, "origin/main") as wt:
            changed = edit(wt)
            return "skipped", f"dry-run: would open '{title}' touching {','.join(changed) or 'nothing'}, then land"
    with worktree(ctx, name, "origin/main") as wt:
        changed = edit(wt)
        for argv, env in checks(wt):
            done = run(argv, cwd=wt, check=False, env=env)
            if done.returncode != 0:
                raise Stop("failed", f"check {' '.join(map(str, argv[:3]))}: {last_line(done)}"[:160])
        git(["checkout", "--quiet", "-b", branch], wt)
        git(["add", "-A"], wt)
        git(["commit", "--quiet", "-m", title], wt)
        git(["push", "--quiet", "origin", branch], wt)
    path = ctx.work / f"{name}-body.md"
    path.write_text(body(changed), encoding="utf-8")
    url = gh(["pr", "create", "-R", REPO, "--base", "main", "--head", branch, "--title", title, "--body-file", str(path)]).stdout.strip()
    pr = int(url.rstrip("/").rsplit("/", 1)[1])
    status, detail = land(ctx, pr)
    return status, f"{url} {detail}"


def stage_metadata(ctx):
    fetch(ctx)
    formula, server = main_file(ctx, "Formula/logic-pro-mcp.rb"), json.loads(main_file(ctx, "server.json"))
    if formula_version(formula) == ctx.ver and server.get("version") == ctx.ver:
        return "skipped", f"main Formula and server.json name {ctx.ver}"
    old = formula_version(formula)
    if ctx.dry:
        sha = "0" * 64  # the real one is the verified archive's sha256
    elif not remote_tag(ctx):
        raise Stop("failed", "no tag: nothing published to name")
    else:
        sha = verify_release(ctx)

    def edit(wt):
        path = Path(wt)
        (path / "Formula/logic-pro-mcp.rb").write_text(
            formula_cut((path / "Formula/logic-pro-mcp.rb").read_text(), ctx.ver, sha), encoding="utf-8")
        run(["python3", "Scripts/sync-server-json-version.py", ctx.version], cwd=wt)
        (path / "README.md").write_text(readme_published((path / "README.md").read_text(), old, ctx.ver), encoding="utf-8")
        test = path / "Tests/LogicProMCPTests/VersionConsistencyTests.swift"
        text, count = re.subn(rf'(#expect\(publishedVersion == ")' + re.escape(old) + '(")', rf"\g<1>{ctx.ver}\2", test.read_text())
        if count != 1:
            raise Stop("failed", "VersionConsistencyTests publishedVersion pin not found")
        test.write_text(text, encoding="utf-8")
        return ["Formula/logic-pro-mcp.rb", "server.json", "README.md", test.relative_to(path).as_posix()]

    def checks(wt):
        return [(["bash", "Scripts/ci-verify-formula-sha.sh"], {"GH_TOKEN": gh(["auth", "token"]).stdout.strip()}),
                (["python3", "Scripts/check-registry-metadata-matches-the-release.py"], {}),
                (["python3", "Scripts/check-readme-release-notes.py"], {})]

    return pr_stage(ctx, "metadata", f"release/{ctx.version}-metadata", f"release: publish {ctx.version} metadata (Formula, server.json, README)",
                    edit, checks, lambda changed: (
                        f"## Summary\n\nPost-publish metadata for {ctx.version}, generated by `Scripts/release-pipeline.sh`: the Formula "
                        f"version and sha256 from the verified `SHA256SUMS.txt`, `server.json` (version and release URL), the README "
                        f"published-stable wording and the pinned `publishedVersion` test.\n\n## Files\n\n"
                        + "\n".join(f"- `{p}`" for p in changed) + "\n\nNo Logic drive; this states no fact about Logic.\n"))


# ---------------------------------------------------------------- 8. registry

def registry_lists(ver):
    try:
        data = json.loads(http_get(f"{REGISTRY_URL}?search={REGISTRY_NAME}&version=latest"))
    except Exception:
        return None
    return any(entry["server"]["name"] == REGISTRY_NAME and entry["server"]["version"] == ver for entry in data.get("servers", []))


def stage_registry(ctx):
    if registry_lists(ctx.ver):
        return "skipped", f"registry lists {ctx.ver}"
    fetch(ctx)
    sha = main_head(ctx)
    if formula_version(main_file(ctx, "Formula/logic-pro-mcp.rb")) != ctx.ver:
        if ctx.dry:
            return "skipped", f"dry-run: metadata not on main yet; would dispatch publish-mcp.yml for {ctx.version}"
        raise Stop("failed", "main's Formula does not name the version yet; stage metadata first")
    if ctx.dry:
        return "skipped", f"dry-run: would dispatch publish-mcp.yml expected_sha={sha[:8]} expected_version={ctx.version}"
    known = {run["id"] for run in gh_json(["api", f"repos/{REPO}/actions/workflows/publish-mcp.yml/runs?per_page=20"])["workflow_runs"]}
    gh(["workflow", "run", "publish-mcp.yml", "-R", REPO, "--ref", "main", "-f", f"expected_sha={sha}", "-f", f"expected_version={ctx.version}"])
    started = poll("the publish-mcp run", lambda: next((run for run in gh_json(
        ["api", f"repos/{REPO}/actions/workflows/publish-mcp.yml/runs?per_page=20"])["workflow_runs"] if run["id"] not in known), None),
        interval=10, limit=600)
    ended = poll("publish-mcp", lambda: (lambda r: r if r["status"] == "completed" else None)(
        gh_json(["api", f"repos/{REPO}/actions/runs/{started['id']}"])))
    if ended["conclusion"] != "success":
        raise Stop("failed", f"publish-mcp run {ended['id']} ended {ended['conclusion']}")
    if not poll("the registry to list the version", lambda: True if registry_lists(ctx.ver) else None, interval=15, limit=300):
        raise Stop("failed", "registry does not list the version")
    return "done", f"run {ended['id']}; registry lists {ctx.ver}"


# ---------------------------------------------------------------- 9. docs

ROADMAP_ROW = re.compile(r"^\| (#(\d+))( \((?:closed|open)\))? \|", re.M)


def roadmap_states(text, state_of):
    """Rewrite each table row's issue cell to `#N (closed)` when GitHub says closed, else `#N`."""
    def row(match):
        closed = state_of(int(match.group(2))) == "CLOSED"
        return f"| {match.group(1)}{' (closed)' if closed else ''} |"
    return ROADMAP_ROW.sub(row, text)


def stage_docs(ctx):
    fetch(ctx)
    readme, changelog = main_file(ctx, "README.md"), main_file(ctx, "CHANGELOG.md")
    try:
        current = release_notes.current_version(readme)
    except ValueError:
        current = None
    if current == ctx.ver and not release_notes.problems(readme, changelog):
        return "skipped", f"README What-changed block is {ctx.ver} and matches the generator"
    if ctx.dry and not any(number == ctx.ver for number, _, _ in release_notes.sections(changelog)):
        return "skipped", f"dry-run: CHANGELOG on main has no {ctx.ver} section yet; would generate the README block after the cut lands"

    def edit(wt):
        path = Path(wt)
        (path / "README.md").write_text(release_notes.apply(
            (path / "README.md").read_text(encoding="utf-8"), (path / "CHANGELOG.md").read_text(encoding="utf-8"), ctx.ver), encoding="utf-8")
        roadmap = path / "docs/roadmap/README.md"
        states = {}
        roadmap.write_text(roadmap_states(roadmap.read_text(encoding="utf-8"), lambda number: states.setdefault(
            number, (gh_json(["issue", "view", str(number), "-R", REPO, "--json", "state"]) or {}).get("state"))), encoding="utf-8")
        return ["README.md", "docs/roadmap/README.md"]

    return pr_stage(ctx, "docs", f"release/{ctx.version}-docs", f"docs: What changed in {ctx.ver} and roadmap issue states", edit,
                    lambda wt: [(["python3", "Scripts/check-readme-release-notes.py"], {})],
                    lambda changed: (f"## Summary\n\nREADME \"What changed in {ctx.ver}\" regenerated from the CHANGELOG section by "
                                     "`Scripts/release_notes.py write`, and each roadmap table row's issue cell set from GitHub "
                                     "(closed or open); roadmap prose is untouched.\n\nNo Logic drive; this states no fact about Logic.\n"))


# ---------------------------------------------------------------- 10. site

def stage_site(ctx):
    if site_shows(ctx.ver):
        return "skipped", f"{SITE_URL} shows {ctx.ver}"
    ctx.work.mkdir(parents=True, exist_ok=True)
    out = ctx.work / f"site-facts-{ctx.version}.json"
    try:
        facts = release_notes.facts(main_file(ctx, "CHANGELOG.md"), ctx.ver)
        facts["distribution"] = {"githubRelease": "published", "homebrew": ctx.ver, "registry": ctx.ver}
        out.write_text(json.dumps(facts, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")
    except ValueError as error:
        if not ctx.dry:
            raise Stop("failed", str(error))
        out = f"not written: {error}"
    clone = ctx.work / "site"
    if not clone.exists():
        gh(["repo", "clone", SITE_REPO, str(clone), "--", "--depth", "1", "--quiet"])
    else:
        git(["pull", "--quiet", "--ff-only"], str(clone), check=False)
    if "release-facts" not in (clone / "app/content/product-facts.ts").read_text(encoding="utf-8"):
        # The site hard-codes its version in product-facts.ts, in claim-ledger sourceRefs, in per-tag
        # evidence files and in prose, and its verify scripts pin them: reading one facts file needs a
        # change to the site itself (CONTRIBUTING.md, Releasing, says which).
        detail = f"site-needs-manual-structure (facts: {out})"
        if ctx.dry:
            return "skipped", f"dry-run: would fail {detail}"
        raise Stop("failed", detail)
    if ctx.dry:
        return "skipped", f"dry-run: would write app/content/release-facts.json, push, vercel deploy --prod ({out})"
    shutil.copy(out, clone / "app/content/release-facts.json")
    git(["add", "-A"], str(clone))
    git(["commit", "--quiet", "-m", f"site: {ctx.version} facts"], str(clone))
    git(["push", "--quiet", "origin", "HEAD"], str(clone))
    run(["vercel", "deploy", "--prod", "--yes"], cwd=str(clone))
    if not poll("the site to show the version", lambda: True if site_shows(ctx.ver) else None, interval=15, limit=300):
        raise Stop("failed", "site does not show the version")
    return "done", f"{SITE_URL} shows {ctx.ver}"


def site_shows(ver):
    try:
        return re.search(rf"(?<![0-9.])v?{re.escape(ver)}(?![0-9])", http_get(f"{SITE_URL}/llms.txt")) is not None
    except Exception:
        return False


# ---------------------------------------------------------------- 11. verify

def stage_verify(ctx):
    fetch(ctx)
    facts = []

    def fact(name, probe):
        try:
            facts.append((name, "done", probe()))
        except Stop as stop:
            facts.append((name, "failed", stop.detail))

    def tag():
        found = remote_tag(ctx)
        if not found:
            raise Stop("failed", "tag absent")
        if not git(["merge-base", "--is-ancestor", found[1], "origin/main"], str(ctx.root), check=False).returncode == 0:
            raise Stop("failed", f"tag target {found[1][:8]} is not on main")
        return f"{ctx.version} -> {found[1][:8]}"

    def release():
        return f"Latest, not draft, assets present, archive sha256 {verify_release(ctx)[:12]} = SHA256SUMS"

    def formula():
        text = main_file(ctx, "Formula/logic-pro-mcp.rb")
        if formula_version(text) != ctx.ver:
            raise Stop("failed", f"main Formula names {formula_version(text)}")
        with tempfile.TemporaryDirectory() as tmp:
            gh(["release", "download", ctx.version, "-R", REPO, "--dir", tmp, "-p", "SHA256SUMS.txt"])
            sums = dict(line.split()[::-1] for line in (Path(tmp) / "SHA256SUMS.txt").read_text().splitlines() if line.strip())
        match = re.search(r'^\s*sha256\s+"([0-9a-f]{64})"', text, re.M)
        if not match or match.group(1) != sums.get(ASSET):
            raise Stop("failed", "Formula sha256 != SHA256SUMS")
        return f"Formula {ctx.ver} sha256 {match.group(1)[:12]}"

    def registry():
        if not registry_lists(ctx.ver):
            raise Stop("failed", "registry does not list the version")
        return f"registry lists {ctx.ver}"

    def readme():
        found = release_notes.problems(main_file(ctx, "README.md"), main_file(ctx, "CHANGELOG.md"))
        if found or release_notes.current_version(main_file(ctx, "README.md")) != ctx.ver:
            raise Stop("failed", found[0][:100] if found else "README block names another version")
        return f"README What-changed block is {ctx.ver} and matches the generator"

    def site():
        if not site_shows(ctx.ver):
            raise Stop("failed", f"{SITE_URL} does not show {ctx.ver}")
        return f"{SITE_URL} shows {ctx.ver}"

    for name, probe in (("tag", tag), ("release", release), ("formula", formula), ("registry", registry),
                        ("readme", readme), ("site", site)):
        fact(name, probe)
    failed = False
    for name, status, detail in facts:
        if status == "failed" and ctx.dry:
            status, detail = "skipped", f"dry-run: not yet true ({detail})"
        failed = failed or status == "failed"
        emit(f"verify.{name}", status, detail)
    if failed:
        raise SystemExit(1)
    return None


# ---------------------------------------------------------------- runner

FUNCS = {"preflight": stage_preflight, "cut": stage_cut, "land": stage_land, "candidate": stage_candidate,
         "qualify-and-tag": stage_qualify_and_tag, "publish-verify": stage_publish_verify,
         "metadata": stage_metadata, "registry": stage_registry, "docs": stage_docs, "site": stage_site,
         "verify": stage_verify}


def emit(stage, status, detail):
    detail = " ".join(str(detail).split())[:260]
    print(f"RESULT stage={stage} status={status} detail={detail}", flush=True)


def main(argv):
    args, options, flags = argv[1:], {}, set()
    positional = []
    while args:
        arg = args.pop(0)
        if arg == "--dry-run":
            flags.add("dry")
        elif arg in ("--from", "--until", "--pr") and args:
            options[arg] = args.pop(0)
        else:
            positional.append(arg)
    if len(positional) != 1 or not SEMVER.match(positional[0]):
        print(__doc__, file=sys.stderr)
        return 2
    first, last = options.get("--from", STAGES[0]), options.get("--until", STAGES[-1])
    if first not in STAGES or last not in STAGES or STAGES.index(first) > STAGES.index(last):
        print(f"stages: {', '.join(STAGES)}", file=sys.stderr)
        return 2
    ctx = Ctx(positional[0], "dry" in flags, pr=int(options["--pr"]) if "--pr" in options else None)
    for name in STAGES[STAGES.index(first): STAGES.index(last) + 1]:
        try:
            outcome = FUNCS[name](ctx)
        except Stop as stop:
            outcome = (stop.status, stop.detail)
        except SystemExit as exit_:
            return exit_.code or 1
        except Exception as error:  # a stage must never end without its line
            outcome = ("failed", f"unexpected {type(error).__name__}: {error}")
        if outcome is not None:
            emit(name, *outcome)
            if outcome[0] in ("failed", "held"):
                return 3 if outcome[0] == "held" else 1
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
