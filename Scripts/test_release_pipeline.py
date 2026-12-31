#!/usr/bin/env python3
"""Cases for Scripts/release_pipeline.py, Scripts/release_notes.py and Scripts/check-readme-release-notes.py.

`gh` is stubbed through the LPM_GH_BIN seam (a script that answers from a JSON route table and logs
every call), `git` is real, and the Logic-facing steps (`prepare_logic`, `run_native`) are replaced:
no test here drives Logic Pro, GitHub or the network.
"""
import contextlib
import hashlib
import importlib.util
import io
import json
import os
import re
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
# So is the reservation that a server holds while it uses Logic: a real one made these tests red, and they refused a real one.
P.script_module("observations/live_lock.py").exclusive.logic_path = lambda: os.environ["LPM_LIVE_LOCK"] + ".logic"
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

VERIFICATION = """Verified on: Logic Pro 13.0
Not verified: Logic Pro 12.x"""
CHANGELOG = f"""# Changelog

---

## [Unreleased]

{VERIFICATION}

- A new thing (#1). It does more.
  Continued line.
- **Bold title (#2).** And the body.

---

## [1.2.0] — 2026-01-02

{VERIFICATION}

Intro prose.

- Older thing.

---

## [1.1.0] — 2025-12-01

- Oldest.
"""


def candidate_file(c, path):
    if path == P.SERVER_CONFIG:
        return f'static let serverVersion = "{c.ver}"'
    return {"CHANGELOG.md": P.changelog_cut(CHANGELOG, c.ver, c.date)}[path]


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


class QualificationSummaryAttachTests(unittest.TestCase):
    def test_a_release_without_the_summary_of_its_qualification_is_refused(self):
        with self.assertRaises(P.Stop) as caught:
            P.attach_qualification_summary(P.Ctx("v9.9.9", False, root=Path(tempfile.mkdtemp())))
        self.assertIn("no qualification summary", caught.exception.detail)

    def test_attachment_refuses_replacement_and_never_clobbers(self):
        with tempfile.TemporaryDirectory() as root:
            c = ctx(root=Path(root))
            path = c.root / ".build/qualification-summary/v1.3.0.json"
            path.parent.mkdir(parents=True)
            path.write_bytes(b"replacement")
            data = json.dumps(dict(schema=2, source_commit="a"*40, binary_sha256=hashlib.sha256(b"binary").hexdigest(),
                                   logic_version="13", not_qualified_platform="Logic Pro 13",
                                   tests_passed={"release": ["live"], "debug": ["fault"], "host-tests": ["host"]},
                                   gate={"tracks.mute": "exercised"}, recipes=None, not_qualified=[],
                                   exercised=["tracks.mute"])).encode()
            verifier = P.script_module("release-verify-candidate.py")
            binding = dict(summary_sha256=hashlib.sha256(data).hexdigest(), source_sha="a"*40)
            uploaded = []

            def fake_gh(args):
                if args[1] == "download":
                    (Path(args[args.index("--dir") + 1]) / "LogicProMCP").write_bytes(b"binary")
                else:
                    self.assertNotIn("--clobber", args)
                    uploaded.append(Path(args[-1]).read_bytes())

            assets = []
            tag = ("b"*40, "a"*40)
            with mock.patch.object(P, "gh", fake_gh), mock.patch.object(P, "git", return_value=cp()), \
                    mock.patch.object(P, "release_of", return_value={"assets": assets}), \
                    mock.patch.object(verifier, "parse_tag", return_value=binding):
                with self.assertRaises(P.Stop):
                    P.attach_qualification_summary(c, tag)
                self.assertFalse(uploaded)
                path.write_bytes(data)
                P.attach_qualification_summary(c, tag)
                assets.append({"name": verifier.SUMMARY})
                P.attach_qualification_summary(c, tag)
                self.assertEqual(uploaded, [data])

    def test_published_check_downloads_again_without_gh_or_a_local_summary(self):
        tag = ("a" * 40, "b" * 40)
        calls = []

        def fake_run(args):
            calls.append(args)
            if args[0] == "curl":
                path = Path(args[args.index("-o") + 1])
                self.assertFalse(path.exists())
                self.assertTrue(args[-1].endswith("/v1.3.0/" + path.name))
                path.write_bytes(b"public")
            else:
                self.assertIn("public", args)
                self.assertIn(tag[0], args)
                directory = Path(args[args.index("--directory") + 1])
                self.assertEqual((directory / "QUALIFICATION-SUMMARY.json").read_bytes(), b"public")
                raise P.Stop("failed", "replacement")

        with mock.patch.object(P, "remote_tag", return_value=tag), mock.patch.object(P, "git", return_value=cp(0)), \
                mock.patch.object(P, "run", fake_run), self.assertRaises(P.Stop) as caught:
            P.verify_public_qualification(ctx(), tag)
        self.assertEqual(caught.exception.detail, "replacement")
        self.assertEqual(len(calls), 8)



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
        self.assertTrue(dated.startswith(f"\n\n{VERIFICATION}\n\n- A new thing"))
        self.assertNotIn(VERIFICATION, unreleased)
        self.assertIn("- A new thing (#1). It does more.\n  Continued line.", dated)
        self.assertIn("- **Bold title (#2).** And the body.", dated)
        self.assertIn("\n---\n\n## [1.3.0]", out)
        self.assertNotIn("\n\n\n", out)

    def test_cut_requires_each_verification_line_in_unreleased(self):
        for line in VERIFICATION.splitlines():
            with self.subTest(line=line), self.assertRaisesRegex(P.Stop, line.split(":")[0]):
                P.changelog_cut(CHANGELOG.replace(line, "", 1), "1.3.0", "2026-02-03")

    def test_cutting_twice_refuses_because_only_the_placeholder_is_left(self):
        once = P.changelog_cut(CHANGELOG, "1.3.0", "2026-02-03")
        with self.assertRaises(P.Stop):
            P.changelog_cut(once, "1.4.0", "2026-03-03")

    def test_real_cut_matches_corrected_3230_diff(self):
        # Independent oracle: every changed line from #2014, including the relative
        # counterexamples. Hold the date fixed and supply our own unreleased notes.
        base, corrected = "ee68446e5", "716294699"
        def git(*args):
            return subprocess.check_output(["git", "-C", str(REPO), *args], text=True)

        for revision in (base, corrected):
            if subprocess.run(["git", "-C", str(REPO), "cat-file", "-e", revision], capture_output=True).returncode:
                self.skipTest(f"release snapshot {revision} unavailable in this clone")
        paths = git("grep", "-lIF", "3.22.1", base).splitlines()
        originals = {item.split(":", 1)[1]: git("show", item) for item in paths}
        originals["Sources/LogicProMCP/Resources/ResourceProvider.swift"] = git(
            "show", base + ":Sources/LogicProMCP/Resources/ResourceProvider.swift")
        originals["Tests/LogicProMCPTests/ResourceProviderTests.swift"] = git(
            "show", base + ":Tests/LogicProMCPTests/ResourceProviderTests.swift")
        originals["CHANGELOG.md"] = CHANGELOG
        expected = {}
        for path in git("diff", "--name-only", base, corrected).splitlines():
            if path != "CHANGELOG.md":
                out = git("show", f"{corrected}:{path}").replace("2026-12-26T00:00:00Z", "2026-12-22T00:00:00Z")
                if out != originals[path]:
                    expected[path] = out
        # Since 3.25.0 the version stands a second time in this file, as the text that the doctor finds in the executable.
        for tree, version in ((originals, "3.22.1"), (expected, "3.23.0")):
            tree[P.SERVER_CONFIG] = tree[P.SERVER_CONFIG].replace(
                'VERSION=\\(serverVersion)"', f'VERSION={version}"')
        with tempfile.TemporaryDirectory() as tmp:
            self.write_tree(tmp, originals)
            c = ctx("v3.23.0")
            c.date = "2026-12-22"
            changed = P.apply_cut(tmp, c, "3.22.1", c.date)
            self.assertEqual(set(changed), set(expected) | {"CHANGELOG.md"})
            for path, text in originals.items():
                if path != "CHANGELOG.md":
                    self.assertEqual(Path(tmp, path).read_text(), expected.get(path, text), path)

    def test_current_tree_changes_only_declared_version_lines(self):
        # Keep this inventory independent of DECLARATIONS. Compare whole lines
        # by their leading text so unrelated edits above them don't shift the test.
        expected = {
            "README.md": ["| Server version |", "`v"],
            "Scripts/build_mcpb.py": ["python3 Scripts/build_mcpb.py"],
            "Scripts/install.sh": ["VERSION="],
            "Sources/LogicProMCP/Server/ServerConfig.swift": ["static let serverVersion", "static let versionMarker"],
            "Sources/LogicProMCPListing/Listing.swift": ['"version":'],
            "Tests/LogicProMCPTests/LogicProServerTransportTests.swift": [
                "#expect(snapshot.startupBanner", "#expect(banner", "#expect(snapshot.startupBanner"],
            "Tests/LogicProMCPTests/VersionConsistencyTests.swift": [
                "formulaVersion:", "formulaVersion:", "registryVersion:", *['("'] * 7, "#expect(sourceCandidateVersion"],
            "docs/SETUP.md": ["Minimal install", "curl -fsSL", "# inspect install.sh"],
            "manifest.json": ['"version":', '"download_url":'],
        }
        old = P.server_version((REPO / P.SERVER_CONFIG).read_text())
        changelog = (REPO / "CHANGELOG.md").read_text()
        date = P.previous_release_date(changelog, old)
        c = ctx("v" + P.bump_versions(old)["minor"])
        c.date = date
        paths = P.git(["grep", "-lIF", old, "--", "."], REPO).stdout.splitlines()
        paths += ["Sources/LogicProMCP/Resources/ResourceProvider.swift", "Tests/LogicProMCPTests/ResourceProviderTests.swift"]
        # Include the generated listing even when it still names the preceding release.
        files = {path: (REPO / path).read_text() for path in set(paths).union(expected)}
        history = changelog[changelog.index(f"## [{old}]"):]
        files["CHANGELOG.md"] = CHANGELOG.split("## [1.2.0]")[0] + history
        with tempfile.TemporaryDirectory() as tmp:
            self.write_tree(tmp, files)
            changed = P.apply_cut(tmp, c, old, date)
            self.assertEqual(set(changed), set(expected) | {"CHANGELOG.md"})
            self.assertTrue(Path(tmp, "CHANGELOG.md").read_bytes().endswith(history.encode()))
            # A new declaration outside the table would otherwise leave the diff unchanged.
            declaration = re.compile(r'(?i)(?:^\s*(?:\w+\s+)*"?\w*version"?\s*[:=]|--version |/releases/download/v)')
            for path in files:
                if path in ("README.md", "CHANGELOG.md", "server.json") or path.startswith(("Formula/", "docs/observations/")):
                    continue
                for line in Path(tmp, path).read_text().splitlines():
                    if old in line and "publishedVersion ==" not in line and not line.strip().startswith(("//", "# ")):
                        self.assertIsNone(declaration.search(line), f"Review possible unlisted declaration in {path}: {line}")
            for path, prefixes in expected.items():
                before = files[path].splitlines()
                after = Path(tmp, path).read_text().splitlines()
                self.assertEqual(len(before), len(after), path)
                edits = [(a.strip(), b) for a, b in zip(before, after) if a != b]
                if path == "Sources/LogicProMCPListing/Listing.swift":
                    stamps = [line.strip() for line in after if line.strip().startswith('"lastModified":')]
                    self.assertTrue(stamps)
                    self.assertEqual(set(stamps), {f'"lastModified": "{date}T00:00:00Z",'})
                    edits = [(a, b) for a, b in edits if not a.startswith('"lastModified":')]
                self.assertEqual(len(edits), len(prefixes), path)
                for (a, b), prefix in zip(edits, prefixes):
                    self.assertTrue(a.startswith(prefix), (path, a))
                    self.assertIn(c.ver, b)

    def test_cut_refuses_a_prior_listing_with_mismatched_stamps(self):
        files = self.small_tree("1.2.0", "2026-01-02")
        files[P.LISTING] = files[P.LISTING].replace('"version": "1.2.0"', '"version": "1.1.0"')
        with tempfile.TemporaryDirectory() as tmp:
            self.write_tree(tmp, files)
            with self.assertRaisesRegex(P.Stop, "lastModified"):
                P.apply_cut(tmp, ctx(), "1.2.0", "2026-01-02")

    def test_a_duplicated_server_version_row_is_refused(self):
        row = self.PUBLISHED_ROW + self.PUBLISHED_PARAGRAPH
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

    def test_readme_cut_needs_both_pins(self):
        text = self.PUBLISHED_ROW + self.PUBLISHED_PARAGRAPH
        out = P.readme_cut(text, "1.2.0", "1.3.0")
        self.assertIn("| Server version | 1.3.0 (", out)
        self.assertIn("The source is at 1.3.0,", out)
        with self.assertRaises(P.Stop):
            P.readme_cut("nothing here", "1.2.0", "1.3.0")

    @staticmethod
    def write_tree(tmp, files):
        for name, text in files.items():
            path = Path(tmp, name)
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_bytes(text.encode())
        subprocess.run(["git", "-C", tmp, "init", "-q"], check=True)
        subprocess.run(["git", "-C", tmp, "-c", "core.autocrlf=false", "-c", "core.safecrlf=false", "add", "-A"], check=True)

    def small_tree(self, version, date):
        fields = dict(v=version, date=date, **P.bump_versions(version))
        files = {"CHANGELOG.md": CHANGELOG, "README.md": self.PUBLISHED_ROW + self.PUBLISHED_PARAGRAPH}
        for path, forms in P.DECLARATIONS.items():
            if path != "README.md":
                files[path] = "".join((form.format(**fields) + "\n") * (19 if '"lastModified"' in form else 1)
                                      for form in forms)
        files["Scripts/install.sh"] += "# Python helpers of releases up to v1.2.0\n"
        files[P.VERSION_TEST] += '    #expect(publishedVersion == "1.2.0")\n// 1.2.0 reported a bad age\n'
        files.update({
            "Tests/LogicProMCPTests/InstallScriptLocalArchiveTests.swift": '@Test("an archive from v1.2.0")\n',
            "Scripts/livekit/probe.py": 'note = "v1.2.0 answered 42"\n',
            "Scripts/song_rebuild/dv11.py": "# v1.2.0 shifted each part\r\n",
            "Scripts/score_song.py": "# v1.2.0\n",
            "docs/observations/old.json": '"v1.2.0"',
            "Sources/Only.swift": "// 1.2.0 was the release that broke this\n",
            "docs/observations/history.md": "13.2.0 1.2.01 1.2.0.1\n",
        })
        return files

    def test_cut_only_changes_declarations_and_reports_retained_versions(self):
        files = self.small_tree("1.2.0", "2026-01-02")
        expected = self.small_tree("1.3.0", "2026-02-03")
        expected["README.md"] = P.readme_cut(files["README.md"], "1.2.0", "1.3.0")
        expected["CHANGELOG.md"] = P.changelog_cut(CHANGELOG, "1.3.0", "2026-02-03")
        with tempfile.TemporaryDirectory() as tmp:
            self.write_tree(tmp, files)
            c = ctx()
            changed = P.apply_cut(tmp, c, "1.2.0", "2026-01-02")
            for path, text in expected.items():
                self.assertEqual(Path(tmp, path).read_bytes(), text.encode(), path)
            self.assertEqual(changed, sorted(path for path in files if files[path] != expected[path]))
            body = P.cut_body(c, "1.2.0", changed, [], P.retained_versions(tmp, "1.2.0"))
            for path, text in expected.items():
                for number, line in enumerate(text.splitlines(), 1):
                    if "1.2.0" in line and path != "docs/observations/history.md":
                        self.assertIn(f"`{path}:{number}`", body)
            self.assertNotIn("docs/observations/history.md", body)
            self.assertIn('publishedVersion == "1.3.0"', P.pin_published_version(expected[P.VERSION_TEST], "1.2.0", "1.3.0"))
            with self.assertRaises(P.Stop):
                P.pin_published_version("nothing", "1.2.0", "1.3.0")

    def test_missing_or_changed_declaration_stops_before_writing(self):
        files = self.small_tree("1.2.0", "2026-01-02")
        with tempfile.TemporaryDirectory() as tmp:
            self.write_tree(tmp, files)
            for path, broken, name in [("manifest.json", None, "manifest.json"),
                                       (P.VERSION_TEST, files[P.VERSION_TEST].replace("sourceCandidateVersion", "other"),
                                        "sourceCandidateVersion"),
                                       ("Scripts/install.sh", files["Scripts/install.sh"] * 2, "LOGIC_PRO_MCP_VERSION")]:
                target = Path(tmp, path)
                if broken is None:
                    target.unlink()
                else:
                    target.write_text(broken)
                with self.assertRaisesRegex(P.Stop, name):
                    P.apply_cut(tmp, ctx(), "1.2.0", "2026-01-02")
                self.assertEqual(Path(tmp, "README.md").read_text(), files["README.md"])
                target.write_text(files[path])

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

    def test_ci_doc_checks_are_read_from_ci_yml(self):
        found = P.ci_doc_checks(Path(REPO / ".github/workflows/ci.yml").read_text())
        self.assertIn("python3 Scripts/check-readme-release-notes.py", found)
        self.assertIn("python3 Scripts/check-observation-records.py", found)


def cp(code=0, out="", err=""):
    return subprocess.CompletedProcess([], code, out, err)


class FailureCauseTests(unittest.TestCase):
    KILLED = "heavy: KILLED: process tree memory 14.20 GB > limit 14 GB: swift test"

    def test_the_exit_code_comes_with_the_last_line(self):
        self.assertEqual(P.failure_cause(cp(7, "", "first\nlast\n")), "exit 7: last")
        self.assertEqual(P.failure_cause(cp(7)), "exit 7")

    def test_a_killed_step_reports_the_kill_not_the_unrelated_last_line(self):
        for done in (cp(137, "unrelated\n", self.KILLED), cp(137, f"{self.KILLED}\nunrelated\n")):
            with self.subTest(done=done):
                self.assertEqual(P.failure_cause(done), f"exit 137: {self.KILLED}")

    def test_run_keeps_the_cause_behind_a_long_argument(self):
        with self.assertRaises(P.Stop) as caught:
            P.run(["sh", "-c", f"echo '{self.KILLED}' >&2; echo unrelated; exit 9 #" + "x" * 300])
        self.assertTrue(caught.exception.detail.endswith(f"exit 9: {self.KILLED}"), caught.exception.detail)

    def test_the_result_line_does_not_cut_a_failure(self):
        out = io.StringIO()
        with contextlib.redirect_stdout(out):
            P.emit("cut", "failed", "x" * 300 + self.KILLED)
        self.assertIn(self.KILLED, out.getvalue())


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

    def test_a_killed_release_sh_is_reported_with_its_exit_code_and_the_kill(self):
        (status, detail), _ = self.run_stage(cp(137, "unrelated\n", FailureCauseTests.KILLED + " " + "x" * 200 + "END\n"))
        self.assertEqual(status, "failed")
        self.assertIn(f"exit 137: {FailureCauseTests.KILLED}", detail)
        self.assertTrue(detail.endswith("END"), detail)

    def test_the_whole_output_of_release_sh_is_kept(self):
        """v3.23.0: the stage reported the last line of stdout, and the refusal that ended it was on stderr."""
        with tempfile.TemporaryDirectory() as tmp, mock.patch.dict(os.environ, {"LPM_WORK_DIR": tmp}), \
                mock.patch.object(P, "run", return_value=cp(1, "356 labels agree\n", "inventory: blank entry\n")):
            c = ctx()
            self.assertEqual(P.release_sh(c, 42, {}).returncode, 1)
            kept = (c.work / "release.sh.log").read_text(encoding="utf-8")
        self.assertIn("356 labels agree", kept)
        self.assertIn("inventory: blank entry", kept)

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
        (tmp / "work/Scripts/qualification_summary.py").write_text(
            "import hashlib, sys\n"
            "if sys.argv[1] == 'claims':\n    print('tracks.mute,tracks.solo')\n    sys.exit()\n"
            "if sys.argv[1] == 'pack':\n    assert '--sha256' in sys.argv\n    print('packed')\n    sys.exit()\n"
            "if sys.argv[1] == 'notes':\n    assert '--summary' in sys.argv\n    sys.exit()\n"
            "assert '--results' in sys.argv\n"
            "if sys.argv[1] == 'build':\n    open(sys.argv[sys.argv.index('--out') + 1], 'w').write('{}')\n"
            "else:\n    print(hashlib.sha256(b'{}').hexdigest())\n")
        (tmp / "work/Package.resolved").write_text("{}")
        (tmp / "work/.gitignore").write_text(".release-hold\n.build/\n")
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

    def test_pending_locale_qualifies_same_binary_once_before_tag(self):
        tmp, git = self.sandbox(qualifier_exit=0)
        scripts = tmp / "work/Scripts"
        summary = scripts / "qualification_summary.py"
        summary.write_text("import os, sys\nif sys.argv[1] == 'build' and not os.path.exists('peer'):\n"
                           "    print('ko-KR')\n    sys.exit(75)\n"
                           + summary.read_text())
        (scripts / "release_pipeline.py").write_text(
            "import pathlib\ndef qualify_peer(locale, binary):\n"
            "    assert locale == 'ko-KR' and pathlib.Path(binary).read_bytes() == b'binary'\n"
            "    pathlib.Path('peer').touch()\n    return 0\n")
        (scripts / "release-qualify.sh").write_text('mkdir "$LPM_NATIVE_RESULTS"\n')
        (tmp / "work/.gitignore").write_text(".build/\npeer\n__pycache__/\n")
        git("add", "-A")
        git("commit", "-qm", "pending locale")
        git("push", "-q", "origin", "main")
        done = self.release(tmp)
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertTrue((tmp / "work/peer").exists())
        self.assertEqual(self.tags(tmp), ["v1.0.0"])

    def test_other_language_restored_on_failure(self):
        with mock.patch.object(P, "restart_logic") as restart, mock.patch.object(P, "prepare_logic"), \
                mock.patch.object(P, "close_fixture"), mock.patch.object(P.subprocess, "run", return_value=cp(1)):
            self.assertEqual(P.qualify_peer("ko-KR", "candidate"), 1)
            self.assertEqual(restart.call_args_list, [mock.call("ko-KR"), mock.call("en-US")])

    def test_a_passing_qualification_tags_in_the_same_invocation(self):
        tmp, git = self.sandbox(qualifier_exit=0)
        done = self.release(tmp)
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertEqual(self.tags(tmp), ["v1.0.0"])
        message = git("for-each-ref", "--format=%(contents)", "refs/tags/v1.0.0").stdout
        self.assertIn("Native-qualified:", message)
        self.assertIn("Qualification-summary-sha256: " + hashlib.sha256(b"{}").hexdigest(), message)

        self.assertIn("Qualification-summary-data: packed", message)

    def test_rejected_push_removes_only_new_tag_and_preserves_summary(self):
        tmp, git = self.sandbox(qualifier_exit=0)
        hook = tmp / "origin.git/hooks/pre-receive"
        hook.write_text("#!/bin/sh\nexit 1\n")
        hook.chmod(0o755)
        self.assertNotEqual(self.release(tmp).returncode, 0)
        self.assertFalse(git("tag", "--list").stdout)
        digest = hashlib.sha256(b"{}").hexdigest()
        self.assertEqual((tmp / "work/.build/qualification-summary" / (digest + ".json")).read_bytes(), b"{}")
        hook.unlink()
        self.assertEqual(self.release(tmp).returncode, 0)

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
        self.qualified = None
        self.paths = ["Sources/Server.swift"]
        self.checks = [{"name": "build", "conclusion": "SUCCESS"}]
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
                "statusCheckRollup": self.checks}

    def gh_json(self, args):
        if args[:2] == ["run", "view"]:
            if self.detail:
                return {"headSha": self.head, **self.detail(self)}
            if self.qualified == self.head:
                self.qualified = None
                return {"headSha": self.head, "status": "completed", "conclusion": "success", "jobs": [
                    {"name": "native-logic-e2e", "status": "completed", "conclusion": "success"}]}
            return {"headSha": self.head, "status": "in_progress", "conclusion": None, "jobs": [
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
        if args[0] == "diff":
            return cp(0, "\0".join(self.paths) + "\0")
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
        head = self.head
        self.native_calls.append(merged)
        if self.on_native:
            self.on_native(self)
        code, out = self.natives.pop(0)
        self.qualified = head if code == 0 else None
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
                    world.qualified = world.head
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
        world.detail = lambda w: {"status": "completed", "conclusion": "success", "jobs": [
            {"name": "native-logic-e2e", "status": "completed", "conclusion": "success"}]}
        with mock.patch.object(P, "run_native", return_value=(0, "")) as verify:
            self.assertEqual(P.land(ctx(), 7)[0], "done")
            self.assertEqual(verify.call_args.kwargs, {"verify_attempt": 1})

    def test_product_requires_a_native_pass_for_this_head(self):
        for path, result, reason in (
            ("Sources/Server.swift", "skipped", "skipped"),
            ("Package.swift", None, "missing"),
            ("Scripts/install.sh", "failure", "failure"),
            ("docs/SETUP.md", "success", "belongs to"),
            ("Package.resolved", "success", "step skipped"),
        ):
            with self.subTest(path=path):
                world = World(self, [], ci_status="completed", ci_conclusion="success")
                world.paths = ["README.md", path]
                jobs = [{"name": "source-smoke", "conclusion": "success"}]
                if result:
                    jobs.append({"name": "native-logic-e2e", "status": "completed", "conclusion": result,
                                 "steps": [{"name": "Require successful exact-artifact", "conclusion": "skipped"}]})
                world.detail = lambda w: {"status": "completed", "conclusion": "success", "jobs": jobs,
                                          "headSha": "b" * 40 if reason == "belongs to" else w.head}
                with self.assertRaises(P.Stop) as caught:
                    P.land(ctx(), 7)
                self.assertIn(reason, caught.exception.detail)
                self.assertIn(world.head, caught.exception.detail)
                self.assertEqual(world.merges(), [])

    def test_native_wait_and_cancelled_build(self):
        detail = dict(headSha="a", status="in_progress", jobs=[
            dict(name="native-logic-e2e", conclusion="success")])
        self.assertIsNone(P.native_state(detail, "a", None))
        detail.update(status="completed", conclusion="failure")
        detail["jobs"][0]["conclusion"] = "failure"
        detail["jobs"].append(dict(name="release-build", conclusion="cancelled"))
        self.assertEqual(P.native_state(detail, "a", None), "upstream")
        detail["jobs"][1]["conclusion"] = "success"
        with self.assertRaises(P.Stop):
            P.native_state(detail, "a", None)

    def test_failed_native_is_not_retried_as_an_unrelated_ci_failure(self):
        world = World(self, [], ci_status="completed", ci_conclusion="failure")
        world.detail = lambda w: {"status": "completed", "conclusion": "failure", "jobs": [
            {"name": "native-logic-e2e", "conclusion": "failure"}]}
        with self.assertRaisesRegex(P.Stop, world.head + ".*failure"):
            P.land(ctx(), 7)
        self.assertEqual(world.gh_calls, [])

    def test_live_pass_still_needs_the_hosted_native_job_to_pass(self):
        world = World(self, [(0, "ok")])
        world.on_native = lambda w: setattr(w, "detail", lambda _: {
            "status": "completed", "conclusion": "success",
            "jobs": [{"name": "native-logic-e2e", "conclusion": "skipped"}]})
        with self.assertRaisesRegex(P.Stop, world.head + ".*skipped"):
            P.land(ctx(), 7)
        self.assertEqual(world.merges(), [])

    def test_green_build_without_smoke_verdict_does_not_exempt_product(self):
        for paths, reason in ((["Sources/Server.swift"], None), (list(P.DOCS_FILES), "release documentation only"),
                              (list(P.METADATA_FILES), "post-publish release metadata")):
            with self.subTest(paths=paths):
                world = World(self, [], ci_status="completed", ci_conclusion="success")
                world.paths = paths
                world.checks.extend({"name": name, "conclusion": "SKIPPED"} for name in
                                    ("native-logic-e2e", "release-build", "test-build", "linux-listing", "product-validation"))
                world.detail = lambda w: {"status": "completed", "conclusion": "success", "jobs": [
                    {"name": check["name"], "conclusion": check["conclusion"].lower()} for check in w.checks]}
                if reason:
                    with contextlib.redirect_stdout(io.StringIO()) as log:
                        self.assertEqual(P.land(ctx(), 7)[0], "done")
                    self.assertIn("native exempt: " + reason, log.getvalue())
                else:
                    with self.assertRaisesRegex(P.Stop, world.head + ".*skipped"):
                        P.land(ctx(), 7)
                    self.assertEqual(world.merges(), [])
                self.assertEqual(world.native_calls, [])

    def test_release_pins_do_not_exempt_other_edits(self):
        for path, line in ((P.VERSION_TEST, '    #expect(publishedVersion == "1.0.0")'),
                           ("Formula/logic-pro-mcp.rb", '  version "1.0.0"')):
            for extra in ("", "\n  run_something()"):
                with self.subTest(path=path, extra=extra), mock.patch.object(P, "git", side_effect=[
                        cp(0, path + "\0"), cp(0, line), cp(0, line.replace("1.0.0", "1.0.1") + extra)]):
                    self.assertEqual(bool(P.native_exemption(ctx(), "base", "head")[0]), not extra)

    def test_skipped_checks_require_a_file_exemption_and_a_conditional_job(self):
        view = {"statusCheckRollup": [{"name": name, "conclusion": "SKIPPED"}
                                      for name in ("native-logic-e2e", "release-build", "build")]}
        self.assertEqual(len(P.checks_state(view)[1]), 3)
        world = World(self, [])
        world.paths = ["docs/guide.md"]
        reason, optional = P.native_exemption(ctx(), world.main, world.head)
        self.assertEqual(reason, "documentation only")
        self.assertEqual(P.checks_state(view, optional)[1], ["build skipped"])

    def test_a_job_list_without_the_native_job_is_not_known_yet_never_exempt(self):
        world = World(self, [(0, "ok")])
        seen = {"n": 0}

        def detail(w):
            seen["n"] += 1
            jobs = [{"name": "release-build", "conclusion": "success"}]
            if w.native_calls:
                return {"status": "completed", "conclusion": "success", "jobs": [
                    {"name": "native-logic-e2e", "conclusion": "success"}]}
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
                mock.patch.object(P, "gh", return_value=cp(0)), mock.patch.object(P, "issues_planned"):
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
        notes = clone / "app/content/release-facts.json"
        notes.write_text('{"version":"1.2.0","fix":"keep me"}')
        commands = []

        def git_call(args, cwd, check=True):
            commands.append(args[0])
            return cp(0, "")  # status --porcelain: nothing to commit, the facts were committed and pushed already

        shown = iter([False, True])
        with mock.patch.object(P, "site_shows", side_effect=lambda v: next(shown)), mock.patch.object(P, "worktree", return_value=contextlib.nullcontext(REPO)), \
                mock.patch.object(P, "git", git_call), mock.patch.object(P, "poll", lambda what, probe, **kw: probe()), \
                mock.patch.object(P, "run", side_effect=lambda argv, **kw: commands.append(argv[0]) or cp(0)):
            status, detail = P.stage_site(c)
        self.assertEqual(status, "done", detail)
        self.assertNotIn("commit", commands)
        self.assertIn("vercel", commands)
        self.assertEqual(notes.read_text(), '{"version":"1.2.0","fix":"keep me"}')
        surface = json.loads((notes.parent / "surface-facts.json").read_text())
        self.assertEqual(surface, dict(version=c.ver, **P.release_notes.surface_counts(REPO)))

    def test_old_site_notes_stop_before_writing(self):
        c = ctx()
        content = c.work / "site/app/content"
        content.mkdir(parents=True)
        (content / "release-facts.json").write_text('{"version":"1.0.0"}')
        with mock.patch.object(P, "site_shows", return_value=False), mock.patch.object(P, "git"):
            with self.assertRaisesRegex(P.Stop, "site-needs-release-notes"):
                P.stage_site(c)
        self.assertFalse((content / "surface-facts.json").exists())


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

    def test_candidate_requires_each_verification_line_before_dispatch(self):
        c = ctx()
        for line in VERIFICATION.splitlines():
            notes = candidate_file(c, "CHANGELOG.md").replace(line, "", 1)
            with self.subTest(line=line), mock.patch.object(P, "fetch"), mock.patch.object(P, "main_head"), \
                    mock.patch.object(P, "remote_tag", return_value=None), \
                    mock.patch.object(P, "main_file", side_effect=[candidate_file(c, P.SERVER_CONFIG), notes]), \
                    mock.patch.object(P, "candidate_run") as runs, mock.patch.object(P, "dispatch_and_wait") as dispatch:
                with self.assertRaisesRegex(P.Stop, line.split(":")[0]):
                    P.stage_candidate(c)
                runs.assert_not_called()
                dispatch.assert_not_called()

    def test_candidate_is_done_when_a_dispatch_run_succeeded_for_the_head(self):
        runs = {"workflow_runs": [{"id": 3, "head_sha": "s" * 40, "created_at": "1", "status": "completed", "conclusion": "success"}]}
        with Fake([{"match": "workflows/release.yml/runs", "out": json.dumps(runs)}]), mock.patch.object(P, "fetch"), \
                mock.patch.object(P, "candidate_reusable", return_value=True), \
                mock.patch.object(P, "main_head", return_value="s" * 40), mock.patch.object(P, "remote_tag", return_value=None), \
                mock.patch.object(P, "main_file", side_effect=candidate_file):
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
                mock.patch.object(P, "main_file", side_effect=candidate_file):
            status, detail = P.stage_candidate(ctx(dry=True))
        self.assertIn("would dispatch", detail)

    def test_the_candidate_verifier_decides_reuse(self):
        calls = []

        def fake_gh(args, check=True, stdin=None):
            calls.append(args)
            return cp(0, "{}")

        def fake_run(argv, **kw):
            calls.append(argv)
            return cp(1 if "release-verify-candidate.py" in str(argv[1]) else 0)

        with mock.patch.object(P, "gh", fake_gh), mock.patch.object(P, "run", fake_run):
            self.assertFalse(P.candidate_reusable(ctx(), {"id": 3, "run_attempt": 1}, "s" * 40))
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
                mock.patch.object(P, "main_file", side_effect=candidate_file):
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
                mock.patch.object(P, "main_file", side_effect=candidate_file), mock.patch.object(P, "sync_checkout"), \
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

    def test_check_requires_each_verification_line_even_with_matching_readme(self):
        for line in VERIFICATION.splitlines():
            unreleased, dated = CHANGELOG.split("## [1.2.0]")
            notes = unreleased + "## [1.2.0]" + dated.replace(line, "", 1)
            readme = N.apply("<!-- release-notes:begin 1.1.0 -->\n<!-- release-notes:end -->\n", notes, "1.2.0")
            with self.subTest(line=line), tempfile.TemporaryDirectory() as tmp, \
                    mock.patch.object(CHECK, "REPO", tmp), contextlib.redirect_stderr(io.StringIO()) as error:
                Path(tmp, "README.md").write_text(readme)
                Path(tmp, "CHANGELOG.md").write_text(notes)
                self.assertEqual(CHECK.main(), 1)
                self.assertIn(line.split(":")[0], error.getvalue())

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



class IssuesTests(unittest.TestCase):
    """3.24.0 was public with every issue it had finished still open. A release now ends only with its milestone empty."""

    def world(self, tmp, open_issues, answers=(), comments=None, exists=True, state="open", free=()):
        calls, left = [], dict(open_issues)
        c = ctx()
        c.work = Path(tmp)
        (c.work / "answers").mkdir()
        for number, text in dict(answers).items():
            (c.work / "answers" / f"{number}.md").write_text(text)

        def gh_json(args):
            url = args[-1]
            if "/milestones?" in url:
                return [{"title": "1.2.0", "number": 1, "state": "closed"}] + (
                    [{"title": "1.3.0", "number": 7, "state": state}] if exists else [])
            if "milestone=7" in url:
                return [{"number": n, **extra} for n, extra in left.items()]
            if "milestone=none" in url:
                return [{"number": n} for n in free] + [{"number": 99, "pull_request": {}}]
            return [{"body": b} for b in (comments or {}).get(int(url.split("/issues/")[1].split("/")[0]), [])]

        def gh(args, **_):
            calls.append(args[:3] if args[0] == "issue" else args[:4])
            if args[:2] == ["issue", "close"]:
                left.pop(int(args[2]))
        return c, calls, mock.patch.multiple(P, gh_json=gh_json, gh=gh, sleep=lambda *_: None)

    def test_each_open_issue_is_answered_and_closed_then_the_milestone(self):
        with tempfile.TemporaryDirectory() as tmp:
            c, calls, patched = self.world(tmp, {5: {}, 6: {}}, {5: "Works now.\n", 6: "Also."}, comments={6: ["Also.\r\n"]})
            with patched:
                self.assertEqual(P.stage_issues(c)[0], "done")
                self.assertEqual(calls, [["issue", "comment", "5"], ["issue", "close", "5"], ["issue", "close", "6"],
                                         ["api", "-X", "PATCH", f"repos/{P.REPO}/milestones/7"]])
                self.assertEqual(P.stage_issues(c)[0], "skipped")

    def test_an_issue_without_an_answer_keeps_the_release_unfinished(self):
        with tempfile.TemporaryDirectory() as tmp:
            c, calls, patched = self.world(tmp, {5: {}, 6: {}, 8: {"pull_request": {}}}, {5: "Works now.", 6: "  \n", 8: "x"})
            with patched, self.assertRaises(P.Stop) as stop:
                P.stage_issues(c)
            self.assertEqual(stop.exception.status, "failed")
            self.assertIn("still open in milestone 1.3.0: #6, #8", stop.exception.detail)
            self.assertNotIn("PATCH", str(calls))

    def test_a_version_without_its_milestone_is_refused_before_and_after(self):
        with tempfile.TemporaryDirectory() as tmp:
            c, _, patched = self.world(tmp, {}, exists=False)
            with patched:
                for step in (P.stage_issues, P.issues_planned):
                    with self.subTest(step=step.__name__), self.assertRaises(P.Stop) as stop:
                        step(c)
                    self.assertIn("no milestone 1.3.0", stop.exception.detail)

    def test_an_open_issue_in_the_change_log_needs_a_milestone_before_the_release(self):
        log = ("## [Unreleased]\n\n- A (#5, #6). See https://x/y/pull/77 and `a#8`.\n\n## [1.2.0] — 2026-01-01\n\n- Old (#7).\n")
        self.assertEqual(P.changelog_issues(log, "1.3.0"), [5, 6])
        self.assertEqual(P.changelog_issues(log, "1.2.0"), [7])
        with tempfile.TemporaryDirectory() as tmp:
            c, _, patched = self.world(tmp, {}, free=(6, 7))
            with patched, mock.patch.object(P, "main_file", lambda *_: log), self.assertRaises(P.Stop) as stop:
                P.issues_planned(c)
            self.assertIn("names #6, open and in no milestone", stop.exception.detail)
            c2 = c
            with self.world(tempfile.mkdtemp(dir=tmp), {}, free=(7,))[2], mock.patch.object(P, "main_file", lambda *_: log):
                self.assertIsNone(P.issues_planned(c2))


class LandPrWaitTests(unittest.TestCase):
    """land-pr on a pull request whose CI is already the full run must not wait for that run to end:
    its native job waits for the status `land` posts."""

    def run_land_pr(self, jobs, status="in_progress"):
        detail = {"id": 7, "status": status, "jobs": jobs}
        calls = []
        with mock.patch.object(P, "pr_view", return_value={"state": "OPEN", "headRefOid": "a" * 40, "headRefName": "feature"}), \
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

    def test_skipped_release_and_native_without_smoke_verdict_are_rerun(self):
        calls, _ = self.run_land_pr([
            {"name": name, "status": "completed", "conclusion": "skipped"}
            for name in ("release-build", "native-logic-e2e")], status="completed")
        self.assertTrue(any(args[:2] == ["run", "rerun"] for args in calls))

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
        with mock.patch.object(P, "pr_view", return_value={"state": "OPEN", "headRefOid": "a" * 40, "headRefName": "feature"}), \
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

if __name__ == "__main__":
    unittest.main()
