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
import shutil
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

_SHARD = P.script_module("ci-test-shard-manifest.py")
# Stages that drive Logic take the real live lock, at a path no other process uses.
os.environ["LPM_LIVE_LOCK"] = str(Path(tempfile.mkdtemp()) / "LIVE.lock")
os.environ.pop("LPM_LIVE_LOCK_INHERITED", None)
SPEC = importlib.util.spec_from_file_location("check_readme_notes", SCRIPTS / "check-readme-release-notes.py")
CHECK = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(CHECK)

REAL_AX_MAIN_DOCUMENT, REAL_CLOSE_CHOOSER = P.ax_main_document, P.close_chooser


def setUpModule():
    """Logic's AX main window follows the fixture copy unless a test says otherwise."""
    def fixture_is_main():
        try:
            return Path(json.loads(P.fixture_record().read_text())["path"]).resolve()
        except (OSError, ValueError, KeyError):
            return None
    for name, fake in (("ax_main_document", fixture_is_main), ("close_chooser", lambda: None),
                       ("ax_trusted", lambda: True)):
        patcher = mock.patch.object(P, name, side_effect=fake)
        patcher.start()
        unittest.addModuleCleanup(patcher.stop)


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
    c.work, c.date = Path(tempfile.mkdtemp()) / "work-not-created-yet", "2026-02-03"
    c.mcpb_sha = "b" * 64  # what verify_release reads from the published SHA256SUMS
    return c


def view(state="OPEN", head="a" * 40, checks=None, merge=None):
    return {"state": state, "headRefOid": head, "headRefName": "release/v1.3.0", "mergeCommit": merge,
            "statusCheckRollup": checks if checks is not None else [{"name": "build", "conclusion": "SUCCESS"}]}


@contextlib.contextmanager
def fake_worktree(ctx_, name, ref):
    yield f"/nonexistent/{name}"


PIN = '    #expect(publishedVersion == "1.3.0")\n'


def complete(c, formula, server, readme, pin=PIN):
    return P.metadata_complete(c, formula, server, readme, pin)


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

    def test_a_duplicated_server_version_row_is_refused(self):
        row = "| Server version | 1.2.0 (`ServerConfig.serverVersion`), not yet published |\nThe source is at 1.2.0, which is not published yet.\n"
        with self.assertRaises(P.Stop):
            P.readme_cut(row + row, "1.2.0", "1.3.0")

    WITNESS_IDS = ["M.W/changelogSupersedesRemovedCoordinateFreeControl()", "M.W/readme_version_references_match_server_version()",
                   "M.W/versionReleaseTimestamp_matches_latest_changelog_release_date()"]

    def cut_run(self, skipped=(), list_ids=None, listed=None):
        seen = {}
        inventory = list_ids if list_ids is not None else ["M.ReadsDocsTests/a()", "M.Other/b()"] + self.WITNESS_IDS

        def fake_run(argv, **kw):
            argv = [str(a) for a in argv]
            if argv[:3] == ["swift", "test", "list"]:
                return cp(0, "\n".join(inventory) + "\n")
            seen["argv"] = argv
            cases = "".join(f'<testcase classname="M.{i.split(".")[1].split("/")[0]}" name="{i.split("/")[1]}">'
                            f'{"<skipped/>" if i in skipped else ""}</testcase>'
                            for i in inventory if i.split(".")[1].split("/")[0] in ("ReadsDocsTests", "W"))
            Path(argv[argv.index("--xunit-output") + 1]).write_text(f"<testsuites><testsuite>{cases}</testsuite></testsuites>")
            return cp(0)

        with mock.patch.object(P, "run", fake_run), mock.patch.object(P, "derive_test_names", return_value={"ReadsDocsTests", "W"}), \
                mock.patch.object(_SHARD, "read_not_run", return_value={i: 1 for i in (listed or [])}):
            return seen, P.run_cut_tests(str(REPO))


    def test_the_cut_test_filter_is_the_hosted_builder_and_matches_the_source_location_suffix(self):
        seen, counts = self.cut_run()
        pattern = seen["argv"][seen["argv"].index("--filter") + 1]
        for form in ("M.ReadsDocsTests/a()", "M.ReadsDocsTests/a()/ReadsDocs.swift:10:5", self.WITNESS_IDS[0] + "/F.swift:1:2"):
            self.assertRegex(form, pattern)
        self.assertNotRegex("M.Other/b()", pattern)
        self.assertEqual(counts, (4, 0))

    def test_a_listed_skip_is_reported_as_a_skip_and_a_skipped_witness_fails(self):
        _, counts = self.cut_run(skipped=["M.ReadsDocsTests/a()"], listed=["M.ReadsDocsTests/a()"])
        self.assertEqual(counts, (3, 1), "reported as ran/skipped, not as 'every test ran'")
        with self.assertRaises(P.Stop) as caught:
            self.cut_run(skipped=[self.WITNESS_IDS[0]], listed=[self.WITNESS_IDS[0]])  # even listed as not-run
        self.assertIn("was skipped", caught.exception.detail)

    def test_a_renamed_witness_fails_the_step_instead_of_silently_not_running(self):
        with self.assertRaises(P.Stop) as caught:
            self.cut_run(list_ids=["M.ReadsDocsTests/a()"] + self.WITNESS_IDS[1:])
        self.assertIn("witness test not in the selection", caught.exception.detail)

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

    def test_test_names_are_derived_from_the_tests_that_read_docs(self):
        with tempfile.TemporaryDirectory() as tmp:
            tests = Path(tmp) / "Tests"
            tests.mkdir()
            (tests / "ReadsDocs.swift").write_text('struct ReadsDocsTests {\n}\nstruct InstallerFixture {\n}\n@Test func readsTheChangelog() {\n  _ = "CHANGELOG.md"\n}\n')
            (tests / "Other.swift").write_text('struct UnrelatedTests {\n}\n')
            subprocess.run(["git", "-C", tmp, "init", "-q"], check=True)
            subprocess.run(["git", "-C", tmp, "add", "-A"], check=True)
            self.assertEqual(P.derive_test_names(tmp), {"ReadsDocsTests", "InstallerFixture", "readsTheChangelog"})

    def test_selection_uses_exact_inventory_ids_and_ignores_helper_types(self):
        inventory = ["M.ReadsDocsTests/a()", "M.ReadsDocsTests/b()", "M.readsTheChangelog()", "M.UnrelatedTests/c()"]
        chosen = P.select_ids(inventory, {"ReadsDocsTests", "InstallerFixture", "readsTheChangelog"})
        self.assertEqual(chosen, ["M.ReadsDocsTests/a()", "M.ReadsDocsTests/b()", "M.readsTheChangelog()"])

    def test_a_missing_intended_test_fails_even_when_the_others_ran(self):
        ids = ["M.ReadsDocsTests/a()", "M.ReadsDocsTests/b()"]

        def xunit(cases):
            body = "".join(f'<testcase classname="{c}" name="{n}">{extra}</testcase>' for c, n, extra in cases)
            directory = tempfile.mkdtemp()
            Path(directory, "r.xml").write_text(f"<testsuites><testsuite>{body}</testsuite></testsuites>")
            return directory

        P.verify_executed(ids, xunit([("M.ReadsDocsTests", "a()", ""), ("M.ReadsDocsTests", "b()", "")]))
        with self.assertRaises(P.Stop) as missing:
            P.verify_executed(ids, xunit([("M.ReadsDocsTests", "a()", ""), ("M.Other", "x()", "")]))
        self.assertIn("did not run", missing.exception.detail)
        with self.assertRaises(P.Stop):
            P.verify_executed(ids, xunit([("M.ReadsDocsTests", "a()", ""), ("M.ReadsDocsTests", "b()", "<failure/>")]))
        with self.assertRaises(P.Stop):
            P.verify_executed(ids, xunit([("M.ReadsDocsTests", "a()", ""), ("M.ReadsDocsTests", "b()", "<skipped/>")]))
        skipped = xunit([("M.ReadsDocsTests", "a()", ""), ("M.ReadsDocsTests", "b()", "<skipped/>")])
        P.verify_executed(ids, skipped, may_skip={"M.ReadsDocsTests/b()"})  # a test the repo lists as not run here

    def test_publication_output_feeds_the_next_cut(self):
        candidate = ("published_stable-v1.1.0-blue\n| Server version | 1.2.0 (`ServerConfig.serverVersion`), not yet published |\n"
                     "| Release state | **Current published stable**: [`v1.1.0`](https://x/tag/v1.1.0) |\n"
                     "`v1.1.0` is the current published stable. The source is at 1.2.0, which is not published yet. The Formula and "
                     "`server.json` name `v1.1.0`, and the installer URLs below pin it.\n/v1.1.0/Scripts/install.sh\n"
                     "names the published registry release (`v1.1.0`)\n")
        published = P.readme_published(candidate, "1.1.0", "1.2.0")
        self.assertNotIn("not yet published", published)
        again = P.readme_cut(published, "1.2.0", "1.3.0")
        self.assertIn("| Server version | 1.3.0 (`ServerConfig.serverVersion`), not yet published |", again)
        self.assertIn("`v1.2.0` is the current published stable. The source is at 1.3.0, which is not published yet. The Formula", again)
        self.assertEqual(P.readme_cut(candidate, "1.2.0", "1.3.0").count("1.3.0"), 2)

    PUBLISHED_PARAGRAPH = ("`v1.2.0` is the current published stable on Homebrew, the MCP registry and GitHub. The source is at 1.2.0. "
                           "The Formula and `server.json` name `v1.2.0`, and the installer URLs below pin it. The installer line is "
                           "also in [docs/SETUP.md](docs/SETUP.md). 1.1.0 was a GitHub-only release, superseded by 1.2.0.\n")
    PUBLISHED_ROW = "| Server version | 1.2.0 (`ServerConfig.serverVersion`) |\n"

    def test_the_cut_handles_the_hand_written_published_paragraph(self):
        out = P.readme_cut(self.PUBLISHED_ROW + self.PUBLISHED_PARAGRAPH, "1.2.0", "1.3.0")
        self.assertIn("| Server version | 1.3.0 (`ServerConfig.serverVersion`), not yet published |", out)
        self.assertIn("`v1.2.0` is the current published stable on Homebrew, the MCP registry and GitHub. "
                      "The source is at 1.3.0, which is not published yet. The Formula and `server.json` name `v1.2.0`,", out)
        self.assertIn("1.1.0 was a GitHub-only release, superseded by 1.2.0.", out)
        self.assertEqual(P.readme_cut(out, "1.3.0", "1.4.0").count("1.4.0"), 2, "a candidate cut again still moves both pins")

    def test_the_published_paragraph_naming_another_source_version_is_refused(self):
        with self.assertRaises(P.Stop):
            P.readme_cut(self.PUBLISHED_ROW + self.PUBLISHED_PARAGRAPH.replace("source is at 1.2.0", "source is at 1.1.5"), "1.2.0", "1.3.0")

    def test_the_hand_written_published_paragraph_survives_a_full_release_round_trip(self):
        readme = ("published_stable-v1.2.0-blue\n" + self.PUBLISHED_ROW + "| Release state | **Current published stable**: "
                  "[`v1.2.0`](https://x/tag/v1.2.0) (Homebrew, MCP registry, GitHub) |\n" + self.PUBLISHED_PARAGRAPH +
                  "/v1.2.0/Scripts/install.sh\n/v1.2.0/Scripts/install.sh\nnames the published registry release (`v1.2.0`)\n")
        cut = P.readme_cut(readme, "1.2.0", "1.3.0")
        published = P.readme_published(cut, "1.2.0", "1.3.0")
        self.assertNotIn("1.2.0", published.split("superseded")[0])
        self.assertIn("`v1.3.0` is the current published stable on Homebrew, the MCP registry and GitHub. The Formula and `server.json` name it,", published)
        self.assertNotIn("not yet published", published)
        c = ctx()
        c.version, c.ver = "v1.3.0", "1.3.0"
        formula = 'version "1.3.0"\nsha256 "' + "a" * 64 + '"\nhttps://github.com/MongLong0214/logic-pro-mcp/releases/download/v#{version}/LogicProMCP-macOS-universal.tar.gz\n'
        server = {"version": "1.3.0", "_meta": {"io.modelcontextprotocol.registry/publisher-provided": {
            "distribution": {"release": "https://github.com/MongLong0214/logic-pro-mcp/releases/tag/v1.3.0"}}},
            "packages": StageStateTests.SERVER["packages"]}
        with mock.patch.object(P, "verify_release", return_value="a" * 64):
            self.assertTrue(complete(c, formula, server, published))

    def test_the_cut_leaves_history_and_the_published_pin_and_metadata_moves_the_pin(self):
        swift = ('// 1.2.0 labelled a stale snapshot live\n/// 1.2.0 reported a bad age\nstatic let serverVersion = "1.2.0"\n'
                 '    #expect(sourceCandidateVersion == "1.2.0")\n    #expect(publishedVersion == "1.1.0")\n')
        only_comment = "// 1.2.0 was the release that broke this\nlet x = 1\n"
        with tempfile.TemporaryDirectory() as tmp:
            for name, text in {"Sources/A.swift": swift, "Sources/Only.swift": only_comment,
                               "Tests/V/VersionConsistencyTests.swift": swift.replace('publishedVersion == "1.1.0"', 'publishedVersion == "1.2.0"'),
                               "README.md": "| Server version | 1.2.0 (`ServerConfig.serverVersion`), not yet published |\nThe source is at 1.2.0, which is not published yet.\n",
                               "CHANGELOG.md": CHANGELOG}.items():
                path = Path(tmp) / name
                path.parent.mkdir(parents=True, exist_ok=True)
                path.write_text(text)
            subprocess.run(["git", "-C", tmp, "init", "-q"], check=True)
            subprocess.run(["git", "-C", tmp, "add", "-A"], check=True)
            changed = P.apply_cut(tmp, ctx(), "1.2.0", "2026-01-02")
            self.assertNotIn("Sources/Only.swift", changed, "a file whose only mention is a comment is not a pin")
            a = (Path(tmp) / "Sources/A.swift").read_text()
            self.assertIn("// 1.2.0 labelled a stale snapshot live", a)
            self.assertIn("/// 1.2.0 reported a bad age", a)
            self.assertIn('serverVersion = "1.3.0"', a)
            cut = (Path(tmp) / "Tests/V/VersionConsistencyTests.swift").read_text()
            self.assertIn('sourceCandidateVersion == "1.3.0"', cut)
            self.assertIn('publishedVersion == "1.2.0"', cut, "the last published version is not the cut's to move")
            self.assertIn('publishedVersion == "1.3.0"', P.pin_published_version(cut, "1.2.0", "1.3.0"))
            with self.assertRaises(P.Stop):
                P.pin_published_version("nothing", "1.2.0", "1.3.0")

    def test_ci_doc_checks_are_read_from_ci_yml(self):
        found = P.ci_doc_checks(Path(REPO / ".github/workflows/ci.yml").read_text())
        self.assertIn("python3 Scripts/check-readme-release-notes.py", found)
        self.assertIn("python3 Scripts/check-observation-records.py", found)


def cp(code=0, out="", err=""):
    return subprocess.CompletedProcess([], code, out, err)


class HoldAndTagTests(unittest.TestCase):
    def run_stage(self, release_result, remote=None):
        sha, calls = "b" * 40, []

        def release_sh(c, run_id, env):
            calls.append(env)
            return release_result

        note = f"Release v1.3.0\nNative-qualified: {sha}\nCandidate-run-id: 42\n"
        with mock.patch.object(P, "fetch"), mock.patch.object(P, "main_head", return_value=sha), \
                mock.patch.object(P, "remote_tag", side_effect=[None, remote or (sha, sha)]), mock.patch.object(P, "sync_checkout"), \
                mock.patch.object(P, "candidate_run", return_value={"id": 42}), mock.patch.object(P, "prepare_logic"), \
                mock.patch.object(P, "git", return_value=cp(0, note)), mock.patch.object(P, "release_sh", release_sh):
            try:
                return P.stage_qualify_and_tag(ctx()), calls
            except P.Stop as stop:
                return (stop.status, stop.detail), calls

    def test_qualification_and_tag_are_one_release_sh_invocation(self):
        (status, detail), calls = self.run_stage(cp(0))
        self.assertEqual(status, "done", detail)
        self.assertEqual(calls, [{}], "one call, with no qualification-skipping input")

    def test_a_hold_reported_by_release_sh_is_held_and_the_next_run_qualifies_again(self):
        (status, detail), calls = self.run_stage(cp(3, "", "HELD: waiting for the external review"))
        self.assertEqual(status, "held")
        self.assertIn("external review", detail)
        (status, _), again = self.run_stage(cp(0))
        self.assertEqual((status, again), ("done", [{}]))

    def test_the_hold_reason_is_the_one_release_sh_printed_not_the_qualification_output(self):
        (status, detail), _ = self.run_stage(cp(3, "qualification output line\n", "noise\nHELD: external review open\n"))
        self.assertEqual(status, "held")
        self.assertIn("external review open", detail)
        self.assertNotIn("qualification output", detail)

    def test_a_tag_for_another_sha_is_refused(self):
        (status, detail), _ = self.run_stage(cp(0), remote=("t" * 40, "c" * 40))
        self.assertEqual(status, "failed")

    def test_a_hold_file_at_the_repo_root_is_read(self):
        with tempfile.TemporaryDirectory() as tmp:
            self.assertIsNone(P.hold_reason(tmp))
            Path(tmp, ".release-hold").write_text("\nreview open on #123\nsecond line\n")
            self.assertEqual(P.hold_reason(tmp), "review open on #123")
            Path(tmp, ".release-hold").write_text("\n")
            self.assertIn("no reason", P.hold_reason(tmp))

    def test_preflight_reports_a_hold_before_the_checkout_checks(self):
        with mock.patch.dict(os.environ, {"RELEASE_HOLD": "review"}), mock.patch.object(P, "fetch"), \
                mock.patch.object(P, "remote_tag", return_value=None), mock.patch.object(P, "git") as git:
            with self.assertRaises(P.Stop) as caught:
                P.stage_preflight(ctx())
        self.assertEqual(caught.exception.status, "held")
        git.assert_not_called()

    def test_a_rerun_after_the_tag_push_does_not_fail_preflight(self):
        with mock.patch.object(P, "fetch"), mock.patch.object(P, "remote_tag", return_value=("t", "s")):
            self.assertEqual(P.stage_preflight(ctx())[0], "skipped")


class ReleaseShTests(unittest.TestCase):
    """Run the real Scripts/release.sh against a local origin with a stubbed gh, verifier and qualifier."""

    STUB_VERIFIER = """#!/usr/bin/env python3
import json, os, sys
cmd = sys.argv[1]
if cmd == "run":
    print(json.dumps({"run_attempt": 1, "artifact_id": 5, "artifact_digest": "sha256:" + "d" * 64}))
elif cmd == "extract":
    directory = sys.argv[sys.argv.index("--directory") + 1]
    os.makedirs(directory, exist_ok=True)
    open(os.path.join(directory, "LogicProMCP"), "w").write("binary")
elif cmd == "package":
    print(json.dumps({"manifest_sha256": "m" * 64}))
"""
    STUB_GH = """#!/bin/sh
case "$*" in
  *--slurp*) echo '[]' ;;
  "auth status") ;;
  *) echo '{"run_attempt": 1}' ;;
esac
"""

    def sandbox(self, qualifier_exit):
        if not os.path.isdir("/Library/Developer/CommandLineTools"):
            self.skipTest("release.sh requires the Command Line Tools directory")
        tmp = Path(tempfile.mkdtemp())
        git = lambda *a: subprocess.run(["git", "-C", str(tmp / "work"), *a], check=True, capture_output=True, text=True)
        subprocess.run(["git", "init", "-q", "--bare", "-b", "main", str(tmp / "origin.git")], check=True)
        subprocess.run(["git", "init", "-q", "-b", "main", str(tmp / "work")], check=True)
        (tmp / "work/Scripts").mkdir()
        (tmp / "work/Scripts/release.sh").write_text((SCRIPTS / "release.sh").read_text())
        (tmp / "work/Scripts/release-verify-candidate.py").write_text(self.STUB_VERIFIER)
        (tmp / "work/Scripts/release-qualify.sh").write_text(f'#!/bin/sh\ntouch "{tmp}/qualified"\nexit {qualifier_exit}\n')
        (tmp / "work/Package.resolved").write_text("{}")
        (tmp / "work/.gitignore").write_text(".release-hold\n")
        (tmp / "bin").mkdir()
        (tmp / "bin/gh").write_text(self.STUB_GH)
        (tmp / "bin/gh").chmod(0o755)
        git("config", "user.email", "t@example.com")
        git("config", "user.name", "t")
        git("remote", "add", "origin", str(tmp / "origin.git"))
        # release.sh insists origin is the exact GitHub URL; answer only that question with it.
        (tmp / "bin/git").write_text('#!/bin/sh\nif [ "$1" = remote ] && [ "$2" = get-url ]; then\n'
                                     '  echo https://github.com/MongLong0214/logic-pro-mcp.git; exit 0\nfi\n'
                                     f'exec {shutil.which("git")} "$@"\n')
        (tmp / "bin/git").chmod(0o755)
        git("add", "-A")
        git("commit", "-q", "-m", "x")
        git("push", "-q", "origin", "main")
        return tmp, git

    def release(self, tmp, **env):
        merged = {**os.environ, "PATH": f"{tmp / 'bin'}:{os.environ['PATH']}", "TMPDIR": str(tmp), **env}
        return subprocess.run(["bash", str(tmp / "work/Scripts/release.sh"), "v1.0.0", "123"], env=merged, capture_output=True, text=True)

    def tags(self, tmp):
        return subprocess.run(["git", "-C", str(tmp / "origin.git"), "tag", "--list"], capture_output=True, text=True).stdout.split()

    def test_valid_artifact_identity_without_a_qualification_run_does_not_tag(self):
        tmp, git = self.sandbox(qualifier_exit=1)
        # The inputs the removed seam read, with whatever identity a caller wants to claim:
        done = self.release(tmp, SKIP_QUALIFICATION="1", EXPECT_BINDING="whatever")
        self.assertNotEqual(done.returncode, 0)
        self.assertTrue((tmp / "qualified").exists(), "the qualifier ran in this invocation despite the skip request")
        self.assertEqual(self.tags(tmp), [])
        self.assertEqual(git("tag", "--list").stdout.split(), [])

    def test_a_passing_qualification_tags_in_the_same_invocation(self):
        tmp, git = self.sandbox(qualifier_exit=0)
        done = self.release(tmp)
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertEqual(self.tags(tmp), ["v1.0.0"])
        self.assertIn("Native-qualified:", git("for-each-ref", "--format=%(contents)", "refs/tags/v1.0.0").stdout)

    def test_a_hold_stops_after_qualification_and_before_the_tag(self):
        tmp, git = self.sandbox(qualifier_exit=0)
        done = self.release(tmp, RELEASE_HOLD="external review open")
        self.assertEqual(done.returncode, 3)
        self.assertIn("external review open", done.stderr)
        self.assertTrue((tmp / "qualified").exists())
        self.assertEqual(self.tags(tmp), [])
        (tmp / "work/.release-hold").write_text("review file\n")
        done = self.release(tmp)
        self.assertEqual((done.returncode, self.tags(tmp)), (3, []))

    def test_dry_run_prints_the_binding_and_never_tags(self):
        tmp, _ = self.sandbox(qualifier_exit=0)
        done = self.release(tmp, DRY_RUN="1")
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertIn("QUALIFIED_BINDING sha=", done.stdout)
        self.assertEqual(self.tags(tmp), [])


class World:
    """A stand-in for GitHub and git around `land`: one PR whose head and main can move."""

    def __init__(self, test, natives, ci_status="in_progress", ci_conclusion=None, update_ok=True, has_main=True, rerun_ok=True):
        self.head, self.main, self.merged_oid = "a" * 40, "x", None
        self.natives, self.native_calls, self.gh_calls = list(natives), [], []
        self.ci = {"id": 9, "status": ci_status, "conclusion": ci_conclusion, "created_at": "2026-01-01", "pull_requests": [{"number": 7}]}
        self.update_ok, self.rerun_ok = update_ok, rerun_ok
        self.on_native = None
        self.first_parent = None  # what the merge commit's first parent turns out to be (None: the qualified base)
        self.tree_of_merge = "tree"
        self.detail = None  # a callable returning the `run view` document, to change what the run looks like
        stack = contextlib.ExitStack()
        test.addCleanup(stack.close)
        for name, value in (("fetch", None), ("prepare_logic", None)):
            stack.enter_context(mock.patch.object(P, name, return_value=value))
        stack.enter_context(mock.patch.object(P, "branch_has_main", return_value=has_main))
        stack.enter_context(mock.patch.object(P, "merge_ref_for", return_value="m" * 40))
        stack.enter_context(mock.patch.object(P, "worktree", fake_worktree))
        stack.enter_context(mock.patch.object(P, "sleep", lambda s: None))
        stack.enter_context(mock.patch.object(P, "pr_view", self.pr_view))
        stack.enter_context(mock.patch.object(P, "newest_pr_run", lambda head: self.ci))
        stack.enter_context(mock.patch.object(P, "gh_json", self.gh_json))
        stack.enter_context(mock.patch.object(P, "gh", self.gh))
        stack.enter_context(mock.patch.object(P, "git", self.git))
        stack.enter_context(mock.patch.object(P, "run_native", self.run_native))

    def pr_view(self, pr):
        merged = self.merged_oid is not None
        return {"state": "MERGED" if merged else "OPEN", "headRefOid": self.head, "headRefName": "release/v1.3.0",
                "mergeCommit": {"oid": self.merged_oid} if merged else None,
                "statusCheckRollup": [{"name": "build", "conclusion": "SUCCESS"}]}

    def gh_json(self, args):
        if args[:2] == ["run", "view"]:
            if self.detail:
                return self.detail(self)
            return {"status": "in_progress", "conclusion": None, "jobs": [
                {"name": "release-build", "conclusion": "success"},
                {"name": "native-logic-e2e", "status": "in_progress", "conclusion": None,
                 "steps": [{"name": "Require successful exact-artifact native Logic qualification", "conclusion": None}]}]}
        if args[0] == "api":
            return {**self.ci, "status": "in_progress", "conclusion": None}
        raise AssertionError(args)

    def gh(self, args, check=True, stdin=None):
        self.gh_calls.append(" ".join(args))
        if args[:2] == ["pr", "update-branch"]:
            return cp(0 if self.update_ok else 1)
        if args[:2] == ["run", "rerun"]:
            return cp(0 if self.rerun_ok else 1)
        if args[:2] == ["pr", "merge"]:
            self.merged_oid = "e" * 40
            return cp(0)
        raise AssertionError(args)

    def git(self, args, cwd, check=True):
        joined = " ".join(args)
        if "^2" in joined:
            return cp(0, self.head + "\n")
        if "^{tree}" in joined:
            return cp(0, (self.tree_of_merge if "e" * 40 in joined else "tree") + "\n")
        if "^1" in joined and "e" * 40 in joined:
            return cp(0, (self.first_parent or self.main) + "\n")
        if "origin/main" in joined or "^1" in joined:
            return cp(0, self.main + "\n")
        return cp(0, "x\n")

    def run_native(self, ctx_, merged, run_id, trusted, candidate):
        self.native_calls.append(merged)
        if self.on_native:
            self.on_native(self)
        code, out = self.natives.pop(0)
        return code, out

    def merges(self):
        return [call for call in self.gh_calls if call.startswith("pr merge")]


class LandTests(unittest.TestCase):
    def test_attempt_five_reuses_only_a_verified_pass_before_logic_setup(self):
        import ci_native_proof as proof
        from test_ci_native_proof import IMAGE, at, fixture, successful, write
        for change in ("same", "merge", "digest", "image", "failure", "other run", "middle gap"):
            with self.subTest(change=change), tempfile.TemporaryDirectory() as tmp:
                world = World(self, [(0, "live")])
                world.ci.update(run_attempt=5, id=8 if change == "other run" else 7)
                data = fixture("m" * 40, world.head, world.main, "0" * 64)
                page = data["jobs"][0]
                capacity = [job.copy() for job in page["jobs"] if job["run_attempt"] == 1]
                successful(data)
                data["run"].update(run_attempt=5, run_started_at=at(50))
                page["jobs"] = [job for job in page["jobs"] if job["run_attempt"] == 1]
                for number, minute in ((2, 36), (3, 40), (4, 44)):
                    data[f"attempt-{number}"] = dict(data["attempt-1"], run_attempt=number, conclusion="failure",
                                                     run_started_at=at(minute), updated_at=at(minute + 3))
                    page["jobs"].extend(dict(job, run_attempt=number) for job in capacity)
                page["total_count"] = len(page["jobs"])
                if change == "middle gap":
                    data["attempt-3"]["conclusion"] = "cancelled"
                if change == "digest":
                    data["artifact"]["digest"] = "sha256:" + "1" * 64
                if change == "failure":
                    data["statuses"][0]["state"] = data["combined"]["statuses"][0]["state"] = "failure"
                if change == "merge":
                    P.merge_ref_for.return_value = "n" * 40
                write(Path(tmp), data)
                def qualify(ctx_, merge, rid, trusted, candidate, *, reuse_attempt=None):
                    if not reuse_attempt:
                        return world.run_native(ctx_, merge, rid, trusted, candidate)
                    self.assertEqual(reuse_attempt, 5)
                    try:
                        proof.check(Path(tmp), merge, rid, reuse_attempt,
                                    IMAGE if change != "image" else [*IMAGE[:-1], 99])
                    except ValueError as exc:
                        return 76, str(exc)
                    return 0, "reissued"
                with mock.patch.object(P, "run_native", qualify):
                    self.assertEqual(P.land(ctx(), 7)[0], "done")
                self.assertEqual(len(world.native_calls), int(change != "same"))
                self.assertEqual(P.prepare_logic.call_count, int(change != "same"))

    def test_land_stops_when_update_branch_fails(self):
        world = World(self, [], update_ok=False, has_main=False)
        with self.assertRaises(P.Stop) as caught:
            P.land(ctx(), 7)
        self.assertIn("update-branch-failed", caught.exception.detail)
        self.assertEqual((world.native_calls, world.merges()), ([], []))

    def test_ambiguous_native_publication_never_retries_over_a_possible_success(self):
        world = World(self, [(79, "HTTP Error 502: Bad Gateway"), (0, "overwrote the first status")])
        with self.assertRaises(P.Stop) as caught:
            P.land(ctx(), 7)
        self.assertIn("delivery uncertain", caught.exception.detail)
        self.assertEqual((len(world.native_calls), world.merges()), (1, []))

    def test_a_native_test_failure_is_never_retried(self):
        world = World(self, [(1, "✘ Test thing() recorded an issue\n✘ Test run with 3 tests failed after 2 seconds")])
        with self.assertRaises(P.Stop) as caught:
            P.land(ctx(), 7)
        self.assertIn("not retried", caught.exception.detail)
        self.assertEqual((len(world.native_calls), world.merges()), (1, []))

    def test_frontmost_mixed_with_a_failed_test_is_not_retried(self):
        world = World(self, [(1, "✘ Test x() failed\nlogic_not_frontmost"), (0, "ok")])
        with self.assertRaises(P.Stop):
            P.land(ctx(), 7)
        self.assertEqual(len(world.native_calls), 1)

    def test_an_environmental_failure_is_retried_once_then_lands(self):
        world = World(self, [(1, "stage: logic_not_frontmost"), (0, "ok")])
        status, detail = P.land(ctx(), 7)
        self.assertEqual((status, len(world.native_calls)), ("done", 2))
        self.assertEqual(world.merges(), [f"pr merge 7 -R {P.REPO} --merge --match-head-commit {'a' * 40}"])
        self.assertIn("merged as eeeeeeee", detail)

    def test_two_environmental_failures_stop_after_the_one_retry(self):
        world = World(self, [(1, "HTTP Error 502: Bad Gateway"), (1, "HTTP Error 502: Bad Gateway"), (0, "ok")])
        with self.assertRaises(P.Stop) as caught:
            P.land(ctx(), 7)
        self.assertEqual(len(world.native_calls), 2)
        self.assertIn("twice", caught.exception.detail)

    def test_a_push_during_qualification_restarts_and_merges_only_the_qualified_head(self):
        world = World(self, [(0, "ok"), (0, "ok")])

        def push(w):
            if len(w.native_calls) == 1:
                w.head = "b" * 40  # someone pushed while native ran on head a

        world.on_native = push
        status, _ = P.land(ctx(), 7)
        self.assertEqual(status, "done")
        self.assertEqual(len(world.native_calls), 2, "the new head was qualified again")
        self.assertEqual(world.merges(), [f"pr merge 7 -R {P.REPO} --merge --match-head-commit {'b' * 40}"])

    def test_main_moving_during_qualification_restarts_it(self):
        world = World(self, [(0, "ok"), (0, "ok")])
        world.on_native = lambda w: setattr(w, "main", "y") if len(w.native_calls) == 1 else None
        P.land(ctx(), 7)
        self.assertEqual(len(world.native_calls), 2)

    def test_restarts_are_bounded(self):
        world = World(self, [(0, "ok")] * 5)
        world.on_native = lambda w: setattr(w, "head", f"{len(w.native_calls):x}" * 40)
        with self.assertRaises(P.Stop) as caught:
            P.land(ctx(), 7)
        self.assertEqual((len(world.native_calls), world.merges()), (3, []))
        self.assertIn("three times", caught.exception.detail)

    def test_completed_retry_requires_read_only_verification_and_matching_tree(self):
        for code, tree in ((0, "tree"), (76, "tree"), (0, "other")):
            with self.subTest(code=code, tree=tree):
                world = World(self, [], ci_status="completed", ci_conclusion="success")
                world.ci["run_attempt"] = 5
                world.tree_of_merge = tree
                world.detail = lambda w: {"status": "completed", "conclusion": "success", "jobs": [
                    {"name": "native-logic-e2e", "status": "completed", "conclusion": "success"}]}
                with mock.patch.object(P, "run_native", return_value=(code, "")) as verify:
                    if code or tree != "tree":
                        with self.assertRaises(P.Stop) as caught:
                            P.land(ctx(), 7)
                        self.assertIn("receipt verification" if code else "merged-tree-differs", caught.exception.detail)
                    else:
                        self.assertEqual(P.land(ctx(), 7)[0], "done")
                    verify.assert_called_once()
                    self.assertEqual(verify.call_args.args[1:3], ("m" * 40, 9))
                    self.assertEqual(verify.call_args.kwargs, {"verify_attempt": 5})
                    P.prepare_logic.assert_not_called()
                    self.assertEqual(len(world.merges()), int(code == 0))

    def test_main_moving_in_the_merge_race_is_reported_not_called_done(self):
        world = World(self, [(0, "ok")])
        world.first_parent = "zzz"  # the merge commit landed on a base native never saw
        with self.assertRaises(P.Stop) as caught:
            P.land(ctx(), 7)
        self.assertIn("merged-on-unqualified-base", caught.exception.detail)

    def test_a_merge_commit_whose_tree_is_not_the_qualified_one_is_reported(self):
        world = World(self, [(0, "ok")])
        world.tree_of_merge = "other-tree"
        with self.assertRaises(P.Stop) as caught:
            P.land(ctx(), 7)
        self.assertIn("merged-tree-differs", caught.exception.detail)

    def test_a_run_that_finishes_during_the_wait_requires_verification(self):
        world = World(self, [])
        world.detail = lambda w: {"status": "completed", "conclusion": "success", "jobs": []}
        with mock.patch.object(P, "run_native", return_value=(0, "")) as verify:
            self.assertEqual(P.land(ctx(), 7)[0], "done")
            self.assertEqual(verify.call_args.kwargs, {"verify_attempt": 1})

    def test_completed_source_smoke_skips_native_verification(self):
        for native in ([], [{"name": "native-logic-e2e", "status": "completed", "conclusion": "skipped"}]):
            with self.subTest(native=native):
                world = World(self, [], ci_status="completed", ci_conclusion="success")
                world.detail = lambda w: {"status": "completed", "conclusion": "success", "jobs": native + [
                    {"name": "source-smoke", "status": "completed", "conclusion": "success"}]}
                with mock.patch.object(P, "run_native", return_value=(0, "")) as verify:
                    self.assertEqual(P.land(ctx(), 7)[0], "done")
                    verify.assert_not_called()

    def test_whole_job_exemption_requires_successful_smoke_verdict(self):
        skipped = {"name": "native-logic-e2e", "status": "completed", "conclusion": "skipped",
                   "steps": [{"name": "Require successful exact-artifact", "conclusion": "skipped"}]}
        for verdict in ({"name": "build", "conclusion": "success"},
                        {"name": "source-smoke", "conclusion": "skipped"}):
            for native in ([], [skipped]):
                detail = {"status": "completed", "conclusion": "success", "jobs": native + [verdict]}
                with self.subTest(detail=detail):
                    self.assertNotEqual(P.native_state(detail), "exempt")

    def test_a_run_exempt_from_native_by_affirmative_evidence_does_not_call_the_wrapper(self):
        world = World(self, [])
        world.detail = lambda w: {"status": "in_progress", "conclusion": None, "jobs": [
            {"name": "release-build", "conclusion": "success"},
            {"name": "native-logic-e2e", "status": "completed", "conclusion": "success", "steps": [
                {"name": "Require successful exact-artifact native Logic qualification", "conclusion": "skipped"}]}]}
        self.assertEqual(P.land(ctx(), 7)[0], "done")
        self.assertEqual(world.native_calls, [])

    def test_a_job_list_without_the_native_job_is_not_known_yet_never_exempt(self):
        world = World(self, [(0, "ok")])
        seen = {"n": 0}

        def detail(w):
            seen["n"] += 1
            jobs = [{"name": "release-build", "conclusion": "success"}]
            if seen["n"] >= 4:  # the native job appears later, and its step will run
                jobs.append({"name": "native-logic-e2e", "status": "in_progress", "conclusion": None, "steps": [
                    {"name": "Require successful exact-artifact native Logic qualification", "conclusion": None}]})
            return {"status": "in_progress", "conclusion": None, "jobs": jobs}

        world.detail = detail
        self.assertEqual(P.land(ctx(), 7)[0], "done")
        self.assertEqual(len(world.native_calls), 1, "native ran once the job showed the step is required")

    def test_a_completed_run_started_for_another_pr_is_not_reused(self):
        world = World(self, [], ci_status="completed", ci_conclusion="success")
        world.ci["pull_requests"] = [{"number": 99}]
        world.detail = lambda w: {"status": "completed", "conclusion": "success", "jobs": []}
        with self.assertRaises(P.Stop) as caught:
            P.land(ctx(), 7)
        self.assertIn("run-not-bound-to-pr", caught.exception.detail)
        self.assertEqual((world.native_calls, world.merges()), ([], []))

    def test_a_run_that_ends_failed_during_the_wait_is_not_qualified(self):
        world = World(self, [])
        world.detail = lambda w: {"status": "completed", "conclusion": "failure", "jobs": []}
        with self.assertRaises(P.Stop):
            P.land(ctx(), 7)
        self.assertEqual(world.native_calls, [])

    def test_only_the_ci_workflow_run_for_this_head_is_a_candidate_for_reuse(self):
        head = "a" * 40
        good = {"id": 2, "head_sha": head, "event": "pull_request", "path": ".github/workflows/ci.yml@refs/pull/7/merge", "created_at": "1"}
        other = {"id": 3, "head_sha": head, "event": "pull_request", "path": ".github/workflows/release.yml@refs/heads/x", "created_at": "2"}
        stale = {"id": 4, "head_sha": "b" * 40, "event": "pull_request", "path": ".github/workflows/ci.yml", "created_at": "3"}
        with Fake([{"match": "actions/runs?head_sha", "out": json.dumps({"workflow_runs": [other, stale, good]})}]):
            self.assertEqual(P.newest_pr_run(head)["id"], 2)

    def test_an_ended_run_is_rerun_with_failed_jobs_only(self):
        world = World(self, [(0, "ok")], ci_status="completed", ci_conclusion="failure")
        P.land(ctx(), 7)
        reruns = [call for call in world.gh_calls if "run rerun" in call]
        self.assertEqual(len(reruns), 1)
        self.assertIn("--failed", reruns[0])

    def test_a_refused_failed_only_rerun_never_falls_back_to_a_full_rerun(self):
        world = World(self, [], ci_status="completed", ci_conclusion="failure", rerun_ok=False)
        with self.assertRaises(P.Stop):
            P.land(ctx(), 7)
        reruns = [call for call in world.gh_calls if "run rerun" in call]
        self.assertEqual(len(reruns), 1)
        self.assertIn("--failed", reruns[0])

    def test_an_already_merged_pr_is_skipped_and_a_dry_run_changes_nothing(self):
        world = World(self, [])
        world.merged_oid = "f" * 40
        self.assertEqual(P.land(ctx(), 7)[0], "skipped")
        world.merged_oid = None
        self.assertEqual(P.land(ctx(dry=True), 7)[0], "skipped")
        self.assertEqual(world.gh_calls, [])

    def test_native_failure_classification(self):
        self.assertEqual(P.classify_native("... logic_not_frontmost ..."), "frontmost-app-not-logic")
        self.assertEqual(P.classify_native("urllib.error.HTTPError: HTTP Error 502: Bad Gateway"), "github-5xx")
        self.assertIsNone(P.classify_native("✘ Test x() failed\nHTTP Error 502: Bad Gateway"))
        self.assertIsNone(P.classify_native("✘ Test x() failed\nlogic_not_frontmost"))
        self.assertIsNone(P.classify_native("set_tempo restore mismatch"))


COPY = object()  # in a list of front documents: the copy the pipeline made last


class LogicTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.source = Path(temp.name, "Source.logicx")
        self.data = Path("Alternatives/000/ProjectData")
        (self.source / self.data).parent.mkdir(parents=True)
        (self.source / self.data).write_bytes(b"original")

    def prepare(self, fronts, *, first_focus_fails=False, **env):
        calls = []
        self.events = []
        elapsed = 0
        base = {"LPM_QUAL_FIXTURE": str(self.source), "LPM_FOCUS_BIN": "fixture-focus",
                "LPM_FIXTURE_DIR": str(self.source.parent / "copies")}
        observations = None if callable(fronts) else iter(fronts)

        def wait(seconds):
            nonlocal elapsed
            elapsed += seconds
            self.events.append(("wait", seconds))

        def observe():
            self.events.append(("front", elapsed))
            found = fronts(elapsed) if callable(fronts) else next(observations)
            return str(self.copy) if found is COPY else found

        def run(argv, **kw):
            calls.append([str(a) for a in argv])
            if argv[0] == "ditto":
                self.copy = Path(argv[2])
                shutil.copytree(argv[1], self.copy, dirs_exist_ok=True)
            if argv == [base["LPM_FOCUS_BIN"]]:
                self.events.append(("focus", elapsed))
                if first_focus_fails and calls.count(argv) == 1:
                    return cp(1)
            return cp(0)

        with mock.patch.dict(os.environ, {**base, **env}), mock.patch.object(P, "sleep", wait), \
                mock.patch.object(P, "front_document_path", side_effect=observe), \
                mock.patch.object(P, "run", side_effect=run):
            try:
                P.prepare_logic()
                error = None
            except P.Stop as stop:
                error = stop
        return calls, error, env.get("LPM_FIXTURE_DIR", base["LPM_FIXTURE_DIR"])

    def test_replaced_project_data_blocks_first_focus_and_retry(self):
        for swap_at in (15, 20):
            def front(now):
                if not now:
                    return None
                if now == swap_at:
                    shutil.rmtree(self.copy)
                    shutil.copytree(self.source, self.copy)
                    (self.copy / self.data).write_bytes(b"other project")
                return str(self.copy)

            with self.subTest(swap_at=swap_at):  # each in its own directory: the swapped-in project is not the pipeline's to remove
                calls, error, _ = self.prepare(front, first_focus_fails=True, LPM_FIXTURE_DIR=str(self.source.parent / f"copies-{swap_at}"))
                self.assertEqual(calls.count(["fixture-focus"]), 0 if swap_at == 15 else 1)
                self.assertIn("fixture-copy-changed", error.detail)

    def test_project_data_changed_inside_owned_directory_stops_focus(self):
        for stage, expected in (("opening", 0), ("retry", 1), ("after", 2)):
            def front(now):
                if not now:
                    return None
                if self.events.count(("focus", 15)) + self.events.count(("focus", 20)) == expected:
                    (self.copy / self.data).write_bytes(b"different project")
                return str(self.copy)

            with self.subTest(stage=stage):
                calls, error, _ = self.prepare(front, first_focus_fails=True,
                                               LPM_FIXTURE_DIR=str(self.source.parent / stage))
                self.assertIsNotNone(error)
                self.assertIn("fixture-copy-changed", error.detail)
                self.assertEqual(calls.count(["fixture-focus"]), expected)

    def test_chooser_is_closed_and_focus_waits_for_the_fixture_main_window(self):
        mains = iter([None, None])
        with mock.patch.object(P, "ax_main_document", side_effect=lambda: next(mains, self.copy.resolve())), \
                mock.patch.object(P, "close_chooser") as chooser:
            calls, error, _ = self.prepare(lambda now: str(self.copy) if now else None)
        self.assertIsNone(error)
        chooser.assert_called_once()
        self.assertEqual(calls.count(["fixture-focus"]), 1)
        self.assertEqual(self.events.count(("wait", 2)), 2)
        with mock.patch.object(P, "ax_main_document", return_value=None), mock.patch.object(P, "close_chooser"):
            calls, error, _ = self.prepare(lambda now: str(self.copy) if now else None,
                                           LPM_FIXTURE_DIR=str(self.source.parent / "never-main"))
        self.assertIn("fixture-not-main-window", error.detail)
        self.assertNotIn(["fixture-focus"], calls)

    def test_empty_document_list_gets_one_bounded_opening_grace_period(self):
        calls, error, _ = self.prepare(lambda now: str(self.copy) if now >= 18 else None)
        self.assertIsNone(error)
        self.assertEqual(calls.count(["fixture-focus"]), 1)
        self.assertEqual(self.events, [("front", 0), ("wait", 15), ("front", 15), ("wait", 5),
                                       ("front", 20), ("focus", 20), ("front", 20)])
        calls, error, _ = self.prepare([None, None, None])
        self.assertIn("fixture-not-front-document", error.detail)
        self.assertNotIn(["fixture-focus"], calls)

    def test_retry_checks_front_after_wait_and_after_success(self):
        def front(now):
            if not now:
                return None
            return "Other.logicx" if now >= 20 else str(self.copy)

        calls, error, _ = self.prepare(front, first_focus_fails=True)
        self.assertIn("fixture-not-front-document", error.detail)
        self.assertEqual(calls.count(["fixture-focus"]), 1)
        self.assertEqual(self.events, [("front", 0), ("wait", 15), ("front", 15), ("focus", 15),
                                       ("wait", 5), ("front", 20)])
        calls, error, _ = self.prepare(
            lambda now: None if not now else "Other.logicx" if ("focus", 20) in self.events else str(self.copy),
            first_focus_fails=True)
        self.assertEqual(calls.count(["fixture-focus"]), 2)
        self.assertEqual(self.events[-3:], [("front", 20), ("focus", 20), ("front", 20)])
        self.assertIn("fixture-not-front-document", error.detail)

    def test_an_unrelated_open_project_gets_no_close_or_discard_action(self):
        calls, error, _ = self.prepare(["/Users/x/Music/My Song.logicx"])
        self.assertIn("foreign-logic-document-open", error.detail)
        self.assertEqual(calls, [], "nothing was clicked, copied or opened")

    def test_a_document_that_cannot_be_identified_is_left_alone(self):
        calls = []
        done = [cp(1), cp(1)]
        with mock.patch.object(P, "run", side_effect=lambda argv, **kw: calls.append(argv) or done.pop(0)):
            with self.assertRaises(P.Stop) as caught:
                P.front_document_path()
        self.assertIn("foreign-logic-document-open", caught.exception.detail)
        self.assertFalse([c for c in calls if "click" in " ".join(map(str, c))])

    def test_the_recorded_copy_is_closed_by_document_reference_and_replaced(self):
        self.assertIsNone(self.prepare([None, COPY, COPY])[1])
        first = self.copy
        calls, error, _ = self.prepare([COPY, COPY, COPY])
        self.assertIsNone(error)
        closes = [c for c in calls if c[0] == "osascript"]
        self.assertEqual(len(closes), 1)
        self.assertIn(f'close (first document whose path is "{first}") saving no', closes[0][2])
        self.assertFalse([c for c in calls if "click" in " ".join(c)], "no menu or dialog-button clicking")
        self.assertFalse(first.exists())
        self.assertNotEqual(first, self.copy)
        calls, error, _ = self.prepare([None, "/Users/x/Other.logicx"])
        self.assertIn("fixture-not-front-document", error.detail)
        self.assertNotIn(["fixture-focus"], calls)

    def test_tracks_focus_retry_is_limited_to_the_reopened_fixture(self):
        calls, error, _ = self.prepare([None, COPY, COPY, COPY], first_focus_fails=True)
        self.assertIsNone(error)
        self.assertEqual([c[0] for c in calls], ["ditto", "open", "fixture-focus", "fixture-focus"])
        calls, error, _ = self.prepare([None, COPY, "Other.logicx"], first_focus_fails=True)
        self.assertEqual(calls.count(["fixture-focus"]), 1)
        self.assertIn("fixture-not-front-document", error.detail)
        calls, error, _ = self.prepare([None, COPY, "Other.logicx"])
        self.assertEqual(calls.count(["fixture-focus"]), 1)
        self.assertIn("fixture-not-front-document", error.detail)

    def test_an_unrecorded_project_in_the_fixture_directory_is_left_alone(self):
        other = self.source.parent / "copies" / "fx-release-pipeline-0.logicx"
        other.mkdir(parents=True)
        (other / "projectData").write_text("somebody's unsaved work")
        calls, error, _ = self.prepare([str(other)])
        self.assertIn("foreign-logic-document-open", error.detail)
        self.assertEqual(calls, [], "no close, no removal, no copy")
        self.assertIsNone(self.prepare([None, COPY, COPY])[1])
        self.assertNotEqual(self.copy, other)
        self.assertEqual((other / "projectData").read_text(), "somebody's unsaved work")

    def test_a_source_fixture_that_overlaps_the_copy_is_refused_before_anything_is_removed(self):
        self.assertIsNone(self.prepare([None, COPY, COPY])[1])
        own = self.copy
        (own / "projectData").write_text("the only copy")
        for source in (str(own), str(own.parent), str(own / "projectData")):
            calls = []
            with mock.patch.dict(os.environ, {"LPM_QUAL_FIXTURE": source, "LPM_FOCUS_BIN": "/bin/focus", "LPM_FIXTURE_DIR": str(own.parent)}), \
                    mock.patch.object(P, "front_document_path", return_value=str(own)), \
                    mock.patch.object(P, "run", side_effect=lambda argv, **kw: calls.append(argv) or cp(0)):
                with self.assertRaises(P.Stop) as caught:
                    P.prepare_logic()
            self.assertIn("fixture-overlaps-copy", caught.exception.detail)
            self.assertEqual(calls, [])
            self.assertEqual((own / "projectData").read_text(), "the only copy")

    def test_another_fx_document_in_the_fixture_directory_is_foreign(self):
        directory = tempfile.mkdtemp()
        calls, error, _ = self.prepare([str(Path(directory, "fx-private.logicx"))], LPM_FIXTURE_DIR=directory)
        self.assertIn("foreign-logic-document-open", error.detail)
        self.assertEqual(calls, [], "zero actions")

    def test_an_unreadable_ownership_record_stops_with_nothing_closed_or_removed(self):
        self.assertIsNone(self.prepare([None, COPY, COPY])[1])
        record = self.copy.parent / "fx-release-pipeline.json"
        for text in ("{", '{"path": "%s"}' % self.copy, "null", "[]", '{"path": 5, "identity": [], "token": ""}'):
            with self.subTest(record=text):
                record.write_text(text)
                calls, error, _ = self.prepare([COPY])
                self.assertIn("fixture-record-unreadable", error.detail)
                self.assertEqual(calls, [], "no close, no removal, no copy")
                self.assertTrue((self.copy / self.data).is_file())

    def test_a_close_logic_refuses_leaves_the_document_open_and_says_why(self):
        self.assertIsNone(self.prepare([None, COPY, COPY])[1])
        own = self.copy
        calls = []

        def fake_run(argv, **kw):
            calls.append([str(a) for a in argv])
            return cp(1, "", "execution error: Logic Pro got an error: Can't get document. (-1728)") if argv[0] == "osascript" else cp(0)

        with mock.patch.dict(os.environ, {"LPM_QUAL_FIXTURE": str(self.source), "LPM_FOCUS_BIN": "/bin/focus", "LPM_FIXTURE_DIR": str(own.parent)}), \
                mock.patch.object(P, "sleep", lambda s: None), mock.patch.object(P, "front_document_path", return_value=str(own)), \
                mock.patch.object(P, "run", side_effect=fake_run):
            with self.assertRaises(P.Stop) as caught:
                P.prepare_logic()
        self.assertIn("logic-close-unsupported", caught.exception.detail)
        self.assertIn("-1728", caught.exception.detail)
        self.assertEqual([c[0] for c in calls], ["osascript"], "no click fallback, no copy, no open")
        self.assertTrue((own / self.data).is_file(), "the copy is left where it is")


class FixtureOwnershipTests(unittest.TestCase):
    """The live lock and the copy's recorded identity, never its path or contents, decide what the stages
    may focus, close or remove. Logic is a fake whose front document follows `open` and close."""

    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.source = self.root / "Source.logicx"
        (self.source / "Alternatives/000").mkdir(parents=True)
        (self.source / "Alternatives/000/ProjectData").write_bytes(b"original")
        self.front, self.calls, self.after, self.focus = None, [], {}, []
        env = {"LPM_QUAL_FIXTURE": str(self.source), "LPM_FOCUS_BIN": "fixture-focus", "LPM_FIXTURE_DIR": str(self.root / "copies")}
        for patch in (mock.patch.dict(os.environ, env), mock.patch.object(P, "sleep", lambda s: None),
                      mock.patch.object(P, "front_document_path", side_effect=lambda: self.front),
                      mock.patch.object(P, "run", side_effect=self.logic), mock.patch.object(P, "worktree", fake_worktree)):
            patch.start()
            self.addCleanup(patch.stop)

    def logic(self, argv, **kw):
        argv = [str(a) for a in argv]
        self.calls.append(argv)
        if argv[0] == "ditto":
            shutil.copytree(argv[1], argv[2], dirs_exist_ok=True)
        elif argv[0] == "open":
            self.front = argv[-1]
        elif argv[0] == "osascript":
            self.front = None
        hook = self.after.pop(argv[0], None)
        if hook:
            hook()
        return self.focus.pop(0) if argv[0] == "fixture-focus" and self.focus else cp(0)

    def qualify(self, release=None):
        """stage_qualify_and_tag of a fresh process: a new context, the files on disk and nothing else."""
        sha = "b" * 40
        with mock.patch.object(P, "fetch"), mock.patch.object(P, "main_head", return_value=sha), \
                mock.patch.object(P, "remote_tag", side_effect=[None, (sha, sha)]), mock.patch.object(P, "sync_checkout"), \
                mock.patch.object(P, "candidate_run", return_value={"id": 42}), \
                mock.patch.object(P, "git", return_value=cp(0, f"Native-qualified: {sha}\nCandidate-run-id: 42\n")), \
                mock.patch.object(P, "release_sh", return_value=release or cp(0)):
            try:
                return P.stage_qualify_and_tag(ctx())
            except P.Stop as stop:
                return stop.status, stop.detail

    def native(self, answers, between):
        """native() whose first qualification ends with an environmental cause; `between` runs before the retry."""
        def run_native(*args):
            answer = answers.pop(0)
            if answers:
                between()
            return answer

        with mock.patch.object(P, "run_native", run_native):
            try:
                return P.native(ctx(), 7, "m" * 40) or ("done", "")
            except P.Stop as stop:
                return stop.status, stop.detail

    def test_a_copy_replaced_by_one_with_identical_project_data_gets_no_focus(self):
        def replace():
            copy = Path(self.front)
            shutil.rmtree(copy)
            shutil.copytree(self.source, copy)  # the same ProjectData bytes, another project's media
            (copy / "Media").mkdir()
            (copy / "Media" / "other.wav").write_bytes(b"another project's audio")

        for after, focus_calls in (("open", 0), ("fixture-focus", 1)):  # before the first focus, or before the retry
            with self.subTest(replaced_after=after):
                os.environ["LPM_FIXTURE_DIR"] = str(self.root / f"copies-{after}")
                self.calls, self.front, self.after, self.focus = [], None, {after: replace}, [cp(1)]
                status, detail = self.qualify()
                self.assertEqual(status, "failed", detail)
                self.assertIn("fixture-copy-changed", detail)
                self.assertEqual(self.calls.count(["fixture-focus"]), focus_calls)

    def test_a_second_runner_cannot_interleave_with_a_running_qualification(self):
        second = {}

        def second_runner():  # the first has seen an empty Logic and copied its fixture, and has not opened it
            mark = len(self.calls)
            second["outcome"] = self.qualify()
            second["calls"] = self.calls[mark:]

        self.after["ditto"] = second_runner
        self.assertEqual(self.qualify()[0], "done")
        self.assertEqual(second["calls"], [], "the second runner copied, opened, focused and closed nothing")
        self.assertEqual(second["outcome"][0], "failed")
        self.assertIn("logic-busy", second["outcome"][1])
        self.assertEqual(self.calls.count(["fixture-focus"]), 1)

    def test_native_refuses_a_busy_lock_before_preparing_logic(self):
        with P.driving_logic("another runner"):
            status, detail = self.native([(0, "")], None)
        self.assertEqual(status, "failed", detail)
        self.assertIn("logic-busy", detail)
        self.assertEqual(self.calls, [])

    def test_native_excludes_qualification_through_the_retry(self):
        def competing_qualification():
            mark = len(self.calls)
            status, detail = self.qualify()
            self.assertEqual(status, "failed", detail)
            self.assertIn("logic-busy", detail)
            self.assertEqual(self.calls[mark:], [])

        answers = [(1, "logic_not_frontmost"), (0, "")]
        with mock.patch.object(P, "driving_logic", wraps=P.driving_logic) as leases:
            status, detail = self.native(answers, competing_qualification)
        self.assertEqual(status, "done", detail)
        self.assertEqual(answers, [])
        self.assertEqual(leases.call_count, 2)  # one native lease and one refused qualification
        with P.driving_logic("after native"):
            pass

    def test_native_releases_the_lock_after_uncertain_delivery_without_retrying(self):
        answers = [(79, "HTTP Error 502: Bad Gateway"), (0, "would overwrite")]
        status, detail = self.native(answers, lambda: None)
        self.assertEqual(status, "failed", detail)
        self.assertIn("delivery uncertain", detail)
        self.assertEqual(answers, [(0, "would overwrite")])
        self.assertEqual(self.calls.count(["fixture-focus"]), 1)
        with P.driving_logic("after uncertain delivery"):
            pass

    def test_a_replacement_that_inherits_the_ownership_is_neither_closed_nor_removed(self):
        for still_open in (True, False):
            with self.subTest(still_open=still_open):
                os.environ["LPM_FIXTURE_DIR"] = str(self.root / f"copies-{still_open}")
                self.front, seen = None, {}

                def replace():
                    copy = Path(self.front)
                    foreign = copy.with_name("foreign.logicx")
                    shutil.copytree(copy, foreign)  # everything the copy carries, ownership included
                    (foreign / "unsaved.txt").write_text("somebody's work")
                    shutil.rmtree(copy)
                    foreign.rename(copy)
                    seen["copy"], seen["mark"] = copy, len(self.calls)
                    if not still_open:
                        self.front = None

                status, detail = self.native([(1, "logic_not_frontmost"), (0, "")], replace)
                self.assertEqual(status, "failed")
                self.assertIn("foreign-logic-document-open", detail)
                self.assertEqual(self.calls[seen["mark"]:], [], "no close, no removal, no copy, no focus")
                self.assertEqual((seen["copy"] / "unsaved.txt").read_text(), "somebody's work")

    def test_an_unset_live_lock_is_named_before_logic_is_touched(self):
        with mock.patch.dict(os.environ):
            del os.environ["LPM_LIVE_LOCK"]
            status, detail = self.qualify()
        self.assertEqual(status, "failed")
        self.assertIn("live-lock-unset: LPM_LIVE_LOCK is not set", detail)
        self.assertEqual(self.calls, [])

    def test_a_held_qualification_resumes_in_a_fresh_process(self):
        status, detail = self.qualify(cp(3, "", "HELD: review open"))
        self.assertEqual(status, "held", detail)
        held = Path(json.loads(P.fixture_record().read_text())["path"])
        self.assertIsNone(self.front, "the held run closes its own copy before releasing Logic")
        self.assertTrue(held.exists())
        mark = len(self.calls)
        status, detail = self.qualify()
        self.assertEqual(status, "done", detail)
        self.assertFalse(held.exists())
        self.assertIsNone(self.front, "the finished run closes its copy too")
        self.assertEqual(self.calls[mark:].count(["fixture-focus"]), 1)


FAKE_LOGIC_RUN = """#!/bin/bash
# logic-run.sh's lock protocol without Logic: mkdir LOGIC_LOCK, owner file, run, release.
L=$LOGIC_LOCK; label=$1; shift 2; [ "$1" = "--" ] && shift
echo "take $label" >> "$L.log"
until mkdir "$L" 2>/dev/null; do sleep 0.2; done
echo "$$ $label high" > "$L.owner"
trap 'rm -f "$L.owner"; rmdir "$L"; echo "release $label" >> "$L.log"' EXIT
"$@"
"""


def dry_lock_dir():
    base = Path.home() / ".hermes/cache/logic-cto/dry-lock"
    return Path(tempfile.mkdtemp(dir=base if base.is_dir() else None))


class ScoreHostTests(unittest.TestCase):
    """The score test runs on an empty Logic host: the fixture closes before it and reopens after."""

    def setUp(self):
        self.dir = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, self.dir, True)
        self.env = mock.patch.dict(os.environ, {"LPM_FIXTURE_DIR": str(self.dir), "LPM_FOCUS_BIN": shutil.which("true")})
        self.env.start()
        self.addCleanup(self.env.stop)
        self.copy = self.dir / "fx-release-pipeline-abc.logicx"
        self.copy.mkdir()
        (self.copy / P.FIXTURE_TOKEN).write_text("t", encoding="utf-8")
        made = os.lstat(self.copy)
        P.fixture_record().write_text(json.dumps({"path": str(self.copy), "identity": [made.st_dev, made.st_ino], "token": "t"}))
        self.open_docs, self.calls = [str(self.copy)], []

    def fake_run(self, argv, cwd=None, check=True, env=None, stdin=None):
        argv = [str(a) for a in argv]
        self.calls.append(argv)
        out, code = "", 0
        if argv[0] == "osascript":
            script = argv[2]
            if "count of documents" in script:
                out = str(len(self.open_docs))
            elif "path of front document" in script:
                out, code = (self.open_docs[-1], 0) if self.open_docs else ("", 1)
            elif "close" in script:
                self.open_docs.clear()
        elif argv[:3] == ["open", "-a", "Logic Pro"]:
            self.open_docs.append(argv[3])
        return subprocess.CompletedProcess(argv, code, out, "")

    def patched(self):
        stack = contextlib.ExitStack()
        stack.enter_context(mock.patch.object(P, "run", side_effect=self.fake_run))
        stack.enter_context(mock.patch.object(P, "sleep"))
        return stack

    def test_start_closes_fixture_unsaved_and_requires_empty_host(self):
        with self.patched():
            self.assertEqual(P.score_start()[0], "done")
        self.assertEqual(self.open_docs, [])
        self.assertTrue(any("saving no" in c[-1] for c in self.calls if c[0] == "osascript"))

    def test_start_refuses_a_foreign_document(self):
        self.open_docs.append("/elsewhere/Other.logicx")
        with self.patched(), self.assertRaises(P.Stop):
            P.score_start()
        self.assertFalse(any("close" in c[-1] for c in self.calls if c[0] == "osascript"))

    def test_restore_reopens_same_copy_and_focuses(self):
        self.open_docs.clear()
        with self.patched():
            self.assertEqual(P.score_restore()[0], "done")
        self.assertEqual(self.open_docs, [str(self.copy.resolve())])
        self.assertIn([shutil.which("true")], self.calls)

    def test_restore_refuses_when_the_score_test_left_a_document(self):
        self.open_docs = ["/tmp/Untitled.logicx"]
        with self.patched(), self.assertRaises(P.Stop):
            P.score_restore()

    def run_shim(self, *args, start_ok=True):
        log = self.dir / "log"
        fake = self.dir / "fake"
        fake.mkdir(exist_ok=True)
        (fake / "swift").write_text(f'#!/bin/bash\necho "swift $*" >> {log}\n')
        (fake / "py").write_text(f'#!/bin/bash\necho "py $2" >> {log}\n[ "$2" != score-start ] || exit {0 if start_ok else 1}\n')
        for f in ("swift", "py"):
            (fake / f).chmod(0o755)
        env = {**os.environ, "LPM_REAL_SWIFT": str(fake / "swift"), "LPM_PIPELINE_PYTHON": str(fake / "py"),
               "LPM_PIPELINE_SCRIPT": "x", "LOGIC_PRO_MCP_RUN_LIVE_QA": "1"}
        done = subprocess.run(["bash", str(SCRIPTS / "release-native-swift"), *args], env=env, capture_output=True, text=True)
        return done.returncode, log.read_text().splitlines() if log.exists() else []

    SCORE = r"^(?:LogicProMCPTests\.ScoreReopenTests/(?:compareReopenedRenders\(\)))(?:/|$)"

    def test_shim_wraps_only_the_score_selector(self):
        argv = ["test", "--no-parallel", "--xunit-output", "r.xml", "--filter", self.SCORE]
        code, log = self.run_shim(*argv)
        self.assertEqual((code, log), (0, ["py score-start", "swift " + " ".join(argv), "py score-restore"]))
        code, log2 = self.run_shim("test", "--no-parallel", "--xunit-output", "r.xml", "--filter", "^Other/x$")
        self.assertEqual(log2[len(log):], ["swift test --no-parallel --xunit-output r.xml --filter ^Other/x$"])

    def test_shim_does_not_run_the_score_test_on_a_busy_host(self):
        code, log = self.run_shim("test", "--no-parallel", "--xunit-output", "r.xml", "--filter", self.SCORE, start_ok=False)
        self.assertEqual((code, log), (76, ["py score-start"]))


class ChooserTests(unittest.TestCase):
    """A leftover project chooser is closed by its own button, and only when it has no document."""

    def test_close_chooser_clicks_only_a_documentless_chooser(self):
        seen = []
        with mock.patch.object(P, "run", side_effect=lambda argv, **kw: seen.append(argv) or subprocess.CompletedProcess(argv, 0, "", "")):
            REAL_CLOSE_CHOOSER()
        script = seen[0][2]
        self.assertIn('every window whose name is "프로젝트 선택"', script)
        self.assertIn('if d is missing value then click (first button of w whose subrole is "AXCloseButton")', script)
        self.assertNotIn("close (", script)

    def test_ax_main_document_reads_the_file_url(self):
        out = "file:///tmp/fx%20a.logicx/\n"
        with mock.patch.object(P, "run", return_value=subprocess.CompletedProcess([], 0, out, "")):
            self.assertEqual(REAL_AX_MAIN_DOCUMENT(), Path("/tmp/fx a.logicx").resolve())
        with mock.patch.object(P, "run", return_value=subprocess.CompletedProcess([], 0, "missing value\n", "")):
            self.assertIsNone(REAL_AX_MAIN_DOCUMENT())


class AxTrustTests(unittest.TestCase):
    """Without Accessibility the live entry points refuse before touching Logic."""

    def test_untrusted_refuses_before_logic_is_touched(self):
        with mock.patch.object(P, "ax_trusted", return_value=False), mock.patch.object(P, "run") as run, \
                mock.patch.dict(os.environ, {"LPM_QUAL_FIXTURE": "/x.logicx", "LPM_FOCUS_BIN": "/f"}):
            for call in (P.prepare_logic, lambda: P.run_native(None, "a" * 40, 1, "/t", "/c")):
                with self.assertRaises(P.Stop) as stop:
                    call()
                self.assertEqual(stop.exception.detail, "ax-untrusted: launch from logic-aqua")
            run.assert_not_called()

    def test_trusted_passes_and_reuse_needs_no_probe(self):
        with mock.patch.object(P, "ax_trusted", return_value=True):
            P.require_ax_trusted()
        with mock.patch.object(P, "ax_trusted", return_value=False) as probe, \
                mock.patch.object(P, "gh", return_value=subprocess.CompletedProcess([], 0, "t\n", "")), \
                mock.patch.object(P, "run", return_value=subprocess.CompletedProcess([], 0, "", "")), \
                tempfile.TemporaryDirectory() as work:
            ctx = mock.Mock(work=Path(work))
            P.run_native(ctx, "a" * 40, 1, "/t", "/c", reuse_attempt=1)
            probe.assert_not_called()


class LaneLockTests(unittest.TestCase):
    """The shared lane lock is held around the native qualification only, and never taken twice."""

    setUp, logic, native = FixtureOwnershipTests.setUp, FixtureOwnershipTests.logic, FixtureOwnershipTests.native

    def lane(self):
        scratch = dry_lock_dir()
        self.addCleanup(shutil.rmtree, scratch, True)
        fake = scratch / "logic-run.sh"
        fake.write_text(FAKE_LOGIC_RUN)
        fake.chmod(0o755)
        lock = scratch / "logic.lock"
        patch = mock.patch.dict(os.environ, {"LPM_LOGIC_RUN": str(fake), "LOGIC_LOCK": str(lock), "LPM_LOGIC_LOCK": str(lock)})
        patch.start()
        self.addCleanup(patch.stop)
        os.environ.pop("LPM_LOGIC_RUN_HELD", None)
        return lock

    def test_the_lane_is_held_only_during_native_and_released_after(self):
        lock, seen = self.lane(), []
        with mock.patch.object(P, "run_native", lambda *a, **k: seen.append(
                (lock.is_dir(), (lock.parent / "logic.lock.owner").read_text().split()[1])) or (0, "")):
            self.assertFalse(lock.exists())
            self.assertIsNone(P.native(ctx(), 7, "m" * 40))
        self.assertEqual(seen, [(True, "rel-native-7")])
        self.assertFalse(lock.exists(), "released after the native call")
        self.assertEqual(Path(str(lock) + ".log").read_text().split("\n")[:2], ["take rel-native-7", "release rel-native-7"])
        self.assertIn(["fixture-focus"], self.calls, "fixture prepared inside the lane without waiting on it")
        self.assertNotIn("LPM_LOGIC_RUN_HELD", os.environ)

    def test_the_lane_is_released_when_native_fails(self):
        lock = self.lane()
        with mock.patch.object(P, "run_native", lambda *a, **k: (1, "assertion failed")):
            with self.assertRaises(P.Stop):
                P.native(ctx(), 8, "m" * 40)
        self.assertFalse(lock.exists())

    def test_the_lane_is_not_taken_again_inside_a_holder(self):
        lock, seen = self.lane(), []
        os.environ["LPM_LOGIC_RUN_HELD"] = "1"
        self.addCleanup(os.environ.pop, "LPM_LOGIC_RUN_HELD", None)
        with mock.patch.object(P, "run_native", lambda *a, **k: seen.append(lock.exists()) or (0, "")):
            P.native(ctx(), 9, "m" * 40)
        self.assertEqual(seen, [False])
        self.assertFalse(Path(str(lock) + ".log").exists(), "logic-run never invoked")

    def test_without_lpm_logic_run_native_runs_as_before(self):
        lock = self.lane()
        del os.environ["LPM_LOGIC_RUN"]
        with mock.patch.object(P, "run_native", lambda *a, **k: (0, "")):
            P.native(ctx(), 10, "m" * 40)
        self.assertFalse(Path(str(lock) + ".log").exists())


class SiteCloneTests(unittest.TestCase):
    def clone_with(self, body, timeout=10):
        with tempfile.TemporaryDirectory() as tmp:
            fake = Path(tmp) / "gh"
            fake.write_text("#!/bin/bash\necho try >> " + str(Path(tmp) / "tries") + "\n" + body)
            fake.chmod(0o755)
            with mock.patch.object(P, "GH", str(fake)), mock.patch.object(P, "SITE_CLONE_TIMEOUT", timeout):
                try:
                    P.clone_site(Path(tmp) / "site")
                    outcome = None
                except P.Stop as stop:
                    outcome = stop
            return outcome, (Path(tmp) / "tries").read_text().count("try")

    def test_a_hanging_clone_times_out_and_is_retried_once(self):
        stop, tries = self.clone_with("sleep 60\n", timeout=3)
        self.assertEqual(tries, 2)
        self.assertEqual(stop.status, "failed")
        self.assertIn("site-clone-failed", stop.detail)
        self.assertIn("timed out after 3s", stop.detail)

    def test_a_fast_failing_clone_is_retried_once_then_reported(self):
        stop, tries = self.clone_with("echo 'ssh: connect refused' >&2; exit 128\n")
        self.assertEqual(tries, 2)
        self.assertIn("exit 128: ssh: connect refused", stop.detail)

    def test_a_clone_that_succeeds_on_retry_is_used(self):
        stop, tries = self.clone_with('[ "$(wc -l < "$(dirname "$0")/tries")" -ge 2 ] && exit 0; exit 1\n')
        self.assertIsNone(stop)
        self.assertEqual(tries, 2)


class ResumeTests(unittest.TestCase):
    def repos(self):
        tmp = Path(tempfile.mkdtemp())
        git = lambda cwd, *a: subprocess.run(["git", "-C", str(cwd), *a], check=True, capture_output=True, text=True).stdout
        subprocess.run(["git", "init", "-q", "--bare", "-b", "main", str(tmp / "o.git")], check=True)
        for name in ("a", "b"):
            subprocess.run(["git", "clone", "-q", str(tmp / "o.git"), str(tmp / name)], check=True, capture_output=True)
            git(tmp / name, "config", "user.email", "t@e.com")
            git(tmp / name, "config", "user.name", "t")
            git(tmp / name, "checkout", "-q", "-B", "main")
        (tmp / "a/f").write_text("1")
        git(tmp / "a", "add", "-A")
        git(tmp / "a", "commit", "-q", "-m", "1")
        git(tmp / "a", "push", "-q", "origin", "main")
        git(tmp / "b", "pull", "-q", "origin", "main")
        return tmp, git

    def test_after_land_advances_main_the_checkout_fast_forwards_to_it(self):
        tmp, git = self.repos()
        (tmp / "a/f").write_text("2")
        git(tmp / "a", "commit", "-q", "-am", "landed")
        git(tmp / "a", "push", "-q", "origin", "main")
        git(tmp / "b", "fetch", "-q", "origin")
        self.assertNotEqual(git(tmp / "b", "rev-parse", "HEAD"), git(tmp / "b", "rev-parse", "origin/main"))
        P.sync_checkout(ctx(root=tmp / "b"))
        self.assertEqual(git(tmp / "b", "rev-parse", "HEAD"), git(tmp / "b", "rev-parse", "origin/main"))

    def test_the_same_command_right_after_land_fast_forwards_and_passes_preflight(self):
        tmp, git = self.repos()
        (tmp / "a/f").write_text("landed")
        git(tmp / "a", "commit", "-q", "-am", "landed")
        git(tmp / "a", "push", "-q", "origin", "main")
        c = ctx(root=tmp / "b")
        with mock.patch.object(P, "latest_stable", return_value="v1.2.0"), \
                mock.patch.object(P, "gh", return_value=cp(0)):
            status, detail = P.stage_preflight(c)
        self.assertEqual(status, "done", detail)
        self.assertEqual(git(tmp / "b", "rev-parse", "HEAD"), git(tmp / "b", "rev-parse", "origin/main"))

    def test_preflight_does_not_move_a_dirty_or_diverged_checkout(self):
        tmp, git = self.repos()
        (tmp / "a/f").write_text("landed")
        git(tmp / "a", "commit", "-q", "-am", "landed")
        git(tmp / "a", "push", "-q", "origin", "main")
        (tmp / "b/f").write_text("local edit")
        with mock.patch.object(P, "latest_stable", return_value="v1.2.0"), mock.patch.object(P, "gh", return_value=cp(0)):
            with self.assertRaises(P.Stop):
                P.stage_preflight(ctx(root=tmp / "b"))
        self.assertEqual(git(tmp / "b", "show", "HEAD:f"), "1")

    def test_a_dirty_checkout_is_not_moved(self):
        tmp, git = self.repos()
        (tmp / "b/f").write_text("local edit")
        with self.assertRaises(P.Stop) as caught:
            P.sync_checkout(ctx(root=tmp / "b"))
        self.assertIn("not clean", caught.exception.detail)

    def recover(self, changed, complete):
        edited, bodies, created = [], [], []

        def gh_call(args, check=True, stdin=None):
            created.append(args)
            return cp(0, "https://github.com/x/y/pull/9\n")

        def git_call(args, cwd, check=True):
            if args[0] == "ls-remote":
                return cp(0, "refs/heads/release/v1.3.0-metadata\n")
            if args[0] == "diff":
                return cp(0, "\n".join(changed) + "\n")
            return cp(0, "branch file text")

        with mock.patch.object(P, "pr_for_branch", return_value=None), mock.patch.object(P, "git", git_call), mock.patch.object(P, "gh", gh_call), \
                mock.patch.object(P, "land", return_value=("done", "#9 merged")) as land:
            try:
                result = P.pr_stage(ctx(), "metadata", "release/v1.3.0-metadata", "t", lambda wt: edited.append(wt) or [],
                                    lambda wt: [], lambda c: bodies.append(c) or "body", ("README.md", "server.json"), complete)
            except P.Stop as stop:
                result = stop
        return result, edited, bodies, created, land

    def test_a_pushed_branch_that_is_this_stages_output_gets_its_pr_without_a_second_edit(self):
        result, edited, bodies, created, land = self.recover(["README.md"], lambda read: read("README.md") == "branch file text")
        self.assertEqual((result[0], edited, bodies), ("done", [], [["README.md"]]))
        land.assert_called_once_with(mock.ANY, 9)

    def test_a_pushed_branch_with_an_unexpected_source_file_is_refused_before_any_pr(self):
        result, edited, bodies, created, land = self.recover(["Sources/LogicProMCP/Server/ServerConfig.swift"], lambda read: True)
        self.assertIsInstance(result, P.Stop)
        self.assertIn("branch-has-unexpected-paths", result.detail)
        self.assertEqual((created, land.call_count), ([], 0))

    def test_a_pushed_branch_that_fails_the_stages_own_predicate_is_refused(self):
        result, _, _, created, land = self.recover(["README.md"], lambda read: False)
        self.assertIsInstance(result, P.Stop)
        self.assertIn("does-not-contain", result.detail)
        self.assertEqual((created, land.call_count), ([], 0))

    def test_a_merged_pr_whose_output_is_missing_is_not_reported_done(self):
        with mock.patch.object(P, "pr_for_branch", return_value={"number": 9, "state": "MERGED"}):
            with self.assertRaises(P.Stop) as caught:
                P.pr_stage(ctx(), "docs", "b", "t", lambda wt: [], lambda wt: [], lambda c: "", (), lambda read: True)
        self.assertIn("main does not carry", caught.exception.detail)

    def test_metadata_that_lands_stale_is_not_reported_done_and_docs_for_another_version_neither(self):
        c = ctx()
        stale = {"Formula/logic-pro-mcp.rb": self.FORMULA_OLD, "server.json": "{}", "README.md": "x"}
        with mock.patch.object(P, "fetch"), mock.patch.object(P, "main_file", side_effect=lambda ctx_, path: stale.get(path, "")), \
                mock.patch.object(P, "verify_release", return_value="a" * 64), mock.patch.object(P, "remote_tag", return_value=("t", "s")), \
                mock.patch.object(P, "pr_stage", return_value=("done", "#9 merged")):
            with self.assertRaises(P.Stop) as caught:
                P.stage_metadata(c)
        self.assertIn("do not name the requested version", caught.exception.detail)

    FORMULA_OLD = 'class X\n  version "1.2.0"\n  on_macos do\n    sha256 "' + "a" * 64 + '"\n  end\nend\n'

    def test_a_site_commit_pushed_but_not_deployed_is_deployed_on_the_rerun(self):
        c = ctx("v1.2.0")
        clone = c.work / "site"
        (clone / "app/content").mkdir(parents=True)
        (clone / "app/content/product-facts.ts").write_text("import './release-facts.json'")
        commands = []

        def git_call(args, cwd, check=True):
            commands.append(args[0])
            return cp(0, "")  # status --porcelain: nothing to commit, the facts were committed and pushed already

        shown = iter([False, True])
        with mock.patch.object(P, "site_shows", side_effect=lambda v: next(shown)), mock.patch.object(P, "main_file", return_value=CHANGELOG), \
                mock.patch.object(P, "git", git_call), mock.patch.object(P, "poll", lambda what, probe, **kw: probe()), \
                mock.patch.object(P, "run", side_effect=lambda argv, **kw: commands.append(argv[0]) or cp(0)):
            status, detail = P.stage_site(c)
        self.assertEqual(status, "done", detail)
        self.assertNotIn("commit", commands)
        self.assertIn("vercel", commands)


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
                mock.patch.object(P, "candidate_reusable", return_value=True), \
                mock.patch.object(P, "main_head", return_value="s" * 40), mock.patch.object(P, "remote_tag", return_value=None), \
                mock.patch.object(P, "main_file", return_value='static let serverVersion = "1.3.0"'):
            self.assertEqual(P.stage_candidate(ctx())[0], "skipped")

    def test_a_successful_run_with_an_unusable_artifact_is_not_reused(self):
        sha = "s" * 40
        runs = {"workflow_runs": [{"id": 3, "head_sha": sha, "created_at": "2026-01-01T00:00:00Z", "status": "completed", "conclusion": "success"}]}
        with Fake([{"match": "workflows/release.yml/runs", "out": json.dumps(runs)}]), \
                mock.patch.object(P, "candidate_reusable", return_value=False):
            self.assertIsNone(P.candidate_run(ctx(), sha))
        with Fake([{"match": "workflows/release.yml/runs", "out": json.dumps(runs)}]), mock.patch.object(P, "fetch"), \
                mock.patch.object(P, "candidate_reusable", return_value=False), \
                mock.patch.object(P, "main_head", return_value=sha), mock.patch.object(P, "remote_tag", return_value=None), \
                mock.patch.object(P, "main_file", return_value='static let serverVersion = "1.3.0"'):
            status, detail = P.stage_candidate(ctx(dry=True))
        self.assertIn("would dispatch", detail)

    def test_a_run_is_reused_only_for_this_version_and_this_sha(self):
        sha, seen = "s" * 40, []

        def fake_gh(args, check=True, stdin=None):
            seen.append(args)
            return cp(0, "{}")

        def run_for(version, head):
            return {"id": 3, "run_attempt": 1, "head_sha": head, "display_title": f"Release {version}"}

        with mock.patch.object(P, "gh", fake_gh), mock.patch.object(P, "run", lambda argv, **kw: cp(0)):
            self.assertFalse(P.candidate_reusable(ctx("v1.3.1"), run_for("v1.3.0", sha), sha), "another version")
            self.assertFalse(P.candidate_reusable(ctx(), run_for("v1.3.0", "t" * 40), sha), "another sha")
            self.assertFalse(P.candidate_reusable(ctx(), {"id": 3, "head_sha": sha, "display_title": "Release"}, sha))
            self.assertEqual(seen, [], "a mismatched run is rejected before the verifier")
            self.assertTrue(P.candidate_reusable(ctx(), run_for("v1.3.0", sha), sha))

    def test_the_candidate_verifier_decides_reuse(self):
        calls = []

        def fake_gh(args, check=True, stdin=None):
            calls.append(args)
            return cp(0, "{}")

        def fake_run(argv, **kw):
            calls.append(argv)
            return cp(1 if "release-verify-candidate.py" in str(argv[1]) else 0)

        with mock.patch.object(P, "gh", fake_gh), mock.patch.object(P, "run", fake_run):
            self.assertFalse(P.candidate_reusable(ctx(), {"id": 3, "run_attempt": 1, "head_sha": "s" * 40,
                                                          "display_title": "Release v1.3.0"}, "s" * 40))
        verifier = [c for c in calls if "release-verify-candidate.py" in str(c[1])][0]
        self.assertEqual(verifier[2], "run")
        self.assertIn("--source-sha", verifier)

    def test_tag_runs_are_those_of_this_tag_name_and_commit(self):
        runs = {"workflow_runs": [{"id": 1, "head_branch": "v1.2.0", "head_sha": "s", "created_at": "1"},
                                  {"id": 2, "head_branch": "v9.9.9", "head_sha": "s", "created_at": "2"}]}
        with Fake([{"match": "release.yml/runs", "out": json.dumps(runs)}]):
            self.assertEqual([r["id"] for r in P.tag_runs(ctx("v1.2.0"), ("t", "s"))], [1])

    def test_candidate_dry_run_dispatches_nothing(self):
        with Fake([{"match": "workflows/release.yml/runs", "out": json.dumps({"workflow_runs": []})}]) as fake, mock.patch.object(P, "fetch"), \
                mock.patch.object(P, "main_head", return_value="s" * 40), mock.patch.object(P, "remote_tag", return_value=None), \
                mock.patch.object(P, "main_file", return_value='static let serverVersion = "1.3.0"'):
            status, detail = P.stage_candidate(ctx(dry=True))
            self.assertEqual(status, "skipped")
            self.assertIn("would dispatch", detail)
            self.assertFalse([c for c in fake.calls() if "workflow run" in c])

    def test_a_failed_dispatch_is_retried_at_most_twice(self):
        sha, dispatched = "s" * 40, []

        def dispatch(workflow, head, inputs):
            dispatched.append(workflow)
            return {"id": len(dispatched), "status": "completed", "conclusion": "failure", "run_attempt": 1}

        with mock.patch.object(P, "fetch"), mock.patch.object(P, "main_head", return_value=sha), \
                mock.patch.object(P, "remote_tag", return_value=None), mock.patch.object(P, "candidate_run", return_value=None), \
                mock.patch.object(P, "main_file", return_value='static let serverVersion = "1.3.0"'), mock.patch.object(P, "sync_checkout"), \
                mock.patch.object(P, "dispatch_and_wait", dispatch):
            with self.assertRaises(P.Stop) as caught:
                P.stage_candidate(ctx())
        self.assertEqual(len(dispatched), 3, "one dispatch and two retries")
        self.assertIn("3 times", caught.exception.detail)

    def runs_payload(self, *runs):
        return mock.patch.object(P, "gh_json", return_value={"workflow_runs": list(runs)})

    def test_a_dispatch_is_matched_to_its_own_run_among_concurrent_ones(self):
        sha = "s" * 40
        run = lambda i, **kw: {"id": i, "head_sha": sha, "event": "workflow_dispatch", "created_at": "2026-01-01T00:10:00Z", **kw}
        with self.runs_payload(run(5), run(4, head_sha="o" * 40), run(2, created_at="2026-01-01T00:00:00Z")):
            self.assertEqual(P.new_run("publish-mcp.yml", sha, 3, "2026-01-01T00:09:00Z")["id"], 5)
        with self.runs_payload(run(2)):
            self.assertIsNone(P.new_run("publish-mcp.yml", sha, 3, "2026-01-01T00:09:00Z"), "older than the id seen before dispatching")
        with self.runs_payload(run(5), run(6)):
            with self.assertRaises(P.Stop) as caught:
                P.new_run("publish-mcp.yml", sha, 3, "2026-01-01T00:09:00Z")
        self.assertIn("ambiguous-dispatch", caught.exception.detail)

    def test_a_second_matching_run_appearing_during_the_wait_is_ambiguous_not_adopted(self):
        sha = "s" * 40
        run = lambda i: {"id": i, "head_sha": sha, "event": "workflow_dispatch", "created_at": "2999-01-01T00:00:00Z", "status": "completed", "conclusion": "success"}
        polls = {"n": 0}

        def gh_json(args):
            endpoint = args[1]
            if "/actions/runs/" in endpoint:
                return {**run(5), "status": "in_progress"} if polls["n"] < 2 else run(5)
            if "event=workflow_dispatch" in endpoint:
                polls["n"] += 1
                return {"workflow_runs": [run(5)] if polls["n"] < 2 else [run(5), run(6)]}
            return {"workflow_runs": [{"id": 3}]}

        with mock.patch.object(P, "gh_json", gh_json), mock.patch.object(P, "gh", return_value=cp(0)), mock.patch.object(P, "sleep", lambda s: None):
            with self.assertRaises(P.Stop) as caught:
                P.dispatch_and_wait("publish-mcp.yml", sha, {"expected_sha": sha})
        self.assertIn("ambiguous-dispatch", caught.exception.detail)

    def test_the_registry_stage_does_not_adopt_another_runs_failure(self):
        sha = "s" * 40
        seen = {}

        def dispatch(workflow, head, inputs):
            seen.update(workflow=workflow, inputs=inputs)
            return {"id": 8, "status": "completed", "conclusion": "success"}

        with mock.patch.object(P, "registry_lists", side_effect=[False, True]), mock.patch.object(P, "fetch"), \
                mock.patch.object(P, "main_head", return_value=sha), mock.patch.object(P, "main_file", return_value='version "1.3.0"'), \
                mock.patch.object(P, "dispatch_and_wait", dispatch), mock.patch.object(P, "poll", lambda what, probe, **kw: probe()):
            self.assertEqual(P.stage_registry(ctx())[0], "done")
        self.assertEqual((seen["workflow"], seen["inputs"]), ("publish-mcp.yml", {"expected_sha": sha, "expected_version": "v1.3.0"}))

    def test_qualify_and_tag_is_done_when_the_tag_is_on_origin(self):
        with mock.patch.object(P, "fetch"), mock.patch.object(P, "main_head", return_value="s" * 40), \
                mock.patch.object(P, "remote_tag", return_value=("t" * 40, "s" * 40)):
            self.assertEqual(P.stage_qualify_and_tag(ctx())[0], "skipped")

    FORMULA = ('class X\n  version "1.3.0"\n  on_macos do\n'
               '    url "https://github.com/MongLong0214/logic-pro-mcp/releases/download/v#{version}/LogicProMCP-macOS-universal.tar.gz"\n'
               '    sha256 "' + "a" * 64 + '"\n  end\nend\n')
    README_OK = ("published_stable-v1.3.0-blue\n`v1.3.0` is the current published stable. The Formula\n"
                 "https://raw.githubusercontent.com/x/y/v1.3.0/Scripts/install.sh\nhttps://raw.githubusercontent.com/x/y/v1.3.0/Scripts/install.sh\n"
                 "names the published registry release (`v1.3.0`)\n")
    SERVER = {"version": "1.3.0", "_meta": {"io.modelcontextprotocol.registry/publisher-provided": {
        "distribution": {"release": "https://github.com/MongLong0214/logic-pro-mcp/releases/tag/v1.3.0"}}},
        "packages": [{"registryType": "mcpb",
                      "identifier": "https://github.com/MongLong0214/logic-pro-mcp/releases/download/v1.3.0/LogicProMCP.mcpb",
                      "fileSha256": "b" * 64, "transport": {"type": "stdio"}}]}

    def test_metadata_is_done_only_with_version_checksum_release_and_readme(self):
        readme = self.README_OK
        c = ctx()
        with mock.patch.object(P, "verify_release", return_value="a" * 64):
            self.assertTrue(complete(c, self.FORMULA, self.SERVER, readme))
        with mock.patch.object(P, "verify_release", return_value="b" * 64):
            self.assertFalse(complete(c, self.FORMULA, self.SERVER, readme), "stale checksum")
        with mock.patch.object(P, "verify_release", side_effect=P.Stop("failed", "no release")):
            self.assertFalse(complete(c, self.FORMULA, self.SERVER, readme), "the release it names is absent")
        stale = json.loads(json.dumps(self.SERVER))
        stale["_meta"]["io.modelcontextprotocol.registry/publisher-provided"]["distribution"]["release"] = "https://x/tag/v1.2.0"
        with mock.patch.object(P, "verify_release", return_value="a" * 64):
            self.assertFalse(complete(c, self.FORMULA, stale, readme), "stale distribution record")
            self.assertFalse(complete(c, self.FORMULA, self.SERVER, "published_stable-v1.2.0-blue\n`v1.2.0` is the current published stable."), "README wording")
            self.assertFalse(complete(c, self.FORMULA.replace("MongLong0214/logic-pro-mcp", "someone/else"), self.SERVER, readme), "wrong Formula URL")
            self.assertFalse(complete(c, self.FORMULA, self.SERVER, readme.replace("/v1.3.0/Scripts", "/v1.2.0/Scripts", 1)), "stale installer link")

    def test_a_stale_or_missing_published_version_pin_is_not_metadata_done(self):
        c = ctx()
        with mock.patch.object(P, "verify_release", return_value="a" * 64):
            self.assertTrue(complete(c, self.FORMULA, self.SERVER, self.README_OK))
            for bad, why in (('    #expect(publishedVersion == "1.2.0")\n', "stale"), ("", "missing"),
                             ('    // #expect(publishedVersion == "1.3.0")\n', "commented out")):
                self.assertFalse(complete(c, self.FORMULA, self.SERVER, self.README_OK, bad), why)
        # stage_metadata with the Formula, server.json and README already at the target but a stale pin runs the edit instead of skipping
        files = {"Formula/logic-pro-mcp.rb": self.FORMULA, "server.json": json.dumps(self.SERVER), "README.md": self.README_OK,
                 P.VERSION_TEST: '    #expect(publishedVersion == "1.2.0")\n'}
        with mock.patch.object(P, "fetch"), mock.patch.object(P, "main_file", side_effect=lambda ctx_, path: files.get(path, "")), \
                mock.patch.object(P, "verify_release", return_value="a" * 64), mock.patch.object(P, "remote_tag", return_value=("t", "s")), \
                mock.patch.object(P, "pr_stage", return_value=("pending-sentinel", "edit ran")) as stage:
            self.assertEqual(P.stage_metadata(c), ("pending-sentinel", "edit ran"))
            stage.assert_called_once()

    def test_metadata_needs_the_release_bundle_in_packages(self):
        c = ctx()
        with mock.patch.object(P, "verify_release", return_value="a" * 64):
            self.assertTrue(complete(c, self.FORMULA, self.SERVER, self.README_OK))
            for why, change in (("no packages", lambda d: d.pop("packages")),
                                ("other release", lambda d: d["packages"][0].update(identifier=d["packages"][0]["identifier"].replace("v1.3.0", "v1.2.0"))),
                                ("stale sha", lambda d: d["packages"][0].update(fileSha256="c" * 64))):
                doc = json.loads(json.dumps(self.SERVER))
                change(doc)
                self.assertFalse(complete(c, self.FORMULA, doc, self.README_OK), why)

    def test_metadata_needs_the_canonical_release_url_and_the_published_sentence(self):
        readme = self.README_OK
        c = ctx()
        with mock.patch.object(P, "verify_release", return_value="a" * 64):
            self.assertTrue(complete(c, self.FORMULA, self.SERVER, readme))
            foreign = json.loads(json.dumps(self.SERVER))
            foreign["_meta"]["io.modelcontextprotocol.registry/publisher-provided"]["distribution"]["release"] = \
                "https://github.com/someone/else/releases/tag/v1.3.0"
            self.assertFalse(complete(c, self.FORMULA, foreign, readme), "foreign repository URL")
            self.assertFalse(complete(c, self.FORMULA, self.SERVER, "published_stable-v1.3.0-blue"), "badge only")

    def test_registry_and_site_read_their_own_state(self):
        with mock.patch.object(P, "registry_lists", return_value=True):
            self.assertEqual(P.stage_registry(ctx())[0], "skipped")
        with mock.patch.object(P, "site_shows", return_value=True):
            self.assertEqual(P.stage_site(ctx())[0], "skipped")

    def test_docs_is_done_only_when_the_readme_block_and_the_roadmap_agree_with_github(self):
        readme = N.apply("x\n<!-- release-notes:begin 1.1.0 -->\n<!-- release-notes:end -->\n", CHANGELOG, "1.2.0")
        roadmap = "| #5 | does x |\n"
        state = {"v": "OPEN"}
        files = {"README.md": readme, "docs/roadmap/README.md": roadmap}
        with mock.patch.object(P, "fetch"), mock.patch.object(P, "issue_state", side_effect=lambda n: state["v"]), \
                mock.patch.object(P, "main_file", side_effect=lambda c, p: files.get(p, CHANGELOG)):
            self.assertEqual(P.stage_docs(ctx("v1.2.0"))[0], "skipped")
            state["v"] = "CLOSED"
            landed = {"README.md": readme, "docs/roadmap/README.md": "| #5 (closed) | does x |\n"}

            def land_pr(*args, **kwargs):
                files.update(landed)  # the PR merged: main now carries the complete output
                return ("done", "opened")

            with mock.patch.object(P, "pr_stage", side_effect=land_pr) as opened:
                self.assertEqual(P.stage_docs(ctx("v1.2.0"))[0], "done")
            opened.assert_called_once()

    def test_a_docs_pr_that_lands_without_the_whole_output_is_not_done(self):
        readme = N.apply("x\n<!-- release-notes:begin 1.1.0 -->\n<!-- release-notes:end -->\n", CHANGELOG, "1.2.0")
        stale_main = {"README.md": readme, "docs/roadmap/README.md": "| #5 | does x |\n"}
        with mock.patch.object(P, "fetch"), mock.patch.object(P, "issue_state", return_value="CLOSED"), \
                mock.patch.object(P, "main_file", side_effect=lambda c, p: stale_main.get(p, CHANGELOG)), \
                mock.patch.object(P, "pr_stage", return_value=("done", "#9 merged")):
            with self.assertRaises(P.Stop) as caught:
                P.stage_docs(ctx("v1.2.0"))
        self.assertIn("still incomplete", caught.exception.detail)

    def test_a_docs_pr_that_lands_a_block_for_another_version_is_not_done(self):
        other = N.apply("x\n<!-- release-notes:begin 1.1.0 -->\n<!-- release-notes:end -->\n", CHANGELOG, "1.1.0")
        files = {"README.md": other, "docs/roadmap/README.md": "| #5 | does x |\n"}
        with mock.patch.object(P, "fetch"), mock.patch.object(P, "issue_state", return_value="OPEN"), \
                mock.patch.object(P, "main_file", side_effect=lambda c, p: files.get(p, CHANGELOG)), \
                mock.patch.object(P, "pr_stage", return_value=("done", "#9 merged")):
            with self.assertRaises(P.Stop) as caught:
                P.stage_docs(ctx("v1.2.0"))
        self.assertIn("still incomplete", caught.exception.detail)

    def test_the_site_is_judged_by_its_published_release_line(self):
        page = lambda line, body="": f"# Logic Pro MCP\n{body}\n{line}\nLicense: MIT\n"
        cases = [(page("Published release: [v1.2.0](https://x)", "history mentions 1.3.0 and v1.3.0"), False),
                 (page("Published release: [v1.3.0-rc.1](https://x)"), False),
                 (page("Published release: [v1.3.0](https://x)"), True)]
        for text, expected in cases:
            with mock.patch.object(P, "http_get", return_value=text):
                self.assertEqual(P.site_shows("1.3.0"), expected, text)

    def sums_file(self, text):
        path = Path(tempfile.mkdtemp()) / "SHA256SUMS.txt"
        path.write_text(text)
        return path

    BUNDLE = __import__("hashlib").sha256(b"bundle").hexdigest()

    def manifest(self, universal, arm="1" * 64, binary="2" * 64, bundle=BUNDLE):
        return f"{universal}  {P.ASSET}\n{arm}  LogicProMCP-macOS-arm64.tar.gz\n{binary}  LogicProMCP\n{bundle}  {P.MCPB}\n"

    def test_checksum_manifest_follows_the_candidate_verifiers_rules(self):
        self.assertEqual(P.parse_sums(self.sums_file(self.manifest("a" * 64)))[P.ASSET], "a" * 64)
        for bad in (self.manifest("a" * 64) + f"{'b' * 64}  {P.ASSET}\n",                       # repeated name
                    self.manifest("a" * 64).replace(f"  {P.ASSET}", f" *{P.ASSET}"),             # binary-mode form
                    f"{'a' * 64}  {P.ASSET}\n{'c' * 64}  *{P.ASSET}\n" + self.manifest("a" * 64).split("\n", 1)[1],
                    f"{'a' * 64}  {P.ASSET}\n", "not a row\n"):
            with self.assertRaises(P.Stop, msg=bad):
                P.parse_sums(self.sums_file(bad))

    def verify_with(self, sums_text, archive=b"bytes", assets=None):
        release = {"draft": False, "prerelease": False, "assets": [{"name": n} for n in assets or (
            "LogicProMCP", P.ASSET, "LogicProMCP-macOS-arm64.tar.gz", P.MCPB, "RELEASE-METADATA.json", "SHA256SUMS.txt")]}

        def fake_gh(args, check=True, stdin=None):
            directory = Path(args[args.index("--dir") + 1])
            (directory / P.ASSET).write_bytes(archive)
            (directory / P.MCPB).write_bytes(b"bundle")
            (directory / "SHA256SUMS.txt").write_text(sums_text)
            return cp(0)

        with mock.patch.object(P, "release_of", return_value=release), mock.patch.object(P, "latest_stable", return_value="v1.3.0"), \
                mock.patch.object(P, "gh", fake_gh):
            return P.verify_release(ctx())

    def test_release_verification_reads_the_manifest_strictly(self):
        digest = __import__("hashlib").sha256(b"bytes").hexdigest()
        self.assertEqual(self.verify_with(self.manifest(digest)), digest)
        with self.assertRaises(P.Stop):  # a starred twin of the same file, the downloaded bytes match the plain row
            self.verify_with(self.manifest(digest) + f"{'0' * 64}  *{P.ASSET}\n")
        with self.assertRaises(P.Stop) as missing:
            self.verify_with(self.manifest(digest), assets=("LogicProMCP", P.ASSET))
        self.assertIn("lacks assets", missing.exception.detail)
        with self.assertRaises(P.Stop):
            self.verify_with(self.manifest("0" * 64))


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



class LandPrWaitTests(unittest.TestCase):
    """land-pr on a pull request whose CI is already the full run must not wait for that run to end:
    its native job waits for the status `land` posts."""

    def run_land_pr(self, jobs, status="in_progress"):
        detail = {"id": 7, "status": status, "jobs": jobs}
        calls = []
        with mock.patch.object(P, "pr_view", return_value={"state": "OPEN", "headRefOid": "a" * 40}), \
             mock.patch.object(P, "gh", side_effect=lambda args, **k: calls.append(args) or ""), \
             mock.patch.object(P, "newest_pr_run", return_value={"id": 7}), \
             mock.patch.object(P, "run_detail", return_value=detail), \
             mock.patch.object(P, "sleep"), \
             mock.patch.object(P, "land", return_value=("landed", "ok")) as land:
            P.land_pr(1869)
        return calls, land

    def test_full_run_in_progress_lands_without_waiting(self):
        calls, land = self.run_land_pr([
            {"name": "build", "status": "queued", "conclusion": None},
            {"name": "native-logic-e2e", "status": "in_progress", "conclusion": None}])
        land.assert_called_once()
        self.assertFalse(any(args[:2] == ["run", "rerun"] for args in calls))

    def test_rerun_attempt_without_source_smoke_lands_without_waiting(self):
        calls, land = self.run_land_pr([
            {"name": "test-build", "status": "completed", "conclusion": "success"},
            {"name": "native-logic-e2e", "status": "in_progress", "conclusion": None}])
        land.assert_called_once()
        self.assertFalse(any(args[:2] == ["run", "rerun"] for args in calls))

    def test_finished_smoke_run_is_rerun(self):
        calls, land = self.run_land_pr([
            {"name": "source-smoke", "status": "completed", "conclusion": "success"}], status="completed")
        land.assert_called_once()
        self.assertTrue(any(args[:2] == ["run", "rerun"] for args in calls))

    def test_smoke_rerun_by_someone_else_mid_wait_does_not_deadlock(self):
        smoke_running = {"id": 7, "status": "in_progress", "jobs": [
            {"name": "linux-listing", "status": "completed", "conclusion": "success"},
            {"name": "source-smoke", "status": "completed", "conclusion": "success"},
            {"name": "release-build", "status": "in_progress", "conclusion": None}]}
        rerun_full = {"id": 7, "status": "in_progress", "jobs": [
            {"name": "build", "status": "queued", "conclusion": None},
            {"name": "native-logic-e2e", "status": "in_progress", "conclusion": None}]}
        calls = []
        with mock.patch.object(P, "pr_view", return_value={"state": "OPEN", "headRefOid": "a" * 40}), \
             mock.patch.object(P, "gh", side_effect=lambda args, **k: calls.append(args) or ""), \
             mock.patch.object(P, "newest_pr_run", return_value={"id": 7}), \
             mock.patch.object(P, "run_detail", side_effect=[smoke_running, rerun_full]), \
             mock.patch.object(P, "sleep"), \
             mock.patch.object(P, "land", return_value=("landed", "ok")) as land:
            P.land_pr(1869)
        land.assert_called_once()
        self.assertFalse(any(args[:2] == ["run", "rerun"] for args in calls))

    def test_full_attempt_completed_between_waits_is_not_rerun(self):
        calls, land = self.run_land_pr([
            {"name": "build", "status": "completed", "conclusion": "success"},
            {"name": "source-smoke", "status": "completed", "conclusion": "success"},
            {"name": "native-logic-e2e", "status": "completed", "conclusion": "success"}], status="completed")
        land.assert_called_once()
        self.assertFalse(any(args[:2] == ["run", "rerun"] for args in calls))

class RunnerTests(unittest.TestCase):
    def run_main(self, dry):
        seen = []
        def stage(name, outcome):
            def call(ctx):
                seen.append(name)
                return outcome
            return call
        funcs = {"preflight": stage("preflight", ("failed", "checkout is not on main")),
                 "cut": stage("cut", ("failed", "unreleased-empty")),
                 "land": stage("land", ("skipped", "dry-run: no PR"))}
        with mock.patch.dict(P.FUNCS, funcs), open(os.devnull, "w") as quiet, contextlib.redirect_stdout(quiet):
            code = P.main(["release_pipeline.py", "v9.9.9", "--from", "preflight", "--until", "land"] + (["--dry-run"] if dry else []))
        return code, seen

    def test_real_run_stops_at_the_first_failed_stage(self):
        self.assertEqual(self.run_main(dry=False), (1, ["preflight"]))

    def test_dry_run_reports_every_stage_and_still_fails(self):
        self.assertEqual(self.run_main(dry=True), (1, ["preflight", "cut", "land"]))


if __name__ == "__main__":
    unittest.main()
