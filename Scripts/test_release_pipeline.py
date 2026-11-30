#!/usr/bin/env python3
"""Cases for Scripts/release_pipeline.py, Scripts/release_notes.py and Scripts/check-readme-release-notes.py.

`gh` is stubbed through the LPM_GH_BIN seam (a script that answers from a JSON route table and logs
every call), `git` is real, and the Logic-facing steps (`prepare_logic`, `run_native`) are replaced:
no test here drives Logic Pro, GitHub or the network.
"""
import contextlib
import importlib.util
import json
import os
import stat
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

SCRIPTS = Path(__file__).resolve().parent
REPO = SCRIPTS.parent
sys.path.insert(0, str(SCRIPTS))
import release_notes as N  # noqa: E402
import release_pipeline as P  # noqa: E402

SPEC = importlib.util.spec_from_file_location("check_readme_notes", SCRIPTS / "check-readme-release-notes.py")
CHECK = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(CHECK)

FAKE_GH = '''#!/usr/bin/env python3
import json, os, sys
state = json.load(open(os.environ["FAKE_GH"]))
args = sys.argv[1:]
with open(os.environ["FAKE_GH_LOG"], "a") as log:
    log.write(" ".join(args) + "\\n")
line = " ".join(args)
for route in state["routes"]:
    if route["match"] in line:
        out = route.get("out", "")
        if isinstance(out, list):
            out = out.pop(0) if len(out) > 1 else out[0]
            json.dump(state, open(os.environ["FAKE_GH"], "w"))
        sys.stdout.write(out if isinstance(out, str) else json.dumps(out))
        sys.stderr.write(route.get("err", ""))
        sys.exit(route.get("rc", 0))
sys.stderr.write("fake gh: no route for " + line + "\\n")
sys.exit(99)
'''

CHANGELOG = """# Changelog

---

## [Unreleased]

- A new thing (#1). It does more.
  Continued line.
- **Bold title (#2).** And the body.

---

## [1.2.0] — 2026-01-02

Intro prose.

- Older thing.

---

## [1.1.0] — 2025-12-01

- Oldest.
"""


class Fake:
    """A temp dir holding a fake `gh`, its route table and its call log."""

    def __init__(self, routes):
        self.dir = tempfile.TemporaryDirectory()
        base = Path(self.dir.name)
        self.bin, self.state, self.log = base / "gh", base / "state.json", base / "log.txt"
        self.bin.write_text(FAKE_GH)
        self.bin.chmod(self.bin.stat().st_mode | stat.S_IXUSR)
        self.state.write_text(json.dumps({"routes": routes}))
        self.log.write_text("")

    def calls(self):
        return self.log.read_text().splitlines()

    def env(self):
        return mock.patch.dict(os.environ, {"FAKE_GH": str(self.state), "FAKE_GH_LOG": str(self.log)})

    def __enter__(self):
        self._patches = [self.env(), mock.patch.object(P, "GH", str(self.bin)), mock.patch.object(P, "sleep", lambda s: None)]
        for patch in self._patches:
            patch.start()
        return self

    def __exit__(self, *exc):
        for patch in reversed(self._patches):
            patch.stop()
        self.dir.cleanup()


def ctx(version="v1.3.0", dry=False, root=REPO):
    c = P.Ctx(version, dry, root=root)
    c.work, c.date = Path(tempfile.mkdtemp()), "2026-02-03"
    return c


def view(state="OPEN", head="a" * 40, checks=None, merge=None):
    return {"state": state, "headRefOid": head, "headRefName": "release/v1.3.0", "mergeCommit": merge,
            "statusCheckRollup": checks if checks is not None else [{"name": "build", "conclusion": "SUCCESS"}]}


@contextlib.contextmanager
def fake_worktree(ctx_, name, ref):
    yield f"/nonexistent/{name}"


class CutTests(unittest.TestCase):
    def test_changelog_cut_refuses_an_empty_unreleased(self):
        for body in ("", "- No caller-facing changes have landed after the v1.2.0 source candidate.\n"):
            text = CHANGELOG.replace("- A new thing (#1). It does more.\n  Continued line.\n- **Bold title (#2).** And the body.\n", body)
            with self.assertRaises(P.Stop) as caught:
                P.changelog_cut(text, "1.3.0", "2026-02-03")
            self.assertEqual(caught.exception.status, "failed")
            self.assertIn("unreleased-empty", caught.exception.detail)

    def test_changelog_cut_moves_entries_and_writes_the_placeholder(self):
        out = P.changelog_cut(CHANGELOG, "1.3.0", "2026-02-03")
        unreleased = out.split("## [Unreleased]", 1)[1].split("## [1.3.0]", 1)[0]
        self.assertIn("- No caller-facing changes have landed after the v1.3.0 source candidate.", unreleased)
        self.assertNotIn("A new thing", unreleased)
        dated = out.split("## [1.3.0] — 2026-02-03", 1)[1].split("## [1.2.0]", 1)[0]
        self.assertIn("- A new thing (#1). It does more.\n  Continued line.", dated)
        self.assertIn("- **Bold title (#2).** And the body.", dated)
        self.assertIn("\n---\n\n## [1.3.0]", out)
        self.assertNotIn("\n\n\n", out)

    def test_cutting_twice_refuses_because_only_the_placeholder_is_left(self):
        once = P.changelog_cut(CHANGELOG, "1.3.0", "2026-02-03")
        with self.assertRaises(P.Stop):
            P.changelog_cut(once, "1.4.0", "2026-03-03")

    def test_version_file_discovery_equals_the_files_of_pr_1656(self):
        probe = subprocess.run(["git", "-C", str(REPO), "cat-file", "-e", "2935b271"], capture_output=True)
        if probe.returncode != 0:
            self.skipTest("commit 2935b271 (the tree PR #1656 cut from) is not in this clone")
        found = P.discover(REPO, "3.20.0", "2026-11-29", tree="2935b271")
        self.assertEqual(sorted(found), sorted([
            "CHANGELOG.md", "README.md", "Scripts/install.sh",
            "Sources/LogicProMCP/Resources/ResourceProvider.swift", "Sources/LogicProMCP/Server/ServerConfig.swift",
            "Tests/LogicProMCPTests/LogicProServerTransportTests.swift", "Tests/LogicProMCPTests/ResourceProviderTests.swift",
            "Tests/LogicProMCPTests/VersionConsistencyTests.swift", "docs/SETUP.md", "manifest.json"]))

    def test_version_matrix_moves_relative_counterexamples(self):
        text = '("3.21.0", "3.20.0", "3.21.0")\n("3.20.1", "3.20.0", "3.20.1")\n("3.19.0", "3.20.0", "3.19.0")\n'
        self.assertEqual(P.matrix_version(text, "3.20.0", "3.20.1"),
                         '("3.21.0", "3.20.1", "3.21.0")\n("3.20.2", "3.20.1", "3.20.2")\n("3.19.0", "3.20.1", "3.19.0")\n')
        self.assertIn('("3.22.0", "3.21.0", "3.22.0")', P.matrix_version('("3.21.0", "3.20.1", "3.21.0")', "3.20.1", "3.21.0"))

    def test_replace_version_does_not_touch_longer_numbers(self):
        self.assertEqual(P.replace_version("v3.20.0 3.20.01 13.20.0 3.20.0.1", "3.20.0", "3.20.1"), "v3.20.1 3.20.01 13.20.0 3.20.0.1")

    def test_readme_cut_needs_both_pins(self):
        text = "| Server version | 1.2.0 (`ServerConfig.serverVersion`), not yet published |\nThe source is at 1.2.0, which is not published yet.\n"
        out = P.readme_cut(text, "1.2.0", "1.3.0")
        self.assertIn("| Server version | 1.3.0 (", out)
        self.assertIn("The source is at 1.3.0,", out)
        with self.assertRaises(P.Stop):
            P.readme_cut("nothing here", "1.2.0", "1.3.0")

    def test_apply_cut_bumps_a_tree_and_stamps_the_date(self):
        with tempfile.TemporaryDirectory() as tmp:
            files = {
                "Sources/Server/ServerConfig.swift": 'static let serverVersion = "1.2.0"\n',
                "Sources/Res.swift": 'let stamp = "2026-01-02T00:00:00Z"\n',
                "manifest.json": '{"version": "1.2.0"}\n',
                "README.md": "| Server version | 1.2.0 (`ServerConfig.serverVersion`), not yet published |\nThe source is at 1.2.0, which is not published yet.\n",
                "CHANGELOG.md": CHANGELOG,
                "docs/observations/old.json": '"v1.2.0"',
            }
            for name, text in files.items():
                path = Path(tmp) / name
                path.parent.mkdir(parents=True, exist_ok=True)
                path.write_text(text)
            subprocess.run(["git", "-C", tmp, "init", "-q"], check=True)
            subprocess.run(["git", "-C", tmp, "add", "-A"], check=True)
            changed = P.apply_cut(tmp, ctx(), "1.2.0", "2026-01-02")
            self.assertEqual(sorted(changed), ["CHANGELOG.md", "README.md", "Sources/Res.swift",
                                               "Sources/Server/ServerConfig.swift", "manifest.json"])
            self.assertIn('"1.3.0"', (Path(tmp) / "manifest.json").read_text())
            self.assertIn("2026-02-03T00:00:00Z", (Path(tmp) / "Sources/Res.swift").read_text())
            self.assertEqual((Path(tmp) / "docs/observations/old.json").read_text(), '"v1.2.0"')

    def test_test_filter_is_derived_from_the_tests_that_read_docs(self):
        with tempfile.TemporaryDirectory() as tmp:
            tests = Path(tmp) / "Tests"
            tests.mkdir()
            (tests / "ReadsDocs.swift").write_text('struct ReadsDocsTests {\n}\n@Test func readsTheChangelog() {\n  _ = "CHANGELOG.md"\n}\n')
            (tests / "Other.swift").write_text('struct UnrelatedTests {\n}\n')
            subprocess.run(["git", "-C", tmp, "init", "-q"], check=True)
            subprocess.run(["git", "-C", tmp, "add", "-A"], check=True)
            self.assertEqual(P.derive_test_filter(tmp), "ReadsDocsTests|readsTheChangelog")

    def test_ci_doc_checks_are_read_from_ci_yml(self):
        found = P.ci_doc_checks(Path(REPO / ".github/workflows/ci.yml").read_text())
        self.assertIn("python3 Scripts/check-readme-release-notes.py", found)
        self.assertIn("python3 Scripts/check-observation-records.py", found)


class HoldAndTagTests(unittest.TestCase):
    BINDING = ("QUALIFIED_BINDING sha={sha} run_id={run} attempt=1 artifact_id=7 digest=sha256:{d} manifest_sha256={m}\n"
               "DRY_RUN: exact candidate and native qualification passed; no tag was created.\n")

    def run_stage(self, binding_sha, binding_run, hold=None):
        sha, calls = "b" * 40, []

        def release_sh(c, run_id, env):
            calls.append(env)
            if env.get("DRY_RUN") == "1":
                out = self.BINDING.format(sha=binding_sha, run=binding_run, d="d" * 64, m="m" * 64)
                return subprocess.CompletedProcess([], 0, out, "")
            return subprocess.CompletedProcess([], 0, "", "")

        c = ctx()
        env = {"RELEASE_HOLD": hold} if hold else {}
        with mock.patch.dict(os.environ, env), mock.patch.object(P, "fetch"), mock.patch.object(P, "main_head", return_value=sha), \
                mock.patch.object(P, "remote_tag", side_effect=[None, (sha, sha)]), \
                mock.patch.object(P, "candidate_run", return_value={"id": 42}), mock.patch.object(P, "prepare_logic"), \
                mock.patch.object(P, "release_sh", release_sh):
            try:
                return P.stage_qualify_and_tag(c), calls
            except P.Stop as stop:
                return (stop.status, stop.detail), calls

    def test_a_hold_stops_before_any_tag_push(self):
        (status, detail), calls = self.run_stage("b" * 40, "42", hold="waiting for the external review")
        self.assertEqual(status, "held")
        self.assertIn("waiting for the external review", detail)
        self.assertEqual([c.get("DRY_RUN") for c in calls], ["1"], "only the qualification pass ran; nothing tagged")

    def test_a_hold_file_at_the_repo_root_is_read(self):
        with tempfile.TemporaryDirectory() as tmp:
            self.assertIsNone(P.hold_reason(tmp))
            Path(tmp, ".release-hold").write_text("\nreview open on #123\nsecond line\n")
            self.assertEqual(P.hold_reason(tmp), "review open on #123")
            Path(tmp, ".release-hold").write_text("\n")
            self.assertIn("no reason", P.hold_reason(tmp))

    def test_without_a_hold_the_tag_is_made_from_the_qualified_bindings(self):
        (status, detail), calls = self.run_stage("b" * 40, "42")
        self.assertEqual(status, "done", detail)
        self.assertEqual(calls[1]["SKIP_QUALIFICATION"], "1")
        self.assertEqual(calls[1]["EXPECT_BINDING"], f"{'b' * 40} 1 7 sha256:{'d' * 64} {'m' * 64}")

    def test_a_result_for_another_sha_or_run_does_not_tag(self):
        for sha, run in (("c" * 40, "42"), ("b" * 40, "41")):
            (status, detail), calls = self.run_stage(sha, run)
            self.assertEqual(status, "failed", detail)
            self.assertEqual(len(calls), 1, "no tagging call after a mismatching qualification")

    def test_release_sh_checks_the_hold_before_it_creates_the_tag(self):
        script = (SCRIPTS / "release.sh").read_text()
        self.assertLess(script.index("exit 3"), script.index('git tag --no-sign -a'))
        self.assertLess(script.index("QUALIFIED_BINDING"), script.index("exit 3"))
        self.assertIn("SKIP_QUALIFICATION", script)

    def test_preflight_reports_a_hold_before_touching_anything(self):
        with mock.patch.dict(os.environ, {"RELEASE_HOLD": "review"}), mock.patch.object(P, "fetch") as fetch:
            with self.assertRaises(P.Stop) as caught:
                P.stage_preflight(ctx())
        self.assertEqual(caught.exception.status, "held")
        fetch.assert_not_called()


class LandTests(unittest.TestCase):
    def setup_land(self, fake, natives, update_ok=True):
        head = "a" * 40
        stack = contextlib.ExitStack()
        stack.enter_context(fake)
        for name, value in (("fetch", None), ("branch_has_main", update_ok is True), ("prepare_logic", None)):
            stack.enter_context(mock.patch.object(P, name, **({"return_value": value} if name == "branch_has_main" else {})))
        stack.enter_context(mock.patch.object(P, "merge_ref_for", return_value="m" * 40))
        stack.enter_context(mock.patch.object(P, "worktree", fake_worktree))
        stack.enter_context(mock.patch.object(P, "run_native", side_effect=natives))
        stack.enter_context(mock.patch.object(P, "git", side_effect=lambda args, cwd, check=True: subprocess.CompletedProcess(
            [], 0, ("a" * 40 if "^2" in " ".join(args) else "x") + "\n", "")))
        self.addCleanup(stack.close)
        return head

    def routes(self, run_status="in_progress", conclusion=None, extra=None):
        run = {"id": 9, "status": run_status, "conclusion": conclusion, "created_at": "2026-01-01"}
        merged = view("MERGED", merge={"oid": "e" * 40})
        return (extra or []) + [
            {"match": "pr view 7", "out": [json.dumps(view()), json.dumps(view()), json.dumps(view()), json.dumps(merged)]},
            {"match": "actions/runs?head_sha", "out": json.dumps({"workflow_runs": [run]})},
            {"match": "run view 9", "out": json.dumps({"status": "in_progress", "conclusion": None,
                                                         "jobs": [{"name": "release-build", "conclusion": "success"}]})},
            {"match": "pr merge", "out": ""},
            {"match": "run rerun", "out": ""},
        ]

    def test_land_stops_when_update_branch_fails(self):
        fake = Fake(self.routes(extra=[{"match": "pr update-branch", "rc": 1, "err": "conflict"}]))
        self.setup_land(fake, [], update_ok=False)
        with self.assertRaises(P.Stop) as caught:
            P.land(ctx(), 7)
        self.assertIn("update-branch-failed", caught.exception.detail)
        self.assertFalse([c for c in fake.calls() if "pr merge" in c or "run rerun" in c])
        P.run_native.assert_not_called()

    def test_a_native_test_failure_is_never_retried(self):
        fake = Fake(self.routes())
        self.setup_land(fake, [(1, "✘ Test thing() recorded an issue\n✘ Test run with 3 tests failed after 2 seconds")])
        with self.assertRaises(P.Stop) as caught:
            P.land(ctx(), 7)
        self.assertIn("not retried", caught.exception.detail)
        self.assertEqual(P.run_native.call_count, 1)
        self.assertFalse([c for c in fake.calls() if "pr merge" in c])

    def test_an_environmental_failure_is_retried_once_then_lands(self):
        fake = Fake(self.routes())
        self.setup_land(fake, [(1, "stage: logic_not_frontmost"), (0, "ok")])
        status, detail = P.land(ctx(), 7)
        self.assertEqual((status, P.run_native.call_count), ("done", 2))
        self.assertTrue([c for c in fake.calls() if "pr merge 7" in c and "--match-head-commit " + "a" * 40 in c and "--merge" in c])
        self.assertIn("merged as eeeeeeee", detail)

    def test_two_environmental_failures_stop_after_the_one_retry(self):
        fake = Fake(self.routes())
        self.setup_land(fake, [(1, "HTTP Error 502: Bad Gateway"), (1, "HTTP Error 502: Bad Gateway"), (0, "ok")])
        with self.assertRaises(P.Stop) as caught:
            P.land(ctx(), 7)
        self.assertEqual(P.run_native.call_count, 2)
        self.assertIn("twice", caught.exception.detail)

    def test_an_ended_run_is_rerun_with_failed_jobs_only(self):
        fake = Fake(self.routes("completed", "failure"))
        self.setup_land(fake, [(0, "ok")])
        P.land(ctx(), 7)
        reruns = [c for c in fake.calls() if "run rerun" in c]
        self.assertEqual(len(reruns), 1)
        self.assertIn("--failed", reruns[0])

    def test_a_refused_failed_only_rerun_never_falls_back_to_a_full_rerun(self):
        fake = Fake(self.routes("completed", "failure", extra=[{"match": "run rerun", "rc": 1, "err": "no"}]))
        self.setup_land(fake, [])
        with self.assertRaises(P.Stop):
            P.land(ctx(), 7)
        self.assertTrue(all("--failed" in c for c in fake.calls() if "run rerun" in c))
        self.assertEqual(len([c for c in fake.calls() if "run rerun" in c]), 1)

    def test_an_already_merged_pr_is_skipped_and_a_dry_run_changes_nothing(self):
        with Fake([{"match": "pr view 7", "out": json.dumps(view("MERGED", merge={"oid": "f" * 40}))}]) as fake:
            self.assertEqual(P.land(ctx(), 7)[0], "skipped")
        with Fake([{"match": "pr view 7", "out": json.dumps(view())}]) as fake:
            self.assertEqual(P.land(ctx(dry=True), 7)[0], "skipped")
            self.assertEqual(fake.calls(), ["pr view 7 -R MongLong0214/logic-pro-mcp --json state,headRefOid,headRefName,mergeCommit,statusCheckRollup"])

    def test_native_failure_classification(self):
        self.assertEqual(P.classify_native("... logic_not_frontmost ..."), "frontmost-app-not-logic")
        self.assertEqual(P.classify_native("urllib.error.HTTPError: HTTP Error 502: Bad Gateway"), "github-5xx")
        self.assertIsNone(P.classify_native("✘ Test x() failed\nHTTP Error 502: Bad Gateway"))
        self.assertIsNone(P.classify_native("✘ Test run with 2 tests failed after 1.0 seconds"))
        self.assertIsNone(P.classify_native("set_tempo restore mismatch"))


class StageStateTests(unittest.TestCase):
    """Each stage decides 'already done' from stubbed API and ref state."""

    def test_cut_is_done_when_main_carries_the_version_or_a_pr_exists(self):
        server = 'static let serverVersion = "1.3.0"'
        with mock.patch.object(P, "fetch"), mock.patch.object(P, "main_file", return_value=server):
            self.assertEqual(P.stage_cut(ctx()), ("skipped", "main-already-at-1.3.0"))
        server = 'static let serverVersion = "1.2.0"'
        with Fake([{"match": "pr list", "out": json.dumps([{"number": 5, "state": "OPEN"}])}]), \
                mock.patch.object(P, "fetch"), mock.patch.object(P, "main_file", return_value=server):
            self.assertEqual(P.stage_cut(ctx()), ("skipped", "pr#5-open"))

    def test_candidate_is_done_when_a_dispatch_run_succeeded_for_the_head(self):
        runs = {"workflow_runs": [{"id": 3, "head_sha": "s" * 40, "created_at": "1", "status": "completed", "conclusion": "success"}]}
        with Fake([{"match": "workflows/release.yml/runs", "out": json.dumps(runs)}]), mock.patch.object(P, "fetch"), \
                mock.patch.object(P, "main_head", return_value="s" * 40), mock.patch.object(P, "remote_tag", return_value=None), \
                mock.patch.object(P, "main_file", return_value='static let serverVersion = "1.3.0"'):
            self.assertEqual(P.stage_candidate(ctx()), ("skipped", "run 3 success for ssssssss"))

    def test_candidate_dry_run_dispatches_nothing(self):
        with Fake([{"match": "workflows/release.yml/runs", "out": json.dumps({"workflow_runs": []})}]) as fake, mock.patch.object(P, "fetch"), \
                mock.patch.object(P, "main_head", return_value="s" * 40), mock.patch.object(P, "remote_tag", return_value=None), \
                mock.patch.object(P, "main_file", return_value='static let serverVersion = "1.3.0"'):
            status, detail = P.stage_candidate(ctx(dry=True))
            self.assertEqual(status, "skipped")
            self.assertIn("would dispatch", detail)
            self.assertFalse([c for c in fake.calls() if "workflow run" in c])

    def test_a_failed_dispatch_is_retried_at_most_twice(self):
        sha = "s" * 40
        failed = lambda n: {"id": n, "head_sha": sha, "created_at": str(n), "status": "completed", "conclusion": "failure"}
        state = {"n": 0}

        def dispatch_runs(workflow, head):
            return [failed(i) for i in range(1, state["n"] + 1)]

        def gh_call(args, check=True, stdin=None):
            if args[:2] == ["workflow", "run"]:
                state["n"] += 1
            return subprocess.CompletedProcess([], 0, "", "")

        with mock.patch.object(P, "fetch"), mock.patch.object(P, "main_head", return_value=sha), \
                mock.patch.object(P, "remote_tag", return_value=None), mock.patch.object(P, "sleep", lambda s: None), \
                mock.patch.object(P, "main_file", return_value='static let serverVersion = "1.3.0"'), \
                mock.patch.object(P, "dispatch_runs", dispatch_runs), mock.patch.object(P, "gh", gh_call), \
                mock.patch.object(P, "gh_json", side_effect=lambda args: failed(int(args[1].rsplit("/", 1)[1]))):
            with self.assertRaises(P.Stop) as caught:
                P.stage_candidate(ctx())
        self.assertEqual(state["n"], 3, "one dispatch and two retries")
        self.assertIn("3 times", caught.exception.detail)

    def test_qualify_and_tag_is_done_when_the_tag_is_on_origin(self):
        with mock.patch.object(P, "fetch"), mock.patch.object(P, "main_head", return_value="s" * 40), \
                mock.patch.object(P, "remote_tag", return_value=("t" * 40, "s" * 40)):
            self.assertEqual(P.stage_qualify_and_tag(ctx())[0], "skipped")

    def test_metadata_registry_docs_and_site_read_their_own_state(self):
        formula = 'class X\n  version "1.3.0"\nend\n'
        with mock.patch.object(P, "fetch"), mock.patch.object(P, "main_file", side_effect=lambda c, p: formula if p.endswith(".rb") else '{"version": "1.3.0"}'):
            self.assertEqual(P.stage_metadata(ctx())[0], "skipped")
        with mock.patch.object(P, "registry_lists", return_value=True):
            self.assertEqual(P.stage_registry(ctx())[0], "skipped")
        readme = N.apply("x\n<!-- release-notes:begin 1.1.0 -->\n<!-- release-notes:end -->\n", CHANGELOG, "1.2.0")
        with mock.patch.object(P, "fetch"), mock.patch.object(P, "main_file", side_effect=lambda c, p: readme if p == "README.md" else CHANGELOG):
            self.assertEqual(P.stage_docs(ctx("v1.2.0"))[0], "skipped")
        with mock.patch.object(P, "site_shows", return_value=True):
            self.assertEqual(P.stage_site(ctx())[0], "skipped")

    def test_publish_verify_needs_a_tag_and_a_dry_run_reports_it(self):
        with mock.patch.object(P, "remote_tag", return_value=None):
            self.assertEqual(P.stage_publish_verify(ctx(dry=True))[0], "skipped")
            with self.assertRaises(P.Stop):
                P.stage_publish_verify(ctx())

    def test_release_must_be_latest_and_complete(self):
        release = {"draft": False, "prerelease": False, "assets": [{"name": n} for n in (
            "LogicProMCP", P.ASSET, "LogicProMCP-macOS-arm64.tar.gz", "RELEASE-METADATA.json", "SHA256SUMS.txt")]}
        with mock.patch.object(P, "release_of", return_value=release), mock.patch.object(P, "latest_stable", return_value="v1.2.0"):
            with self.assertRaises(P.Stop) as caught:
                P.verify_release(ctx())
            self.assertIn("Latest is", caught.exception.detail)

    def test_the_runner_prints_one_result_line_and_exits_nonzero_on_failed_or_held(self):
        with mock.patch.dict(P.FUNCS, {"preflight": lambda c: (_ for _ in ()).throw(P.Stop("held", "because"))}):
            with mock.patch("builtins.print") as printed:
                self.assertEqual(P.main(["x", "v1.3.0", "--until", "preflight"]), 3)
        printed.assert_called_with("RESULT stage=preflight status=held detail=because", flush=True)
        with mock.patch.dict(P.FUNCS, {"preflight": lambda c: ("failed", "bad")}), mock.patch("builtins.print"):
            self.assertEqual(P.main(["x", "v1.3.0", "--until", "preflight"]), 1)
        self.assertEqual(P.main(["x", "1.3.0"]), 2)
        self.assertEqual(P.main(["x", "v1.3.0", "--from", "verify", "--until", "cut"]), 2)


class DocsTests(unittest.TestCase):
    def test_generator_output_is_what_the_check_accepts(self):
        readme = N.apply("top\n<!-- release-notes:begin 1.1.0 -->\nold\n<!-- release-notes:end -->\nbottom [What changed in 1.1.0](#what-changed-in-110)\n",
                         CHANGELOG, "1.2.0")
        self.assertIn("<!-- release-notes:begin 1.2.0 -->\n## What changed in 1.2.0\n\nCompared with v1.1.0.", readme)
        self.assertIn("Intro prose.\n\n- Older thing.\n<!-- release-notes:end -->", readme)
        self.assertIn("[What changed in 1.2.0](#what-changed-in-120)", readme)
        self.assertEqual(N.problems(readme, CHANGELOG), [])

    def test_a_readme_that_disagrees_with_the_generator_fails_the_check(self):
        readme = N.apply("<!-- release-notes:begin 1.1.0 -->\n<!-- release-notes:end -->\n", CHANGELOG, "1.2.0")
        self.assertTrue(N.problems(readme.replace("Older thing.", "Hand edit."), CHANGELOG))
        self.assertTrue(N.problems(readme, CHANGELOG.replace("Older thing.", "Changed thing.")))
        self.assertTrue(N.problems("no markers", CHANGELOG))
        with tempfile.TemporaryDirectory() as tmp:
            Path(tmp, "README.md").write_text(readme.replace("Older thing.", "Hand edit."))
            Path(tmp, "CHANGELOG.md").write_text(CHANGELOG)
            with mock.patch.object(CHECK, "REPO", tmp), mock.patch("sys.stderr"):
                self.assertEqual(CHECK.main(), 1)
            Path(tmp, "README.md").write_text(readme)
            with mock.patch.object(CHECK, "REPO", tmp):
                self.assertEqual(CHECK.main(), 0)

    def test_the_repository_readme_matches_its_generator(self):
        self.assertEqual(CHECK.main(), 0)

    def test_item_summary_stops_at_the_first_sentence_outside_backticks(self):
        self.assertEqual(N.first_sentence("Uses `a. b` here. More."), "Uses `a. b` here.")
        self.assertEqual(N.first_sentence("**Title (#1).** Body text."), "**Title (#1).**")
        self.assertTrue(N.first_sentence("word " * 200).endswith("…"))

    def test_roadmap_rows_follow_the_issue_state_and_prose_is_untouched(self):
        text = "prose #5 stays\n| #5 | does x |\n| #6 (closed) | does y |\n| other | z |\n"
        out = P.roadmap_states(text, lambda n: "CLOSED" if n == 5 else "OPEN")
        self.assertEqual(out, "prose #5 stays\n| #5 (closed) | does x |\n| #6 | does y |\n| other | z |\n")
        self.assertEqual(P.roadmap_states(out, lambda n: "CLOSED" if n == 5 else "OPEN"), out)

    def test_metadata_edits(self):
        formula = 'class X\n  version "1.2.0"\n  on_macos do\n    sha256 "' + "a" * 64 + '"\n  end\nend\n'
        out = P.formula_cut(formula, "1.3.0", "b" * 64)
        self.assertIn('version "1.3.0"', out)
        self.assertIn("b" * 64, out)
        readme = ("published_stable-v1.2.0-blue\n| Server version | 1.3.0 (`ServerConfig.serverVersion`), not yet published |\n"
                  "| Release state | **Current published stable**: [`v1.2.0`](https://x/tag/v1.2.0) |\n"
                  "`v1.2.0` is the current published stable. The source is at 1.3.0.\n/v1.2.0/Scripts/install.sh\n"
                  "names the published registry release (`v1.2.0`)\n")
        out = P.readme_published(readme, "1.2.0", "1.3.0")
        self.assertNotIn("1.2.0", out)
        self.assertNotIn("not yet published", out)
        self.assertIn("`v1.3.0` is the current published stable. The Formula and `server.json` name it", out)


if __name__ == "__main__":
    unittest.main()
