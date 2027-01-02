#!/usr/bin/env python3
"""The whole release as one resumable command: Scripts/release-pipeline.sh vX.Y.Z [options].

    --from STAGE   start at STAGE (default: preflight)
    --until STAGE  stop after STAGE (default: verify)
    --pr N         the pull request `land` brings in (default: the one from release/vX.Y.Z)
    --dry-run      every read and local computation; no push, PR, dispatch, tag, merge or deploy

    Scripts/release-pipeline.sh land-pr N   one pull request onto main without a batch: label it
                                           merge-ready, full CI on its own head, native, merge commit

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
import importlib.util
import json
import os
import re
import shutil
import stat
import subprocess
import sys
import tempfile
import time
import urllib.request
import uuid
import xml.etree.ElementTree as ET
from pathlib import Path

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import release_notes  # noqa: E402

REPO = "MongLong0214/logic-pro-mcp"
SITE_REPO = "MongLong0214/logic-pro-mcp-site"
SITE_URL = "https://logicpromcp.com"
REGISTRY_URL = "https://registry.modelcontextprotocol.io/v0/servers"
REGISTRY_NAME = "io.github.MongLong0214/logic-pro-mcp"
ASSET = "LogicProMCP-macOS-universal.tar.gz"
MCPB = "LogicProMCP.mcpb"  # the Claude Desktop bundle; server.json lists it in `packages`
ROOT = Path(__file__).resolve().parent.parent
GH = os.environ.get("LPM_GH_BIN", "gh")
SEMVER = re.compile(r"^v(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$")
STAGES = ["preflight", "cut", "land", "candidate", "qualify-and-tag", "publish-verify",
          "metadata", "registry", "issues", "docs", "site", "verify"]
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
        self.mcpb_sha = None  # set by verify_release from the published SHA256SUMS


# ---------------------------------------------------------------- process helpers

def run(argv, cwd=None, check=True, env=None, stdin=None):
    done = subprocess.run([str(a) for a in argv], cwd=cwd, text=True, capture_output=True,
                          env={**os.environ, **(env or {})}, input=stdin)
    if check and done.returncode != 0:
        raise Stop("failed", f"{Path(str(argv[0])).name} {argv[1] if len(argv) > 1 else ''}: {failure_cause(done)}")
    return done


def failure_cause(done):
    """The exit code, then heavy's KILLED line when there is one (output after it is unrelated), else the last line."""
    lines = ((done.stderr or "") + "\n" + (done.stdout or "")).strip().splitlines()
    killed = [line for line in lines if "heavy: KILLED:" in line]
    return ": ".join([f"exit {done.returncode}", *(killed or lines)[-1:]])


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


def script_module(filename):
    """Load a hyphen-named script under Scripts (the candidate verifier, the shard-manifest builder) as a module."""
    name = Path(filename).name.replace("-", "_").removesuffix(".py")
    if name not in sys.modules:
        spec = importlib.util.spec_from_file_location(name, Path(__file__).resolve().parent / filename)
        module = importlib.util.module_from_spec(spec)
        sys.modules[name] = module
        spec.loader.exec_module(module)
    return sys.modules[name]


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

PLACEHOLDER = re.compile(r"^- No caller-facing changes have landed after the v\S+ source candidate\.$")
VERSION_TEST = "Tests/LogicProMCPTests/VersionConsistencyTests.swift"
SERVER_CONFIG = "Sources/LogicProMCP/Server/ServerConfig.swift"

# Whole lines, ignoring surrounding whitespace. README has published and candidate
# forms, so capture the published wording and keep it verbatim.
LISTING = "Sources/LogicProMCPListing/Listing.swift"
DECLARATIONS = {
    "README.md": (
        r"\| Server version \| {v} \(`ServerConfig\.serverVersion`\)(?:, not yet published)? \|",
        r"(`v[0-9.]+` is the current published stable[^.\n]*\. )"
        r"(?:The source is at {v}(?:, which is not published yet)?\. )?"
        r"(The Formula and `server\.json` name .*)",
    ),
    SERVER_CONFIG: ('static let serverVersion = "{v}"', 'static let versionMarker = "LOGIC_PRO_MCP_VERSION={v}"'),
    "Scripts/install.sh": ('VERSION="${{LOGIC_PRO_MCP_VERSION:-v{v}}}"',),
    "Scripts/build_mcpb.py": (
        'python3 Scripts/build_mcpb.py --binary LogicProMCP --version v{v} --out LogicProMCP.mcpb',
    ),
    "manifest.json": (
        '"version": "{v}",',
        '"download_url": "https://github.com/MongLong0214/logic-pro-mcp/releases/download/v{v}/LogicProMCP",',
    ),
    "docs/SETUP.md": (
        'Minimal install and Logic Pro integration guide for Logic Pro MCP v{v}.',
        'curl -fsSL https://raw.githubusercontent.com/MongLong0214/logic-pro-mcp/v{v}/Scripts/install.sh -o install.sh',
        '# inspect install.sh, then copy the archive pin from the v{v} release:',
    ),
    LISTING: (
        '"version": "{v}"',
        '"lastModified": "{date}T00:00:00Z",',
    ),
    "Sources/LogicProMCP/Resources/ResourceProvider.swift": (
        'private static let versionReleaseTimestamp: String = "{date}T00:00:00Z"',
    ),
    "Tests/LogicProMCPTests/ResourceProviderTests.swift": ('#expect(timestamps == ["{date}T00:00:00Z"])',),
    "Tests/LogicProMCPTests/LogicProServerTransportTests.swift": (
        r'#expect(snapshot.startupBanner == "Starting logic-pro-mcp v{v} — 10 tools, \(snapshot.resourceURIs.count) resources, 4 channels")',
        r'#expect(banner == "Starting logic-pro-mcp v{v} — 10 tools, \(ResourceProvider.resources.count) resources, 7 channels")',
        r'#expect(snapshot.startupBanner == "Starting logic-pro-mcp v{v} — 10 tools, \(ResourceProvider.resources.count) resources, 8 channels")',
    ),
    VERSION_TEST: (
        'formulaVersion: "3.19.0", sourceVersion: "{v}",',
        'formulaVersion: "{v}", sourceVersion: "{v}",',
        'registryVersion: "{v}", registryReleaseURL: release("{v}")).isEmpty)',
        '("{minor}", "{v}", "{minor}", release("{minor}")),',
        '("{patch}", "{v}", "{patch}", release("{patch}")),',
        '("{major}", "{v}", "{major}", release("{major}")),',
        '("3.18.0", "{v}", "3.19.0", release("3.19.0")),',
        '("3.19.0", "{v}", "3.20.0", release("3.20.0")),',
        '("3.19.0", "{v}", "3.19.0", release("3.18.0")),',
        '("3.19", "{v}", "3.19", release("3.19")),',
        '#expect(sourceCandidateVersion == "{v}")',
    ),
}


def bump_versions(v):
    major, minor, patch = vtuple(v)
    return {"patch": f"{major}.{minor}.{patch + 1}", "minor": f"{major}.{minor + 1}.0", "major": f"{major + 1}.0.0"}


def readme_cut(text, old, new):
    row, paragraph = DECLARATIONS["README.md"]
    for pattern, replacement, name in (
        (row, f"| Server version | {new} (`ServerConfig.serverVersion`), not yet published |", "server-version row"),
        (paragraph, rf"\g<1>The source is at {new}, which is not published yet. \2", "published-stable paragraph"),
    ):
        text, count = re.subn("^" + pattern.format(v=re.escape(old)) + "$", replacement, text, flags=re.M)
        if count != 1:
            raise Stop("failed", f"README.md: expected exactly one {name} for {old}")
    return text


def update_declarations(path, text, before, after):
    if path == "README.md":
        return readme_cut(text, before["v"], after["v"])
    lines = text.splitlines(keepends=True)
    positions = {}
    for index, line in enumerate(lines):
        positions.setdefault(line.strip(), []).append(index)
    for form in DECLARATIONS[path]:
        expected = form.format(**before)
        matches = positions.get(expected, [])
        # One stamp per published resource, however many there are; each of them carries the release date.
        stamps = sum(line.strip().startswith('"lastModified":') for line in lines)
        count = max(1, stamps) if form.startswith('"lastModified"') else 1
        if len(matches) != count:
            raise Stop("failed", f"{path}: expected {count} occurrence(s) of {expected}, found {len(matches)}")
        for index in matches:
            lines[index] = lines[index].replace(expected, form.format(**after))
    return "".join(lines)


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
    lines = entries.splitlines()
    lacking = release_notes.verification_problems("Unreleased", lines)
    if lacking:
        raise Stop("failed", "; ".join(lacking))
    headers = [line for line in lines if line.startswith(("Verified on: ", "Not verified: "))]
    entries = "\n".join(headers) + "\n\n" + "\n".join(line for line in lines if line not in headers).strip()
    if not rest.startswith("---"):
        rest = "---\n\n" + rest
    placeholder = f"- No caller-facing changes have landed after the v{version} source candidate."
    return (text[: heading.end()] + f"\n\n{placeholder}\n\n---\n\n## [{version}] — {date}\n\n"
            + entries + "\n\n" + rest)


def apply_cut(root, ctx, old, old_date):
    """Validate the entire cut before writing any file."""
    before = dict(v=old, date=old_date, **bump_versions(old))
    after = dict(v=ctx.ver, date=ctx.date, **bump_versions(ctx.ver))
    edits = {}
    root = Path(root).resolve()
    for path in [*DECLARATIONS, "CHANGELOG.md"]:
        target = root / path
        if path.startswith(("Scripts/song_rebuild/", "Scripts/score_")) or target.resolve() != target:
            raise Stop("failed", f"{path}: unsafe cut target")
        if not target.is_file():
            raise Stop("failed", f"{path}: missing declaration file")
        text = target.read_bytes().decode("utf-8")
        if path == "CHANGELOG.md":
            new = changelog_cut(text, ctx.ver, ctx.date)
        else:
            source = before
            # The generated listing can lag one release. Require its version and
            # every resource stamp to agree with that same dated section.
            if path == LISTING and f'"version": "{old}"' not in text:
                releases = release_notes.sections((root / "CHANGELOG.md").read_text())
                if len(releases) >= 2 and releases[0][0] == old:
                    number, date, _ = releases[1]
                    source = dict(v=number, date=date)
            new = update_declarations(path, text, source, after)
        if new != text:
            edits[path] = new
    for path, text in edits.items():
        (root / path).write_bytes(text.encode("utf-8"))
    return sorted(edits)


def retained_versions(root, old, tree=None):
    """Report tracked text locations after the cut, including history and published pins."""
    args = ["grep", "-znIF", old]
    version = re.compile(rf"(?<![0-9.]){re.escape(old)}(?![0-9]|\.[0-9])")
    result = git(args + ([tree] if tree else []) + ["--", "."], root, check=False)
    if result.returncode not in (0, 1):
        raise Stop("failed", f"cannot list retained versions: {failure_cause(result)}")
    locations = []
    for line in result.stdout.split("\n"):
        if not line:
            continue
        if tree:
            line = line[len(tree) + 1:]
        path, number, content = line.split("\0", 2)
        if version.search(content):
            locations.append(f"{path}:{number}")
    return locations


def previous_release_date(changelog, old):
    for number, date, _ in release_notes.sections(changelog):
        if number == old:
            return date
    raise Stop("failed", f"CHANGELOG has no dated section for {old}")


# ---------------------------------------------------------------- 2. cut: what is checked

READERS = (r"(CHANGELOG|README|SETUP)\.md|server\.json|manifest\.json|Formula/|docs/|serverVersion|"
           r"versionReleaseTimestamp|Starting logic-pro-mcp v|readRepoFile\(|scriptContents\(")


def derive_test_names(root):
    """Suite and top-level test names of each test file that reads CHANGELOG, README, SETUP,
    server.json, manifest.json, the Formula, docs/, the version or the release timestamp."""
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
        raise Stop("failed", "no test reads CHANGELOG/README/version files: selection derivation is broken")
    return names


def select_ids(inventory, names):
    """The exact test IDs from `swift test list` whose suite or test name is in `names`.

    Helper types that declare no test never appear in the inventory, so they select nothing."""
    chosen = []
    for test_id in inventory:
        parts = test_id.replace("()", "").replace("/", ".").split(".")
        if names & set(parts[1:]):
            chosen.append(test_id)
    return sorted(set(chosen))


WITNESSES = ("changelogSupersedesRemovedCoordinateFreeControl", "readme_version_references_match_server_version",
             "versionReleaseTimestamp_matches_latest_changelog_release_date")


def verify_executed(ids, xunit_dir, may_skip=frozenset(), witnesses=()):
    """Raise Stop unless every selected ID is in the xUnit output, ran and did not fail.

    Only an ID the repo lists as not run on hosted lanes (Tests/not-run-on-hosted.json) may be skipped."""
    cases = {}
    for xml in sorted(Path(xunit_dir).glob("*.xml")):
        for case in ET.parse(xml).getroot().iter("testcase"):
            cases[(case.get("classname", "").replace("/", "."), case.get("name"))] = (
                case.find("failure") is not None or case.find("error") is not None, case.find("skipped") is not None)
    for test_id in ids:
        separator = "/" if "/" in test_id else "."
        classname, name = test_id.rsplit(separator, 1)
        state = cases.get((classname.replace("/", "."), name))
        if state is None:
            raise Stop("failed", f"selected test did not run: {test_id}"[:160])
        witness = any(test_id.endswith(f"/{w}()") or test_id.endswith(f".{w}()") for w in witnesses)
        if state[0] or (state[1] and (witness or test_id not in may_skip)):
            raise Stop("failed", f"selected test {'failed' if state[0] else 'was skipped'}: {test_id}"[:160])
    skipped = sum(1 for test_id in ids if cases[(test_id.rsplit("/" if "/" in test_id else ".", 1)[0].replace("/", "."),
                                                   test_id.rsplit("/" if "/" in test_id else ".", 1)[1])][1])
    return len(ids) - skipped, skipped


def run_cut_tests(wt):
    env = {"DEVELOPER_DIR": DEVELOPER_DIR}
    listing = run(["swift", "test", "list", "--package-path", wt], env=env).stdout.split("\n")
    ids = select_ids([line.strip() for line in listing if "." in line], derive_test_names(wt))
    if not ids:
        raise Stop("failed", "no test in `swift test list` matches the doc-reading files")
    with tempfile.TemporaryDirectory() as xdir:
        pattern = script_module("ci-test-shard-manifest.py").shard_filter(ids)  # also matches the "/file:line:col" suffix
        done = run(["swift", "test", "--package-path", wt, "--no-parallel", "--xunit-output", Path(xdir) / "results.xml", "--filter", pattern],
                   env=env, check=False)
        if done.returncode != 0:
            raise Stop("failed", f"pre-cut tests failed: {failure_cause(done)}")
        listed = set(script_module("ci-test-shard-manifest.py").read_not_run(Path(wt) / "Tests/not-run-on-hosted.json"))
        missing = [w for w in WITNESSES if not any(i.endswith(f"/{w}()") or i.endswith(f".{w}()") for i in ids)]
        if missing:
            raise Stop("failed", f"witness test not in the selection (renamed?): {','.join(missing)}"[:160])
        return verify_executed(ids, xdir, may_skip=listed, witnesses=WITNESSES)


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
        ("tests", ["<exact-id swift test run>"], env),
        ("formula", ["bash", "Scripts/ci-verify-formula-sha.sh"], {"GH_TOKEN": token}),
        ("registry", ["python3", "Scripts/check-registry-metadata-matches-the-release.py"], {}),
    ]
    checks += [(line.split("python3 ", 1)[1], line.split(), {"CI": "1"}) for line in ci_doc_checks(ci)]
    checks.append(("pr-body", ["python3", "Scripts/check-canon-citations.py", "--text", str(body_path),
                               "--changed", str(changed_file)], {}))
    return checks


def cut_body(ctx, old, changed, results, retained):
    references = "\n".join(f"- `{location}`" for location in retained) or "None"
    notes = [f"- `{path}`" for path in changed]
    checks = "\n".join(f"- `{label}`: {state}" for label, state in results)
    return (f"## Summary\n\nSource cut for {ctx.version}, generated by `Scripts/release-pipeline.sh`: current version "
            f"declarations move from {old} to {ctx.ver}, and `## [Unreleased]` becomes `## [{ctx.ver}] — {ctx.date}` "
            f"with the placeholder line `Issue425ContractTests` requires left under it. "
            f"`Formula/logic-pro-mcp.rb` and `server.json` are not touched; the metadata pull request after "
            f"publication moves them.\n\n## Files bumped\n\n" + "\n".join(notes) +
            f"\n\n## References kept at {old}\n\n{references}\n\n## Checks\n\n{checks}\n\n"
            "No Logic drive; this states no fact about Logic.\n")


def fast_forward_if_behind(ctx):
    """A retry right after `land`: a clean local main strictly behind origin/main moves to it (ff-only)."""
    root = str(ctx.root)
    if git(["branch", "--show-current"], root).stdout.strip() != "main":
        return
    head, remote = git(["rev-parse", "HEAD"], root).stdout.strip(), git(["rev-parse", "origin/main"], root).stdout.strip()
    behind = head != remote and git(["merge-base", "--is-ancestor", "HEAD", "origin/main"], root, check=False).returncode == 0
    if behind and not [l for l in git(["status", "--porcelain"], root).stdout.splitlines() if not l.endswith(".release-hold")]:
        git(["merge", "--ff-only", "origin/main"], root)


def stage_preflight(ctx):
    fetch(ctx)
    root = str(ctx.root)
    if remote_tag(ctx):
        # A rerun after the tag was pushed (or the release published) resumes; later stages judge their own state.
        return "skipped", f"tag {ctx.version} is on origin; resuming from the world"
    reason = hold_reason(ctx.root)
    if reason:
        raise Stop("held", f"hold: {reason}")
    if not ctx.dry:
        fast_forward_if_behind(ctx)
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
    issues_planned(ctx)
    return "done", f"main==origin/main {main_head(ctx)[:8]} latest={latest} no-hold"


def sync_checkout(ctx):
    """Bring the clean local main to the exact origin/main (fast-forward only): release.sh needs HEAD == origin/main."""
    root = str(ctx.root)
    if git(["branch", "--show-current"], root).stdout.strip() != "main":
        raise Stop("failed", "checkout is not on main; cannot qualify from it")
    if [line for line in git(["status", "--porcelain"], root).stdout.splitlines() if not line.endswith(".release-hold")]:
        raise Stop("failed", "working tree is not clean; refusing to move it to the landed main")
    if git(["merge", "--ff-only", "origin/main"], root, check=False).returncode != 0:
        raise Stop("failed", "local main cannot fast-forward to origin/main")


def stage_cut(ctx):
    fetch(ctx)
    old = server_version(main_file(ctx, SERVER_CONFIG))
    if not old or not SEMVER.fullmatch("v" + old):
        raise Stop("failed", f"{SERVER_CONFIG}: missing or invalid serverVersion")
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
        retained = retained_versions(wt, old)
        body.write_text(cut_body(ctx, old, changed, [("(pending)", "")], retained), encoding="utf-8")
        for label, argv, env in cut_checks(ctx, wt, body, changed):
            if label == "tests":
                ran, skipped = run_cut_tests(wt)
                results.append((label, f"pass ({ran} ran, {skipped} skipped (listed not-run))"))
                continue
            done = run(argv, cwd=wt, check=False, env=env)
            if done.returncode != 0:
                raise Stop("failed", f"pre-cut check '{label}' failed: {failure_cause(done)}")
            results.append((label, "pass"))
        body.write_text(cut_body(ctx, old, changed, results, retained), encoding="utf-8")
        git(["checkout", "--quiet", "-b", ctx.branch], wt)
        git(["add", "-A"], wt)
        git(["commit", "--quiet", "-m", f"release: cut source {ctx.version}"], wt)
        git(["push", "--quiet", "origin", ctx.branch], wt)
    return open_cut_pr(ctx, old, changed, results)


def open_cut_pr(ctx, old, changed, results):
    ctx.work.mkdir(parents=True, exist_ok=True)
    body = ctx.work / f"cut-{ctx.version}-body.md"
    if not body.exists() or f"## References kept at {old}" not in body.read_text(encoding="utf-8"):
        git(["fetch", "--quiet", "origin", ctx.branch], ctx.root)
        retained = retained_versions(ctx.root, old, "FETCH_HEAD")
        body.write_text(cut_body(ctx, old, changed, results, retained), encoding="utf-8")
    url = gh(["pr", "create", "-R", REPO, "--base", "main", "--head", ctx.branch,
              "--title", f"release: cut source {ctx.version}", "--body-file", str(body)]).stdout.strip()
    return "done", f"pr {url}"


# ---------------------------------------------------------------- 3. land

def fixture_dir():
    return Path(os.environ.get("LPM_FIXTURE_DIR") or Path(tempfile.gettempdir()) / "lpm-fixtures")


@contextlib.contextmanager
def driving_logic(purpose):
    """Hold LPM_LIVE_LOCK, the lock every job that drives Logic takes, from fixture preparation to the
    end of qualification, so no other runner can open, focus or close a project in between."""
    live_lock = script_module("observations/live_lock.py")
    try:
        live_lock.lock_path()
    except live_lock.exclusive.LockPathUnset as unset:
        raise Stop("failed", f"live-lock-unset: {unset}") from None
    taken, release = live_lock.take(f"release-pipeline {purpose}")
    if not taken:
        raise Stop("failed", f"logic-busy: {release}")
    try:
        yield
    finally:
        release()


FIXTURE_TOKEN = ".release-pipeline-owner"


def fixture_record():
    """Which copy the pipeline created: its path, the directory's device and inode, and the token inside it."""
    return fixture_dir().resolve() / "fx-release-pipeline.json"


def created_by_pipeline(record):
    """True only for the very directory the record names; a replacement at that path is foreign."""
    path = Path(record["path"])
    try:
        found = os.lstat(path)
        token = (path / FIXTURE_TOKEN).read_text(encoding="utf-8")
    except OSError:
        return False
    return stat.S_ISDIR(found.st_mode) and [found.st_dev, found.st_ino] == record["identity"] and token == record["token"]


def front_document_path():
    """Logic's front document as a POSIX path, or None when none is open; unreadable is an error."""
    got = run(["osascript", "-e", 'tell application "Logic Pro" to get path of front document'], check=False)
    if got.returncode == 0 and got.stdout.strip():
        return got.stdout.strip()
    count = run(["osascript", "-e", 'tell application "Logic Pro" to get count of documents'], check=False)
    if count.returncode == 0 and count.stdout.strip() == "0":
        return None
    raise Stop("failed", "foreign-logic-document-open: the front document cannot be identified; nothing was touched")


def close_fixture():
    """Close the pipeline's own fixture copy when it is Logic's front document, so the next job that
    drives Logic finds an empty host. Anything else is left alone; the copy itself stays for prepare_logic."""
    try:
        record = json.loads(fixture_record().read_text(encoding="utf-8"))
        old = Path(record["path"])
    except (OSError, ValueError, KeyError, TypeError):
        return
    try:
        front = front_document_path()
    except Stop:
        return
    if front is not None and Path(front).resolve() == old.resolve() and created_by_pipeline(record):
        run(["osascript", "-e", f'tell application "Logic Pro" to close (first document whose path is "{old}") saving no'], check=False)


def prepare_logic():
    """Make a fresh fixture copy Logic's front document. The caller holds `driving_logic`; only the copy
    the ownership record proves is the pipeline's is ever closed or removed."""
    fixture, focus = os.environ.get("LPM_QUAL_FIXTURE"), os.environ.get("LPM_FOCUS_BIN")
    if not fixture or not focus:
        raise Stop("failed", "set LPM_QUAL_FIXTURE (a .logicx) and LPM_FOCUS_BIN to prepare Logic")
    source, directory = Path(fixture).resolve(), fixture_dir().resolve()
    try:
        record = json.loads(fixture_record().read_text(encoding="utf-8"))
        old = Path(record["path"])
        if not {"identity", "token"} <= record.keys():
            raise KeyError("identity or token")
    except FileNotFoundError:
        record = old = None
    except (OSError, ValueError, KeyError, TypeError) as unreadable:
        raise Stop("failed", f"fixture-record-unreadable: {fixture_record()} ({type(unreadable).__name__}); "
                             f"nothing was closed or removed") from None
    if source == directory or source in directory.parents or (old and (source == old or old in source.parents)):
        raise Stop("failed", f"fixture-overlaps-copy: {source} and {old or directory}; nothing was touched")
    lock = os.environ.get("LPM_LOGIC_LOCK")
    while lock and os.path.isdir(lock):
        sleep(20)
    front = front_document_path()
    if front is not None:
        if not (old and Path(front).resolve() == old and created_by_pipeline(record)):
            raise Stop("failed", f"foreign-logic-document-open: {front}; nothing was closed")
        # Closes that document by reference, never "window 1": a dialog for another document cannot be hit.
        closed = run(["osascript", "-e", f'tell application "Logic Pro" to close (first document whose path is "{old}") saving no'], check=False)
        if closed.returncode != 0:
            raise Stop("failed", f"logic-close-unsupported: {closed.stderr.strip()[:100]}; the fixture copy was left open")
        sleep(3)
    if old and os.path.lexists(old):
        if not created_by_pipeline(record):
            raise Stop("failed", f"foreign-logic-document-open: {old} is not the copy this pipeline created; nothing was removed")
        shutil.rmtree(old)
    # The copy is a directory this run creates, never one it finds, recorded before anything is copied into it.
    copy = directory / f"fx-release-pipeline-{uuid.uuid4().hex}.logicx"
    directory.mkdir(parents=True, exist_ok=True)
    copy.mkdir()
    token = uuid.uuid4().hex
    (copy / FIXTURE_TOKEN).write_text(token, encoding="utf-8")
    made = os.lstat(copy)
    record = {"path": str(copy), "identity": [made.st_dev, made.st_ino], "token": token}
    fixture_record().write_text(json.dumps(record), encoding="utf-8")
    data = Path("Alternatives/000/ProjectData")
    try:
        expected_digest = sha256_file(source / data)
    except OSError as error:
        raise Stop("failed", "fixture-data-unreadable: cannot identify the source project") from error
    run(["ditto", str(source), str(copy)])

    def require_unchanged_copy():
        project = copy / data
        try:
            if (created_by_pipeline(record) and project.resolve() == project and project.is_file()
                    and sha256_file(project) == expected_digest):
                return
        except (OSError, RuntimeError):
            pass
        raise Stop("failed", "fixture-copy-changed: cannot verify the owned project and its contents")

    require_unchanged_copy()
    run(["open", "-a", "Logic Pro", str(copy)])

    def require_fixture_front(*, opening=False):
        opened = front_document_path()
        if opening and opened is None:
            sleep(5)
            opened = front_document_path()
        if opened is None or Path(opened).resolve() != copy:
            raise Stop("failed", "fixture-not-front-document: the fixture copy is not Logic's front document")
        require_unchanged_copy()

    # Setup owns Tracks focus. The native preflight only observes it.
    sleep(15)
    require_fixture_front(opening=True)
    if run([focus], check=False).returncode != 0:
        sleep(5)
        require_fixture_front()
        run([focus])
    require_fixture_front()


def classify_native(output):
    """None for a test failure or an unknown one; else the environmental cause worth one retry."""
    if re.search(r"✘ Test|Test run with \d+ tests? .*failed|Test Case .* failed|with \d+ failures?", output):
        return None
    if re.search(r"logic_not_frontmost|not frontmost|frontmost_observation", output):
        return "frontmost-app-not-logic"
    if re.search(r"HTTP Error 5\d\d|HTTPError.*\b5\d\d\b|Bad Gateway|Service Unavailable", output):
        return "github-5xx"
    return None


def run_native(ctx, merge_sha, run_id, trusted, candidate, *, reuse_attempt=None, verify_attempt=None):
    """(exit code, output) of one native qualification through ci-native-qualify.sh."""
    token = gh(["auth", "token"]).stdout.strip()
    args = ["bash", "Scripts/ci-native-qualify.sh", merge_sha, str(run_id), candidate]
    if verify_attempt is not None:
        args.append(f"--verify-pass={verify_attempt}")
    elif reuse_attempt is not None:
        args.append(f"--reuse-pass={reuse_attempt}")
    done = run(args,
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
    """The newest ci.yml pull_request run for exactly this head, or None."""
    data = gh_json(["api", f"repos/{REPO}/actions/runs?head_sha={head}&event=pull_request&per_page=20"])
    runs = [found for found in data.get("workflow_runs", []) if found.get("head_sha") == head
            and found.get("event") == "pull_request" and str(found.get("path", "")).split("@")[0] == ".github/workflows/ci.yml"]
    return max(runs, key=lambda found: found["created_at"]) if runs else None


def run_detail(run_id):
    return gh_json(["run", "view", str(run_id), "-R", REPO, "--json", "headSha,status,conclusion,jobs"])


def native_exemption(ctx, base, head):
    """Return the file class and the jobs CI may skip for it. Unknown inputs require native."""
    diff = git(["diff", "--no-renames", "--name-only", "-z", base, head], ctx.root)
    paths = set(diff.stdout.split("\0")) - {""}
    smoke = {"native-logic-e2e", "release-build", "product-validation"}
    light = smoke | {"linux-listing", "test-build"}
    release_docs = set(DOCS_FILES) | {"CHANGELOG.md"}
    if paths and paths <= release_docs:
        return "release documentation only", light
    if paths and all(path in release_docs or (path.startswith("docs/") and path.endswith(".md")
                                              and path != "docs/SETUP.md") for path in paths):
        return "documentation only", smoke
    if not paths or not paths <= set(METADATA_FILES) | release_docs:
        return None, set()

    # The Formula also contains installer code. Compare both files with only the pins removed.
    pins = {
        "Formula/logic-pro-mcp.rb": r'^\s*version "[0-9]+\.[0-9]+\.[0-9]+"$|^\s*sha256 "[0-9a-f]{64}"$',
        VERSION_TEST: r'^\s*#expect\(publishedVersion == "[0-9]+\.[0-9]+\.[0-9]+"(?=\)$)',
    }

    def strip_value(match):
        return match[0].split('"')[0] + '""'

    for path in paths & pins.keys():
        before, after = (git(["show", f"{ref}:{path}"], ctx.root).stdout for ref in (base, head))
        pin = re.compile(pins[path], re.M)
        if pin.sub(strip_value, before) != pin.sub(strip_value, after):
            return None, set()
    return "post-publish release metadata", light


def native_state(detail, head, exemption):
    if detail.get("headSha") != head:
        raise Stop("failed", f"native for {head}: run belongs to {detail.get('headSha')}")
    job = next((j for j in detail["jobs"] if j["name"] == "native-logic-e2e"), {})
    result = job.get("conclusion") or None
    if not result and detail["status"] != "completed":
        return "required" if job.get("status") == "in_progress" else None
    if exemption and result in (None, "skipped"):
        return "exempt" if detail["status"] == "completed" else None
    if result == "failure" and detail["status"] == "completed" and [
            j.get("conclusion") for j in detail["jobs"] if j["name"] == "release-build"] == ["cancelled"]:
        # ci.yml exits before polling native status when release-build was cancelled.
        return "upstream"
    if result != "success":
        raise Stop("failed", f"native for {head}: native-logic-e2e {result or 'missing'}")
    if any(step["name"].startswith("Require successful exact-artifact") and step.get("conclusion") == "skipped"
           for step in job.get("steps", [])):
        raise Stop("failed", f"native for {head}: qualification step skipped")
    return "verify" if detail["status"] == "completed" else None


def run_bound(found, pr):
    """The run belongs to this PR (the API lists the pull requests a run was started for)."""
    return any(p.get("number") == pr for p in found.get("pull_requests") or [])


def checks_state(view, optional=()):
    pending, bad = [], []
    for check in view.get("statusCheckRollup") or []:
        value = check.get("conclusion") or check.get("state") or check.get("status") or ""
        name = check.get("name") or check.get("context")
        if value in ("", "IN_PROGRESS", "QUEUED", "PENDING", "EXPECTED"):
            pending.append(name)
        elif value == "SKIPPED":
            if name not in optional:
                bad.append(f"{name} skipped")
        elif value not in ("SUCCESS", "NEUTRAL"):
            bad.append(name)
    return pending, bad


def land(ctx, pr):
    """Bring PR onto main with a merge commit. Returns (status, detail).

    Native qualifies the merge ref of one (head, base) pair. If the PR head or main moved while that
    ran, the pair is stale and qualification restarts from the CI wait, at most twice.
    """
    view = pr_view(pr)
    if view["state"] == "MERGED":
        return "skipped", f"#{pr} merged {(view.get('mergeCommit') or {}).get('oid', '')[:8]}"
    if view["state"] != "OPEN":
        raise Stop("failed", f"#{pr} is {view['state']}")
    if ctx.dry:
        return "skipped", f"dry-run: would update #{pr}, wait CI of its head, run native, merge"
    for restart in range(3):
        fetch(ctx)
        head = pr_view(pr)["headRefOid"]
        # fetch() updates main only. The PR head may have been pushed from another clone.
        if git(["cat-file", "-e", f"{head}^{{commit}}"], ctx.root, check=False).returncode:
            git(["fetch", "--quiet", "origin", head], ctx.root)
        if not branch_has_main(ctx, head):
            if gh(["pr", "update-branch", str(pr), "-R", REPO], check=False).returncode != 0:
                raise Stop("failed", f"update-branch-failed for #{pr}; bring it onto main by hand")
            old = head
            head = poll("new head after update-branch",
                        lambda: (lambda h: h if h != old else None)(pr_view(pr)["headRefOid"]), interval=10, limit=600)
            fetch(ctx)
            git(["fetch", "--quiet", "origin", head], ctx.root)
        base = main_head(ctx)
        exemption, optional = native_exemption(ctx, base, head)
        ci = poll(f"a CI run for {head}", lambda: newest_pr_run(head), interval=20, limit=1800)
        if not run_bound(ci, pr):
            raise Stop("failed", f"run-not-bound-to-pr: run {ci['id']} for {head} was not started for #{pr}")
        if ci["status"] == "completed" and ci["conclusion"] in ("failure", "cancelled", "timed_out"):
            # Preserve failed-only retries for unrelated jobs, never retry a failed native verdict here.
            previous = run_detail(ci["id"])
            if previous["status"] == "completed":
                native_state(previous, head, exemption)
            if gh(["run", "rerun", str(ci["id"]), "-R", REPO, "--failed"], check=False).returncode != 0:
                raise Stop("failed", f"run {ci['id']} for {head} ended {ci['conclusion']} and its failed jobs cannot be rerun")
            sleep(30)
            ci = gh_json(["api", f"repos/{REPO}/actions/runs/{ci['id']}"])

        def decision():
            detail = run_detail(ci["id"])
            state = native_state(detail, head, exemption)
            if detail["status"] == "completed" and detail.get("conclusion") != "success":
                raise Stop("failed", f"run {ci['id']} for {head} ended {detail.get('conclusion')}")
            if state == "required" and not any(job["name"] == "release-build" and job.get("conclusion") == "success"
                                               for job in detail["jobs"]):
                return None
            return state

        need = poll(f"native decision for {head}", decision)
        merged = None
        if need == "exempt":
            print(f"native exempt: {exemption} ({head})")
        else:
            merged = merge_ref_for(ctx, pr, head)
            if git(["rev-parse", f"{merged}^1"], str(ctx.root)).stdout.strip() != base:
                continue
            if need == "verify":
                with worktree(ctx, "trusted-main", "origin/main") as trusted, worktree(ctx, "candidate", merged) as candidate:
                    code, _ = run_native(ctx, merged, ci["id"], trusted, candidate,
                                         verify_attempt=ci.get("run_attempt", 1))
                    if code:
                        raise Stop("failed", f"completed run {ci['id']} for {head} failed native receipt verification ({code})")
            else:
                try:
                    native(ctx, ci["id"], merged, ci.get("run_attempt", 1))
                except Stop as error:
                    raise Stop(error.status, f"{head}: {error.detail}") from error

        def settled_checks():
            current = pr_view(pr)
            if current["headRefOid"] != head:
                return "moved"
            pending, bad = checks_state(current, optional)
            if bad:
                raise Stop("failed", f"checks not green for {head}: {','.join(bad)}"[:200])
            if pending or (need == "required" and decision() != "verify"):
                return None
            return "ready"

        if poll(f"all checks for {head}", settled_checks) == "moved":
            continue
        fetch(ctx)
        if pr_view(pr)["headRefOid"] != head or main_head(ctx) != base:
            continue  # what native qualified is no longer what would merge
        if gh(["pr", "merge", str(pr), "-R", REPO, "--merge", "--match-head-commit", head], check=False).returncode != 0:
            raise Stop("failed", f"merge of #{pr} refused at {head[:8]}")
        final = pr_view(pr)
        oid = (final.get("mergeCommit") or {}).get("oid")
        fetch(ctx)
        root = str(ctx.root)
        if final["state"] != "MERGED" or not oid or git(["rev-parse", f"{oid}^2"], root).stdout.strip() != head \
                or git(["merge-base", "--is-ancestor", oid, "origin/main"], root, check=False).returncode != 0:
            raise Stop("failed", f"#{pr} merge commit {str(oid)[:8]} is not a merge of {head[:8]} on main")
        if git(["rev-parse", f"{oid}^1"], root).stdout.strip() != base:
            raise Stop("failed", f"merged-on-unqualified-base: #{pr} merged as {oid[:8]} on a base native did not qualify; not undone")
        if merged and git(["rev-parse", f"{oid}^{{tree}}"], root).stdout != git(["rev-parse", f"{merged}^{{tree}}"], root).stdout:
            raise Stop("failed", f"merged-tree-differs: #{pr} merge commit {oid[:8]} is not the tree native qualified; not undone")
        return "done", f"#{pr} merged as {oid[:8]}"
    raise Stop("failed", f"#{pr}: its head or main moved during qualification three times")


def native(ctx, run_id, merged, run_attempt=1):
    """One native qualification of the merge ref, retried once and only for an environmental cause."""
    with worktree(ctx, "trusted-main", "origin/main") as trusted, worktree(ctx, "candidate", merged) as candidate:
        # Protected main validates the original live receipt and reissues it for
        # the hosted consumer before we acquire Logic or touch the user's UI.
        if run_attempt > 1:
            code, _ = run_native(ctx, merged, run_id, trusted, candidate, reuse_attempt=run_attempt)
            if code == 0:
                return
            if code != 76:
                raise Stop("failed", f"native reuse check exited {code}; inspect the attempt before retrying")
        with driving_logic(f"native {run_id}"):
            try:
                for attempt in (1, 2):
                    prepare_logic()
                    code, output = run_native(ctx, merged, run_id, trusted, candidate)
                    if code == 0:
                        return
                    if code == 79:
                        raise Stop("failed", "native status delivery uncertain; check this attempt before retrying")
                    cause = classify_native(output)
                    if cause is None:
                        raise Stop("failed", f"native failed (exit {code}) and it is not an environmental cause; not retried")
                    if attempt == 2:
                        raise Stop("failed", f"native failed twice, both times: {cause}")
            finally:
                close_fixture()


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

def candidate_reusable(ctx, candidate, sha):
    """Whether the candidate verifier accepts this run (artifact present and unexpired, jobs, source)."""
    with tempfile.TemporaryDirectory() as tmp:
        base, attempt = Path(tmp), candidate.get("run_attempt", 1)
        calls = {"workflow": f"repos/{REPO}/actions/workflows/release.yml", "run": f"repos/{REPO}/actions/runs/{candidate['id']}",
                 "artifacts": f"repos/{REPO}/actions/runs/{candidate['id']}/artifacts?per_page=100",
                 "jobs": f"repos/{REPO}/actions/runs/{candidate['id']}/attempts/{attempt}/jobs?per_page=100"}
        for name, endpoint in calls.items():
            args = ["api"] + (["--paginate", "--slurp"] if name in ("artifacts", "jobs") else []) + [endpoint]
            got = gh(args, check=False)
            if got.returncode != 0:
                return False
            (base / f"{name}.json").write_text(got.stdout, encoding="utf-8")
        verified = run(["python3", "Scripts/release-verify-candidate.py", "run",
                        "--workflow-json", base / "workflow.json", "--run-json", base / "run.json",
                        "--artifacts-json", base / "artifacts.json", "--jobs-json", base / "jobs.json",
                        "--repository", REPO, "--source-sha", sha, "--run-id", candidate["id"]], cwd=str(ctx.root), check=False)
        return verified.returncode == 0


def candidate_run(ctx, sha):
    """The newest successful release.yml dispatch run for exactly sha whose artifact is still usable, or None."""
    wins = [found for found in dispatch_runs("release.yml", sha) if found["conclusion"] == "success"]
    return next((found for found in reversed(wins) if candidate_reusable(ctx, found, sha)), None)


def now_iso():
    return datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def latest_run_id(workflow):
    data = gh_json(["api", f"repos/{REPO}/actions/workflows/{workflow}/runs?branch=main&per_page=30"])
    return max((found["id"] for found in data.get("workflow_runs", [])), default=0)


def new_run(workflow, sha, before_id, since):
    """This dispatch's own run: id above the newest seen before it, created after it, this sha, workflow_dispatch.

    Two matches cannot be told apart, so that is an error rather than a guess."""
    data = gh_json(["api", f"repos/{REPO}/actions/workflows/{workflow}/runs?branch=main&event=workflow_dispatch&per_page=30"])
    mine = [found for found in data.get("workflow_runs", []) if found["id"] > before_id and found["created_at"] >= since
            and found.get("head_sha") == sha and found.get("event") == "workflow_dispatch"]
    if len(mine) > 1:
        raise Stop("failed", f"ambiguous-dispatch: runs {','.join(str(m['id']) for m in mine)} all match the dispatch of {workflow}")
    return mine[0] if mine else None


def dispatch_and_wait(workflow, sha, inputs):
    """Dispatch, then return the finished run that dispatch started."""
    before, since = latest_run_id(workflow), now_iso()
    gh(["workflow", "run", workflow, "-R", REPO, "--ref", "main", *[arg for key, value in inputs.items() for arg in ("-f", f"{key}={value}")]])
    started = poll(f"the dispatched {workflow} run", lambda: new_run(workflow, sha, before, since), interval=10, limit=600)

    def finished():
        new_run(workflow, sha, before, since)  # a second matching run at any time means we cannot tell which is ours
        done = gh_json(["api", f"repos/{REPO}/actions/runs/{started['id']}"])
        return done if done["status"] == "completed" else None
    return poll(f"{workflow} run {started['id']}", finished)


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
    lacking = release_notes.unverified_problems(main_file(ctx, "CHANGELOG.md"))
    if lacking and not ctx.dry:
        raise Stop("failed", "; ".join(lacking))
    done = candidate_run(ctx, sha)
    if done:
        return "skipped", f"run {done['id']} success for {sha[:8]} with a usable artifact"
    if ctx.dry:
        return "skipped", f"dry-run: would dispatch release.yml release_version={ctx.version} candidate_sha={sha[:8]}"
    sync_checkout(ctx)
    for attempt in range(3):
        ended = dispatch_and_wait("release.yml", sha, {"release_version": ctx.version, "candidate_sha": sha})
        if ended["conclusion"] == "success":
            back = candidate_run(ctx, sha)
            if not back or back["id"] != ended["id"]:
                raise Stop("failed", f"run {ended['id']} is not a usable candidate when read back")
            return "done", f"run {ended['id']} attempt {ended['run_attempt']} for {sha[:8]}"
    raise Stop("failed", f"release.yml dispatch failed {attempt + 1} times for {sha[:8]}")


def release_sh(ctx, run_id, env):
    done = run(["bash", "Scripts/release.sh", ctx.version, str(run_id)], cwd=str(ctx.root), check=False, env=env)
    # The stage reports one line. The rest names the test or check that failed, so all of it is kept.
    ctx.work.mkdir(parents=True, exist_ok=True)
    (ctx.work / "release.sh.log").write_text(f"{done.stdout or ''}\n--- stderr ---\n{done.stderr or ''}", encoding="utf-8")
    return done


def restart_logic(locale):
    # Never quit with a foreign (or unclosed fixture) document. A launch argument
    # lasts for this process only and leaves the user's AppleLanguages untouched.
    run(["osascript", "-e", 'tell application "Logic Pro"', "-e",
         'if (count of documents) is not 0 then error "Logic still has documents open"',
         "-e", "quit", "-e", "end tell"])
    poll("Logic quit", lambda: run(["osascript", "-e", 'application "Logic Pro" is running']).stdout.strip()
         == "false" or None, interval=1, limit=60)
    run(["open", "-a", "Logic Pro", "--args", "-AppleLanguages", f"({locale[:2]})"])
    poll("Logic launch", lambda: run(["osascript", "-e", 'application "Logic Pro" is running']).stdout.strip()
         == "true" or None, interval=1, limit=60)


def qualify_peer(locale, binary):
    close_fixture()
    try:
        restart_logic(locale)
        prepare_logic()
        return subprocess.run(["bash", "Scripts/release-qualify.sh", binary]).returncode
    finally:
        close_fixture()
        restart_logic("en-US" if locale == "ko-KR" else "ko-KR")


def stage_qualify_and_tag(ctx):
    fetch(ctx)
    sha = main_head(ctx)
    tag = remote_tag(ctx)
    if tag:
        return "skipped", f"tag {ctx.version} on origin at {tag[1][:8]}"
    done = candidate_run(ctx, sha)
    if not done and ctx.dry:
        return "skipped", f"dry-run: no usable candidate run for {sha[:8]} yet; would qualify it, then tag unless held"
    if not done:
        raise Stop("failed", f"no usable candidate run for {sha[:8]}; run stage candidate")
    if ctx.dry:
        reason = hold_reason(ctx.root)
        return "skipped", (f"dry-run: would prepare Logic and run release.sh once on run {done['id']} (qualify, hold check, tag) "
                           f"{'(HELD: ' + reason + ')' if reason else ''}")
    sync_checkout(ctx)
    with driving_logic(f"qualify-and-tag {ctx.version}"):
        try:
            prepare_logic()
            # One trusted invocation: release.sh qualifies, checks the hold, then tags. A hold means a rerun qualifies again.
            result = release_sh(ctx, done["id"], {})
        finally:
            close_fixture()
    if result.returncode == 3:
        reason = next((l for l in reversed(result.stderr.splitlines()) if l.startswith("HELD:")), "HELD: (no reason printed)")
        raise Stop("held", f"qualified; tag withheld: {reason[6:]}"[:160])
    if result.returncode != 0:
        raise Stop("failed", f"release.sh ({ctx.work / 'release.sh.log'}): {failure_cause(result)}")
    fetch(ctx)
    pushed = remote_tag(ctx)
    note = git(["for-each-ref", "--format=%(contents)", f"refs/tags/{ctx.version}"], str(ctx.root)).stdout
    if not pushed or pushed[1] != sha or f"Native-qualified: {sha}" not in note or f"Candidate-run-id: {done['id']}" not in note:
        raise Stop("failed", "the pushed tag does not carry this sha and run")
    return "done", f"{ctx.version} -> {sha[:8]} run {done['id']}"


# ---------------------------------------------------------------- 6. publish-verify

def parse_sums(path):
    """SHA256SUMS.txt through the candidate verifier's own manifest rules (inventory, order, filename charset)."""
    verifier = script_module("release-verify-candidate.py")
    try:
        return verifier.parse_manifest(path, verifier.INNER_FILES)
    except verifier.VerificationError as error:
        raise Stop("failed", f"SHA256SUMS: {error}"[:160])


def verify_release(ctx, require_latest=True):
    """Raise Stop unless the release is published, (Latest,) complete and its archive matches SHA256SUMS; returns the sha256."""
    release = release_of(ctx)
    if not release:
        raise Stop("failed", "no GitHub release for the tag")
    if release.get("draft") or release.get("prerelease"):
        raise Stop("failed", "release is a draft or a prerelease")
    latest = latest_stable()
    if require_latest and latest != ctx.version:
        raise Stop("failed", f"Latest is {latest}, not {ctx.version}")
    names = {asset["name"] for asset in release.get("assets", [])}
    missing = {"LogicProMCP", ASSET, "LogicProMCP-macOS-arm64.tar.gz", MCPB, "RELEASE-METADATA.json", "SHA256SUMS.txt"} - names
    if missing:
        raise Stop("failed", f"release lacks assets: {','.join(sorted(missing))}")
    with tempfile.TemporaryDirectory() as tmp:
        gh(["release", "download", ctx.version, "-R", REPO, "--dir", tmp, "-p", ASSET, "-p", MCPB, "-p", "SHA256SUMS.txt"])
        sums = parse_sums(Path(tmp) / "SHA256SUMS.txt")
        actual = sha256_file(Path(tmp) / ASSET)
        bundle = sha256_file(Path(tmp) / MCPB)
    if sums.get(ASSET) != actual:
        raise Stop("failed", f"archive sha256 {actual[:12]} != SHA256SUMS {str(sums.get(ASSET))[:12]}")
    if sums.get(MCPB) != bundle:
        raise Stop("failed", f"bundle sha256 {bundle[:12]} != SHA256SUMS {str(sums.get(MCPB))[:12]}")
    ctx.mcpb_sha = bundle
    return actual


def tag_runs(ctx, tag):
    """Tag-push runs of release.yml for this tag name and commit."""
    data = gh_json(["api", f"repos/{REPO}/actions/workflows/release.yml/runs?event=push&head_sha={tag[1]}&per_page=20"])
    mine = [found for found in data.get("workflow_runs", []) if found.get("head_branch") == ctx.version and found.get("head_sha") == tag[1]]
    return sorted(mine, key=lambda found: found["created_at"])


def stage_publish_verify(ctx):
    tag = remote_tag(ctx)
    if not tag:
        if ctx.dry:
            return "skipped", "dry-run: no tag yet; would wait for the tag-push run, then verify release and archive"
        raise Stop("failed", "tag is not on origin")
    if ctx.dry:
        runs = tag_runs(ctx, tag)
        return "skipped", f"dry-run: tag run {runs[-1]['id'] if runs else 'not started'}; would verify release and archive"
    first = poll("the tag-push run", lambda: (tag_runs(ctx, tag) or [None])[-1], interval=20, limit=1800)
    ended = poll(f"tag run {first['id']}", lambda: (lambda r: r if r["status"] == "completed" else None)(
        gh_json(["api", f"repos/{REPO}/actions/runs/{first['id']}"])))
    if ended["conclusion"] != "success":
        raise Stop("failed", f"tag run {ended['id']} ended {ended['conclusion']}")
    sha = verify_release(ctx)
    attach_qualification_summary(ctx, tag)
    verify_public_qualification(ctx, tag)
    return "done", f"run {ended['id']}; archive sha256 {sha[:12]} = SHA256SUMS; qualification summary attached"


def attach_qualification_summary(ctx, tag=None):
    """Never overwrite an existing receipt. Public verification checks it on retries too."""
    summary = ctx.root / ".build" / "qualification-summary" / f"{ctx.version}.json"
    if not summary.is_file() and not tag:
        raise Stop("failed", "no qualification summary from release.sh for this version")
    verifier = script_module("release-verify-candidate.py")
    tag = tag or remote_tag(ctx)
    with tempfile.TemporaryDirectory() as tmp:
        gh(["release", "download", ctx.version, "-R", REPO, "--dir", tmp, "-p", "LogicProMCP"])
        message = git(["--no-replace-objects", "cat-file", "tag", tag[0]], ctx.root).stdout.partition("\n\n")[2]
        try:
            binding = verifier.parse_tag(message, ctx.version, tag[1])
            pinned = summary.with_name(binding["summary_sha256"] + ".json")
            data = verifier.snapshot(pinned if pinned.is_file() else summary, verifier.MEMBER_LIMIT)
            verifier.verify_summary(data, binding, sha256_file(Path(tmp) / "LogicProMCP"))
        except verifier.VerificationError as error:
            raise Stop("failed", str(error)) from error
        upload = Path(tmp) / verifier.SUMMARY
        upload.write_bytes(data)
        if not any(asset["name"] == upload.name for asset in release_of(ctx)["assets"]):
            gh(["release", "upload", ctx.version, "-R", REPO, str(upload)])


def verify_public_qualification(ctx, tag):
    """Fetch again as an anonymous consumer, with no local summary or upload credentials."""
    if not tag or tag != remote_tag(ctx):
        raise Stop("failed", "release tag missing or changed")
    verifier = script_module("release-verify-candidate.py")
    with tempfile.TemporaryDirectory() as tmp:
        assets = Path(tmp) / "assets"
        assets.mkdir()
        raw = Path(tmp) / "tag"
        raw.write_text(git(["--no-replace-objects", "cat-file", "tag", tag[0]], ctx.root).stdout)
        for name in [*verifier.PUBLIC_ASSETS, verifier.SUMMARY]:
            run(["curl", "-q", "-fsSL", "--retry", "5", "--retry-all-errors", "-o", assets / name,
                 f"https://github.com/{REPO}/releases/download/{ctx.version}/{name}"])
        run([sys.executable, ROOT / "Scripts/release-verify-candidate.py", "public",
             "--version", ctx.version, "--tag-object", tag[0], "--tag-file", raw, "--directory", assets])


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
        # Keeps a "on Homebrew, the MCP registry and GitHub" qualifier when the line has one.
        (rf"^`v{re.escape(old)}` is the current published stable(?P<where>[^.\n]*)\..*$",
         lambda m: f"`v{new}` is the current published stable{m.group('where')}. The Formula and `server.json` name it, "
                   f"and the installer URLs below pin it. The {new} installer line is also in [docs/SETUP.md](docs/SETUP.md)."),
        (rf"/v{re.escape(old)}/Scripts/install\.sh", f"/v{new}/Scripts/install.sh"),
        (rf"names the published registry release \(`v{re.escape(old)}`\)", f"names the published registry release (`v{new}`)"),
    ]
    for index, (pattern, replacement) in enumerate(rules):
        text, count = re.subn(pattern, replacement, text, flags=re.M)
        if count == 0 and index != 1:
            raise Stop("failed", f"README published-stable wording not found: {pattern[:50]}")
    return text


def pin_published_version(text, old, new):
    """VersionConsistencyTests' `#expect(publishedVersion == "OLD")`, the one literal the cut leaves at the
    previous version (`historical_line`) and publication moves."""
    text, count = re.subn(rf'(#expect\(publishedVersion == ")' + re.escape(old) + '(")', rf"\g<1>{new}\2", text)
    if count != 1:
        raise Stop("failed", f'VersionConsistencyTests `publishedVersion == "{old}"` pin not found exactly once')
    return text


METADATA_FILES = ("Formula/logic-pro-mcp.rb", "server.json", "README.md", "Tests/LogicProMCPTests/VersionConsistencyTests.swift")
DOCS_FILES = ("README.md", "docs/roadmap/README.md")


def pr_stage(ctx, name, branch, title, edit, checks, body, allowed, complete):
    """Shared by metadata and docs. Resumes at the first missing step: edit+push, PR, land."""
    found = pr_for_branch(branch)
    if found and found["state"] == "OPEN":
        return land(ctx, found["number"])
    if found and found["state"] == "MERGED":
        raise Stop("failed", f"#{found['number']} merged but main does not carry the {name} output")
    pushed = bool(git(["ls-remote", "--heads", "origin", branch], str(ctx.root)).stdout.strip())
    if ctx.dry:
        with worktree(ctx, name, "origin/main") as wt:
            changed = edit(wt)
            return "skipped", f"dry-run: would open '{title}' touching {','.join(changed) or 'nothing'}, then land"
    if pushed:
        # A branch is reused only if it is this stage's output: its paths and its contents are checked, not its name.
        git(["fetch", "--quiet", "origin", branch], str(ctx.root))
        changed = git(["diff", "--name-only", "origin/main...FETCH_HEAD"], str(ctx.root)).stdout.split()
        if set(changed) - set(allowed):
            raise Stop("failed", f"branch-has-unexpected-paths: {','.join(sorted(set(changed) - set(allowed)))}"[:160])
        if not complete(lambda path: git(["show", f"FETCH_HEAD:{path}"], str(ctx.root), check=False).stdout):
            raise Stop("failed", f"branch-does-not-contain-the-{name}-output: {branch} fails the stage's own predicate")
    else:
        with worktree(ctx, name, "origin/main") as wt:
            changed = edit(wt)
            for argv, env in checks(wt):
                done = run(argv, cwd=wt, check=False, env=env)
                if done.returncode != 0:
                    raise Stop("failed", f"check {' '.join(map(str, argv[:3]))}: {failure_cause(done)}")
            git(["checkout", "--quiet", "-b", branch], wt)
            git(["add", "-A"], wt)
            git(["commit", "--quiet", "-m", title], wt)
            git(["push", "--quiet", "origin", branch], wt)
    ctx.work.mkdir(parents=True, exist_ok=True)
    path = ctx.work / f"{name}-body.md"
    path.write_text(body(changed), encoding="utf-8")
    url = gh(["pr", "create", "-R", REPO, "--base", "main", "--head", branch, "--title", title, "--body-file", str(path)]).stdout.strip()
    pr = int(url.rstrip("/").rsplit("/", 1)[1])
    status, detail = land(ctx, pr)
    return status, f"{url} {detail}"




def metadata_complete(ctx, formula, server, readme, version_test):
    """All of: Formula version, its sha256 equal to the named release's archive, server.json version and release URL,
    README wording, and the `publishedVersion == "X"` pin of VersionConsistencyTests (it compares that pin with server.json)."""
    if not re.search(rf'^\s*#expect\(publishedVersion == "{re.escape(ctx.ver)}"\)', version_test or "", re.M):
        return False
    publisher = server.get("_meta", {}).get("io.modelcontextprotocol.registry/publisher-provided", {})
    release_url = publisher.get("distribution", {}).get("release", "")
    sha = re.search(r'^\s*sha256\s+"([0-9a-f]{64})"', formula, re.M)
    installers = re.findall(r"/(v[0-9][0-9.]*)/Scripts/install\.sh", readme)
    if "https://github.com/MongLong0214/logic-pro-mcp/releases/download/v#{version}/LogicProMCP-macOS-universal.tar.gz" not in formula \
            or len(installers) < 2 or set(installers) != {ctx.version} \
            or f"names the published registry release (`{ctx.version}`)" not in readme:
        return False
    if formula_version(formula) != ctx.ver or server.get("version") != ctx.ver or not sha \
            or release_url != f"https://github.com/{REPO}/releases/tag/{ctx.version}" \
            or f"published_stable-v{ctx.ver}-" not in readme \
            or not re.search(rf"`{re.escape(ctx.version)}` is the current published stable[^.\n]*\.", readme):
        return False
    try:
        if verify_release(ctx, require_latest=False) != sha.group(1):
            return False
    except Stop:
        return False
    return server.get("packages") == [{
        "registryType": "mcpb", "identifier": f"https://github.com/{REPO}/releases/download/{ctx.version}/{MCPB}",
        "fileSha256": ctx.mcpb_sha, "transport": {"type": "stdio"}}]


def stage_metadata(ctx):
    fetch(ctx)
    formula, server = main_file(ctx, "Formula/logic-pro-mcp.rb"), json.loads(main_file(ctx, "server.json"))
    if metadata_complete(ctx, formula, server, main_file(ctx, "README.md"), main_file(ctx, VERSION_TEST)):
        return "skipped", f"main Formula, sha256, server.json and README name {ctx.ver} and its release"
    old = formula_version(formula)
    if ctx.dry:
        sha = ctx.mcpb_sha = "0" * 64  # the real ones are the verified archive's and bundle's sha256
    elif not remote_tag(ctx):
        raise Stop("failed", "no tag: nothing published to name")
    else:
        sha = verify_release(ctx)

    def edit(wt):
        path = Path(wt)
        (path / "Formula/logic-pro-mcp.rb").write_text(
            formula_cut((path / "Formula/logic-pro-mcp.rb").read_text(), ctx.ver, sha), encoding="utf-8")
        run(["python3", "Scripts/sync-server-json-version.py", ctx.version, "--mcpb-sha256", ctx.mcpb_sha], cwd=wt)
        (path / "README.md").write_text(readme_published((path / "README.md").read_text(), old, ctx.ver), encoding="utf-8")
        test = path / VERSION_TEST
        test.write_text(pin_published_version(test.read_text(), old, ctx.ver), encoding="utf-8")
        return ["Formula/logic-pro-mcp.rb", "server.json", "README.md", test.relative_to(path).as_posix()]

    def checks(wt):
        return [(["bash", "Scripts/ci-verify-formula-sha.sh"], {"GH_TOKEN": gh(["auth", "token"]).stdout.strip()}),
                (["python3", "Scripts/check-registry-metadata-matches-the-release.py"], {}),
                (["python3", "Scripts/check-readme-release-notes.py"], {})]

    def complete(read):
        return metadata_complete(ctx, read("Formula/logic-pro-mcp.rb"), json.loads(read("server.json") or "{}"), read("README.md"), read(VERSION_TEST))

    done = pr_stage(ctx, "metadata", f"release/{ctx.version}-metadata", f"release: publish {ctx.version} metadata (Formula, server.json, README)",
                    edit, checks, lambda changed: (
                        f"## Summary\n\nPost-publish metadata for {ctx.version}, generated by `Scripts/release-pipeline.sh`: the Formula "
                        f"version and sha256 from the verified `SHA256SUMS.txt`, `server.json` (version, release URL and the `.mcpb` package sha256), the README "
                        f"published-stable wording and the pinned `publishedVersion` test.\n\n## Files\n\n"
                        + "\n".join(f"- `{p}`" for p in changed) + "\n\nNo Logic drive; this states no fact about Logic.\n"),
                    METADATA_FILES, complete)
    if done[0] == "done":  # after landing, main must carry the whole output for this version
        fetch(ctx)
        if not complete(lambda path: main_file(ctx, path) or ""):
            raise Stop("failed", "the metadata PR landed but main's Formula, server.json or README do not name the requested version")
    return done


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
    ended = dispatch_and_wait("publish-mcp.yml", sha, {"expected_sha": sha, "expected_version": ctx.version})
    if ended["conclusion"] != "success":
        raise Stop("failed", f"publish-mcp run {ended['id']} ended {ended['conclusion']}")
    if not poll("the registry to list the version", lambda: True if registry_lists(ctx.ver) else None, interval=15, limit=300):
        raise Stop("failed", "registry does not list the version")
    return "done", f"run {ended['id']}; registry lists {ctx.ver}"


# ---------------------------------------------------------------- 9. issues

# The milestone named like the version is the list of what the release finishes. v3.24.0 was public with all 54 issues
# still open: the list stood in a note, and only three of its 25 had reached the script that closed them.

def milestone(ctx):
    found = [m for m in gh_json(["api", f"repos/{REPO}/milestones?state=all&per_page=100"]) or [] if m["title"] == ctx.ver]
    return found[0] if found else None


def milestone_open(number):
    return sorted(gh_json(["api", f"repos/{REPO}/issues?milestone={number}&state=open&per_page=100"]) or [],
                  key=lambda item: item["number"])


def changelog_issues(changelog, version):
    """The issues that the release's own section of the change log names; [Unreleased] while it has no section yet."""
    head = (re.search(rf"^## \[{re.escape(version)}\].*$", changelog, re.M)
            or re.search(r"^## \[Unreleased\].*$", changelog, re.M))
    if not head:
        return []
    rest = changelog[head.end():]
    end = re.search(r"^## ", rest, re.M)
    return sorted({int(n) for n in re.findall(r"(?<![\w/])#(\d+)", rest[: end.start()] if end else rest)})


def unplanned_issues(ctx):
    """Open issues that this release changed and that are in no milestone: nobody has decided whether it finishes them."""
    named = changelog_issues(main_file(ctx, "CHANGELOG.md") or "", ctx.ver)
    free = {i["number"] for i in gh_json(["api", f"repos/{REPO}/issues?milestone=none&state=open&per_page=100"]) or []
            if "pull_request" not in i}
    return [n for n in named if n in free]


def issues_planned(ctx):
    """Refuse a release whose list of finished issues does not exist or leaves one out."""
    if not milestone(ctx):
        raise Stop("failed", f"no milestone {ctx.ver}: it is the list of the issues that this release closes")
    unplanned = unplanned_issues(ctx)
    if unplanned:
        raise Stop("failed", f"the change log names {', '.join(f'#{n}' for n in unplanned)}, open and in no milestone: "
                             f"put each into {ctx.ver} if this release finishes it, otherwise into a later one")


def stage_issues(ctx):
    """Post the prepared answer in every open issue of the milestone and close it; end only when none is open."""
    found = milestone(ctx)
    if not found:
        raise Stop("failed", f"no milestone {ctx.ver}: it is the list of the issues that this release closes")
    waiting, closed, missing = milestone_open(found["number"]), [], []
    if ctx.dry:
        return "skipped", f"dry-run: {len(waiting)} open in milestone {ctx.ver}"
    for item in waiting:
        number = item["number"]
        answer = ctx.work / "answers" / f"{number}.md"
        text = answer.read_text(encoding="utf-8").strip() if answer.exists() else ""
        if "pull_request" in item or not text:
            missing.append(number)
            continue
        said = gh_json(["api", f"repos/{REPO}/issues/{number}/comments?per_page=100"]) or []
        if not any((comment.get("body") or "").replace("\r\n", "\n").strip() == text for comment in said):
            gh(["issue", "comment", str(number), "-R", REPO, "--body-file", str(answer)])
        gh(["issue", "close", str(number), "-R", REPO, "--reason", "completed"])
        closed.append(number)
    if missing:
        raise Stop("failed", f"closed {len(closed)}; still open in milestone {ctx.ver}: "
                             f"{', '.join(f'#{n}' for n in missing)}. Write {ctx.work}/answers/<number>.md for each, "
                             "or move it to a later milestone")
    poll("the milestone to be empty", lambda: None if milestone_open(found["number"]) else True, interval=5, limit=60)
    if found["state"] != "closed":
        gh(["api", "-X", "PATCH", f"repos/{REPO}/milestones/{found['number']}", "-f", "state=closed"])
    return "done" if closed else "skipped", f"milestone {ctx.ver} has no open issue; closed now: {len(closed)}"


# ---------------------------------------------------------------- 10. docs

ROADMAP_ROW = re.compile(r"^\| (#(\d+))( \((?:closed|open)\))? \|", re.M)


def roadmap_states(text, state_of):
    """Rewrite each table row's issue cell to `#N (closed)` when GitHub says closed, else `#N`."""
    def row(match):
        closed = state_of(int(match.group(2))) == "CLOSED"
        return f"| {match.group(1)}{' (closed)' if closed else ''} |"
    return ROADMAP_ROW.sub(row, text)


def issue_state(number):
    return (gh_json(["issue", "view", str(number), "-R", REPO, "--json", "state"]) or {}).get("state")


def stage_docs(ctx):
    fetch(ctx)
    readme, changelog = main_file(ctx, "README.md"), main_file(ctx, "CHANGELOG.md")
    roadmap = main_file(ctx, "docs/roadmap/README.md")
    try:
        current = release_notes.current_version(readme)
    except ValueError:
        current = None
    states = {}
    cached = lambda number: states.setdefault(number, issue_state(number))
    def complete(read):
        text, table = read("README.md"), read("docs/roadmap/README.md")
        try:
            named = release_notes.current_version(text)
        except ValueError:
            return False
        return named == ctx.ver and not release_notes.problems(text, read("CHANGELOG.md") or changelog) and roadmap_states(table, cached) == table

    if current == ctx.ver and not release_notes.problems(readme, changelog) and roadmap_states(roadmap, cached) == roadmap:
        return "skipped", f"README What-changed block is {ctx.ver} and matches the generator; roadmap rows match GitHub"
    if ctx.dry and not any(number == ctx.ver for number, _, _ in release_notes.sections(changelog)):
        return "skipped", f"dry-run: CHANGELOG on main has no {ctx.ver} section yet; would generate the README block after the cut lands"

    def edit(wt):
        path = Path(wt)
        (path / "README.md").write_text(release_notes.apply(
            (path / "README.md").read_text(encoding="utf-8"), (path / "CHANGELOG.md").read_text(encoding="utf-8"), ctx.ver), encoding="utf-8")
        table = path / "docs/roadmap/README.md"
        table.write_text(roadmap_states(table.read_text(encoding="utf-8"), cached), encoding="utf-8")
        return ["README.md", "docs/roadmap/README.md"]

    done = pr_stage(ctx, "docs", f"release/{ctx.version}-docs", f"docs: What changed in {ctx.ver} and roadmap issue states", edit,
                    lambda wt: [(["python3", "Scripts/check-readme-release-notes.py"], {})],
                    lambda changed: (f"## Summary\n\nREADME \"What changed in {ctx.ver}\" regenerated from the CHANGELOG section by "
                                     "`Scripts/release_notes.py write`, and each roadmap table row's issue cell set from GitHub "
                                     "(closed or open); roadmap prose is untouched.\n\nNo Logic drive; this states no fact about Logic.\n"),
                    DOCS_FILES, complete)
    if done[0] == "done":  # a resumed PR may have landed without the whole output: read main again
        fetch(ctx)
        if not complete(lambda path: main_file(ctx, path) or ""):
            raise Stop("failed", "the docs PR landed but main's README block (for this version) or roadmap rows are still incomplete")
    return done


# ---------------------------------------------------------------- 10. site

def stage_site(ctx):
    if site_shows(ctx.ver):
        return "skipped", f"{SITE_URL} shows {ctx.ver}"
    ctx.work.mkdir(parents=True, exist_ok=True)
    clone = ctx.work / "site"
    if not clone.exists():
        gh(["repo", "clone", SITE_REPO, str(clone), "--", "--depth", "1", "--quiet"])
    else:
        git(["pull", "--quiet", "--ff-only"], str(clone), check=False)
    content = clone / "app/content"
    try:
        notes = json.loads((content / "release-facts.json").read_text(encoding="utf-8"))
    except (OSError, ValueError):
        notes = None
    if not isinstance(notes, dict) or notes.get("version") != ctx.ver:
        if ctx.dry:
            return "skipped", "dry-run: site-needs-release-notes"
        raise Stop("failed", "site-needs-release-notes")
    if ctx.dry:
        return "skipped", "dry-run: would write app/content/surface-facts.json, push and deploy"
    with worktree(ctx, "site-tag", ctx.version) as root:
        try:
            facts = dict(version=ctx.ver, **release_notes.surface_counts(root))
        except (OSError, ValueError) as error:
            raise Stop("failed", f"Cannot read surface counts at {ctx.version}: {error}") from error
    path = "app/content/surface-facts.json"
    (clone / path).write_text(json.dumps(facts, indent=2) + "\n", encoding="utf-8")
    git(["add", "--", path], str(clone))
    if git(["status", "--porcelain", "--", path], str(clone)).stdout.strip():
        git(["commit", "--quiet", "-m", f"site: {ctx.version} facts", "--", path], str(clone))
    git(["push", "--quiet", "origin", "HEAD"], str(clone))  # a no-op when an earlier run already pushed it
    run(["vercel", "deploy", "--prod", "--yes"], cwd=str(clone))
    if not poll("the site to show the version", lambda: True if site_shows(ctx.ver) else None, interval=15, limit=300):
        raise Stop("failed", "site does not show the version")
    return "done", f"{SITE_URL} shows {ctx.ver}"


def site_shows(ver):
    """The site's explicit `Published release: [vX.Y.Z]` line names exactly this stable version."""
    try:
        match = re.search(r"^Published release: \[v([^\]]+)\]", http_get(f"{SITE_URL}/llms.txt"), re.M)
    except Exception:
        return False
    return bool(match) and match.group(1) == ver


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

    verified = {}

    def release():
        verified["sha"] = verify_release(ctx)
        verify_public_qualification(ctx, remote_tag(ctx))
        return f"Latest, not draft, assets present, archive sha256 {verified['sha'][:12]} = SHA256SUMS"

    def formula():
        text = main_file(ctx, "Formula/logic-pro-mcp.rb")
        if formula_version(text) != ctx.ver:
            raise Stop("failed", f"main Formula names {formula_version(text)}")
        match = re.search(r'^\s*sha256\s+"([0-9a-f]{64})"', text, re.M)
        if not match or match.group(1) != verified.get("sha"):
            raise Stop("failed", "Formula sha256 != the verified release archive")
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

    def issues():
        found = milestone(ctx)
        left = milestone_open(found["number"]) if found else []
        if not found or left:
            raise Stop("failed", f"milestone {ctx.ver}: " + (f"{len(left)} still open" if found else "does not exist"))
        return f"milestone {ctx.ver} has no open issue"

    for name, probe in (("tag", tag), ("release", release), ("formula", formula), ("registry", registry),
                        ("issues", issues), ("readme", readme), ("site", site)):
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
         "metadata": stage_metadata, "registry": stage_registry, "issues": stage_issues, "docs": stage_docs, "site": stage_site,
         "verify": stage_verify}


def emit(stage, status, detail):
    detail = " ".join(str(detail).split())
    if status != "failed":  # a failure's cause is never cut
        detail = detail[:260]
    print(f"RESULT stage={stage} status={status} detail={detail}", flush=True)


def land_pr(pr):
    """One pull request onto main without a batch: label it merge-ready, make its CI the full run
    (a smoke run from before the label is rerun so change-scope reads the label), then `land`."""
    ctx = Ctx(f"vpr{pr}", False, pr=pr)
    view = pr_view(pr)
    if view["state"] == "OPEN":
        gh(["pr", "edit", str(pr), "-R", REPO, "--add-label", "merge-ready"])
        ci = newest_pr_run(view["headRefOid"])
        if ci is not None and not view["headRefName"].startswith(("release/", "batch/")):
            # Full CI waits for land to post native. A smoke run can omit its verdict
            # job, so wait for native to start or the attempt to finish, even across reruns.
            def settled():
                detail = run_detail(ci["id"])
                if any(job["name"] == "native-logic-e2e" and (job.get("status") == "in_progress" or
                       job.get("conclusion") not in (None, "", "skipped")) for job in detail["jobs"]):
                    return "full"
                if detail["status"] == "completed":
                    return "no native"

            if poll(f"run {ci['id']} to show smoke or full", settled) == "no native":
                gh(["run", "rerun", str(ci["id"]), "-R", REPO])
                sleep(30)
    return land(ctx, pr)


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
    if len(positional) == 2 and positional[0] == "land-pr" and positional[1].isdigit():
        try:
            outcome = land_pr(int(positional[1]))
        except Stop as stop:
            outcome = (stop.status, stop.detail)
        emit("land-pr", *outcome)
        return 0 if outcome[0] in ("done", "skipped") else 1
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
