import json
import re
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

import qualification_summary as q
from locale_release import SWIFT_RELATIVE, declared_logic

LOGIC = declared_logic(q.ROOT / SWIFT_RELATIVE)
LOGIC_VERSION = "{version} ({build})".format(**LOGIC)


class QualificationSummaryTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.dir = Path(tmp.name)
        self.binary = self.dir / "LogicProMCP"
        self.binary.write_bytes(b"binary")
        self.commit = "a" * 40
        self.complete = self.dir / "complete"
        self.complete.write_text(q.sha256(self.binary) + " " + self.commit + "\n")
        inventory = q.ROOT / "Tests/not-run-on-hosted.json"
        for lane in ("release", "debug", "host-tests"):
            host = lane == "host-tests"
            ids = q.manifest.listed_ids(inventory, "logic_host" if host else "live", None if host else lane)
            cases = [f'<testcase classname="{cls}" name="{name}"></testcase>'
                     for cls, name in q.manifest._expected_xunit_index(set(ids))]
            for i, xml in enumerate(["".join(cases)] if host else cases):
                run = self.dir / lane / str(i)
                run.mkdir(parents=True)
                (run / "results.xml").write_text(f"<testsuite>{xml}</testsuite>")
        gaps = json.loads((q.ROOT / "docs/qualification/not-qualified-logic13.json").read_text())
        self.gate = {e["operation"]: e["reason"] for e in gaps["entries"]}
        for line in (q.ROOT / "docs/COMMAND-PARAMETERS.md").read_text().splitlines():
            if line.startswith("## `logic_"):
                tool = line.split("`")[1][6:]
            elif line.startswith("| `"):
                self.gate.setdefault(tool + "." + line.split("`")[1], "exercised")
        self.row = {"op": "mixer.set_pan", "gate": False}
        table = patch.object(q.recipe_runner, "read_table", return_value={"recipes": [self.row]})
        table.start()
        self.addCleanup(table.stop)
        self.gate["mixer.set_pan"] = "recipe_refused"
        self.write_gate()
        self.path = self.dir / "recipes/results.json"
        self.path.parent.mkdir()
        self.recipe = dict(sha256=q.sha256(self.binary), locale="en-US", selected=["mixer.set_pan"],
                           results={"mixer.set_pan": "pass"}, complete=True)
        self.path.write_text(json.dumps(self.recipe))

    def write_gate(self, *extra):
        data = dict(verdicts=self.gate, claimed=sorted(["tracks.mute", "tracks.solo", *extra]))
        (self.dir / "gate.json").write_text(json.dumps(data))

    def build(self):
        return q.build(self.binary, self.commit, LOGIC_VERSION, self.dir)

    def test_claim_needs_native_verdict_even_when_recipe_and_volume_pass(self):
        with patch.dict("os.environ", LPM_CLAIMED_OPERATIONS="mixer.set_pan"):
            self.write_gate("mixer.set_pan")
            with self.assertRaisesRegex(ValueError, "mixer.set_pan"):
                self.build()
            self.gate["mixer.set_pan"] = "exercised"
            self.write_gate("mixer.set_pan")
            summary = self.build()
            self.assertEqual(summary["claimed"], ["mixer.set_pan", "tracks.mute", "tracks.solo"])
            summary["gate"]["mixer.set_pan"] = "recipe_refused"
            with self.assertRaises(ValueError):
                q.validate(summary, q.sha256(self.binary), self.commit)
        with self.assertRaisesRegex(ValueError, "sweep claims"):
            self.build()
        for bad in ("", "unknown", "tracks.solo,", "tracks.solo,tracks.solo"):
            with patch.dict("os.environ", LPM_CLAIMED_OPERATIONS=bad), self.assertRaises(ValueError):
                self.build()

    def test_committed_promise_cannot_be_delegated_to_recipe(self):
        self.gate.update({"tracks.mute": "recipe_refused", "mixer.set_pan": "exercised"})
        self.write_gate()
        self.row["op"] = "tracks.mute"
        self.path.write_text(json.dumps(dict(self.recipe, selected=["tracks.mute"], results={"tracks.mute": "pass"})))
        with self.assertRaisesRegex(ValueError, "tracks.mute"):
            self.build()

    def test_only_observed_operations_and_separate_test_lanes(self):
        summary = self.build()
        for op in ("tracks.mute", "mixer.set_pan", "tracks.select", "edit.redo", "tracks.list_library"):
            self.assertIn(op, summary["exercised"])
        self.assertEqual(set(summary["not_qualified"]), self.gate.keys() - set(summary["exercised"]))
        self.assertEqual(set(summary["tests_passed"]), {"release", "debug", "host-tests"})
        self.assertNotIn("operator", json.dumps(summary["tests_passed"]))
        self.assertEqual(summary["recipes"], self.recipe)

    def test_no_results_cannot_build_from_inventory(self):
        with self.assertRaises(TypeError):
            q.build(self.binary, self.commit, LOGIC_VERSION)
        self.complete.unlink()
        with self.assertRaises(OSError):
            self.build()

    def test_missing_or_unpassed_xunit(self):
        for lane in ("release", "debug", "host-tests"):
            path = self.dir / lane / "0/results.xml"
            original = path.read_text()
            for status in ("skipped", "failure", "error"):
                path.write_text(original.replace("</testcase>", f"<{status}/></testcase>", 1))
                with self.assertRaises(ValueError):
                    self.build()
            path.unlink()
            with self.assertRaises(ValueError):
                self.build()
            path.write_text(original)

    def test_release_requires_only_cases_due_in_its_language(self):
        rows = [self.row, dict(self.row, case="grid labels", locales=["de-DE"])]
        with patch.object(q.recipe_runner, "read_table", return_value={"recipes": rows}):
            self.assertIn("mixer.set_pan", self.build()["exercised"])
            self.path.write_text(json.dumps(dict(self.recipe, locale="de-DE")))
            with self.assertRaises(ValueError):
                self.build()
            keys = ["mixer.set_pan", "mixer.set_pan[grid labels]"]
            self.path.write_text(json.dumps(dict(self.recipe, locale="de-DE", selected=keys,
                                                 results=dict.fromkeys(keys, "pass"))))
            self.assertIn("mixer.set_pan", self.build()["exercised"])

    def test_each_case_must_pass_for_recipe_credit(self):
        cases = [dict(self.row, case=k) for k in ("return", "stereo")]
        keys = [q.recipe_runner.row_key(row) for row in cases]
        with patch.object(q.recipe_runner, "read_table", return_value={"recipes": cases}):
            for selected in (keys[:1], keys):
                report = dict(self.recipe, selected=selected, results=dict.fromkeys(selected, "pass"))
                self.path.write_text(json.dumps(report))
                if selected == keys:
                    self.assertIn("mixer.set_pan", self.build()["exercised"])
                else:
                    with self.assertRaises(ValueError):
                        self.build()

    def test_partial_wrong_or_unobserved_recipes(self):
        for difference in [dict(complete=False), dict(error="interrupted"), dict(sha256="f"*64),
                           dict(locale=None), dict(selected=[]), dict(results={}),
                           dict(selected=["mixer.set_pan"] * 2), dict(results={"tracks.solo": "pass"}),
                           *(dict(results={"mixer.set_pan": status})
                             for status in ["not run", "no reader", "parser only", "fail", True])]:
            self.path.write_text(json.dumps({**self.recipe, **difference}))
            with self.subTest(difference=difference), self.assertRaises(ValueError):
                self.build()
        self.path.unlink()
        with self.assertRaises(OSError):
            self.build()

    def test_empty_selection_does_not_give_recipe_credit(self):
        self.path.unlink()
        self.path.parent.rmdir()
        with patch.object(q.recipe_runner, "read_table", return_value={"recipes": []}):
            with self.assertRaises(ValueError):
                self.build()
            self.gate["mixer.set_pan"] = "exercised"
            self.write_gate()
            self.assertIsNone(self.build()["recipes"])

    def test_missing_gate_row_and_changed_candidate(self):
        self.binary.write_bytes(b"changed")
        with self.assertRaises(ValueError):
            self.build()
        self.binary.write_bytes(b"binary")
        del self.gate["tracks.solo"]
        self.write_gate()
        with self.assertRaises(ValueError):
            self.build()

    def test_check_replays_instead_of_trusting_nonempty_claims(self):
        path = self.dir / q.NAME
        summary = self.build()
        path.write_bytes(q.encode(summary))
        args = ["summary", "check", "--summary", str(path), "--binary", str(self.binary),
                "--commit", self.commit, "--results", str(self.dir)]
        with patch("sys.argv", args), patch.object(q, "logic_version", return_value=LOGIC_VERSION), \
                patch.object(q, "attach_projections", side_effect=lambda observed, binary, results, save: observed):
            q.main()
            for change in [dict(exercised=["invented"]), dict(not_qualified=["invented"]),
                           dict(source_commit="b"*40), dict(recipes=None), dict(schema=1)]:
                path.write_bytes(q.encode({**summary, **change}))
                with self.assertRaises(SystemExit):
                    q.main()


class PublicEvidenceTests(unittest.TestCase):
    def setUp(self):
        import test_release_verify_candidate as candidate
        self.fixture = candidate.CandidateVerifierTests()
        self.fixture.setUp()
        self.addCleanup(self.fixture.doCleanups)
        self.version = "v3.24.0-rc.1"
        version = patch.object(candidate, "VERSION", self.version)
        version.start()
        self.addCleanup(version.stop)
        self.directory = self.fixture.make_package()
        self.files = {k: q.sha256(self.directory / k) for k in ("LogicProMCP", *q.ARCHIVES)}
        self.binary = self.files["LogicProMCP"]
        self.commit = candidate.SOURCE
        self.root = self.fixture.temp
        (self.root / "CHANGELOG.md").write_text("## [3.24.0-rc.1]\n- Fixed `logic_tracks mute` and `solo`.\n")
        self.list_as_not_qualified()
        self.gate = {"tracks.mute": "exercised", "tracks.solo": "exercised", "tracks.arm": "exercised"}
        self.summary = dict(schema=3, source_commit=self.commit, release_version=self.version,
                            binary_sha256=self.binary, logic_version=LOGIC_VERSION, artifacts=self.files,
                            tests_passed={"release": ["a"], "debug": ["b"], "host-tests": ["c"]},
                            not_qualified_platform=LOGIC["app"] + " " + LOGIC_VERSION, recipes=None,
                            claimed=["tracks.mute", "tracks.solo"], gate=self.gate, projections={})
        for i, loc in enumerate(q.LOCALES):
            axis = {k: self.summary[k] for k in ("release_version", "source_commit", "logic_version",
                    "binary_sha256", "claimed", "tests_passed", "artifacts")}
            axis.update(locale=loc, started=123+i, completed=124+i, evidence_sha256=str(i)*64,
                        verdicts=dict(self.gate), cycles={"tracks.mute": "d"*64, "tracks.solo": "e"*64},
                        recipes=None, waivers=[], waivers_sha256=q.swift_digest([]), atlas_sha256=str(i+4)*64)
            self.summary["projections"][loc] = axis
        self.ko = self.summary["projections"]["ko-KR"]
        self.refresh()

    def list_as_not_qualified(self, *names):
        path = self.root / "docs/qualification/not-qualified-logic13.json"
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(json.dumps(dict(entries=[dict(operation=op) for op in names])))

    def refresh(self):
        self.summary["accepted_manifests"] = {k: q.axis_digest(v) for k, v in self.summary["projections"].items()}
        self.summary.update(q.matrix(self.summary))

    def verify(self):
        return q.validate(self.summary, self.binary, self.commit, self.version, self.files)

    def test_pending_locale_and_rejected_refresh_preserve_prior_pointer(self):
        axes = self.root / "pending"
        results = self.root / "new"
        results.mkdir()
        (results / "gate.json").write_text('{"peer":{}}')
        binary = self.directory / "LogicProMCP"
        en = self.summary["projections"]["en-US"]
        with patch.dict("os.environ", LPM_NATIVE_AXES=str(axes)), patch.object(q, "build", return_value=self.summary), \
                patch.object(q, "native_axis", side_effect=[en, self.ko, en]):
            with self.assertRaisesRegex(q.PendingLocale, "ko-KR"):
                q.attach_projections(self.summary, binary, results, save=True)
            old = axes / "ko-KR"
            old.write_text("a"*64)
            with self.assertRaisesRegex(ValueError, "unreplayed"):
                q.attach_projections(self.summary, binary, results, save=True)
            self.assertEqual(old.read_text(), "a"*64)

    def test_coverage_from_both_axes(self):
        notes = q.release_notes(self.summary, self.root)
        self.assertIn("Verified on: Logic Pro " + LOGIC_VERSION, notes)
        self.assertIn("Not verified: ", notes)
        self.assertIn("/releases/download/v" + self.version.removeprefix("v") + "/" + q.NAME, notes)
        self.assertIn("Fixed", notes)
        del self.summary["projections"]["ko-KR"]
        with self.assertRaises(ValueError):
            q.release_notes(self.summary, self.root)

    def test_release_claims_include_plain_ids_alongside_formatted_commands(self):
        (self.root / "CHANGELOG.md").write_text("## [3.24.0-rc.1]\n- Fixed `tracks.mute` and tracks.arm.\n")
        with patch.object(q, "registry_ops", return_value=set(self.gate)):
            self.assertEqual(q.declared_claims(self.version, self.root), {"tracks.mute", "tracks.arm"})

    def test_release_notes_claim_only_what_the_gate_judges(self):
        with patch.object(q, "registry_ops", return_value=set(self.gate)):
            self.assertEqual(q.declared_claims(self.version, self.root), {"tracks.mute", "tracks.solo"})
            notes = self.root / "CHANGELOG.md"
            notes.write_text(notes.read_text() + "- Fixed arm. <!-- claims: tracks.arm -->\n")
            self.assertIn("tracks.arm", q.declared_claims(self.version, self.root))
            for line in ["Fixed `tracks.unknown`", "Fix <!-- claims: tracks.unknown -->"]:
                notes.write_text("## [3.24.0-rc.1]\n- " + line)
                with self.assertRaises(ValueError):
                    q.declared_claims(self.version, self.root)
            self.list_as_not_qualified("tracks.arm")
            notes.write_text("## [3.24.0-rc.1]\n- Fixed `tracks.arm`.\n- Another fix\n")
            self.assertEqual(q.declared_claims(self.version, self.root), set())
            notes.write_text("## [3.24.0-rc.1]\n- Fixed `tracks.arm`. <!-- claims: tracks.arm -->\n")
            self.assertEqual(q.declared_claims(self.version, self.root), {"tracks.arm"})

    def test_release_notes_name_the_commands_that_the_check_does_not_cover(self):
        (self.root / "CHANGELOG.md").write_text("## [3.24.0-rc.1]\n- Fixed `tracks.arm` and `tracks.mute`.\n")
        for verdicts in (self.summary["gate"], *(a["verdicts"] for a in self.summary["projections"].values())):
            verdicts["tracks.arm"] = "recipe_refused"
        self.refresh()
        with patch.object(q, "registry_ops", return_value=set(self.gate)):
            notes = q.release_notes(self.summary, self.root)
        self.assertIn("not covered by the automatic release check: `tracks.arm`.\n", notes)

    def test_a_claimed_command_that_fails_in_one_language_stops_the_release(self):
        for locale in q.LOCALES:
            verdicts = self.summary["projections"][locale]["verdicts"]
            for verdict in ("recipe_refused", "not run"):
                with patch.dict(verdicts, {"tracks.mute": verdict}), self.assertRaisesRegex(ValueError, "tracks.mute"):
                    self.refresh()
        self.refresh()
        self.verify()

    def test_the_change_log_of_this_checkout_can_be_released(self):
        # v3.24.0 stopped at its last step on 2026-12-31, because no earlier run had read the real change log.
        section = next(name for name in re.findall(r"(?m)^## \[([^\]]+)\]", (q.ROOT / "CHANGELOG.md").read_text())
                       if name != "Unreleased")
        listed = {e["operation"] for e in q.read_object(
            q.ROOT / "docs/qualification/not-qualified-logic13.json")["entries"]}
        self.assertFalse(q.declared_claims(section) & listed)

    def test_matrix_replays_every_operation_and_build(self):
        self.verify()
        self.ko["verdicts"]["tracks.arm"] = "recipe_refused"
        self.summary["accepted_manifests"]["ko-KR"] = q.axis_digest(self.ko)
        with self.assertRaisesRegex(ValueError, "locale dispositions"):
            self.verify()
        self.refresh()
        self.verify()
        self.assertNotIn("tracks.arm", self.summary["exercised"])
        self.assertEqual(self.summary["locale_exceptions"]["ko-KR"], {"tracks.arm": "recipe_refused"})
        prefix, _, patch_number = LOGIC["build"].rpartition(".")
        other_build = ".".join(filter(None, (prefix, str(int(patch_number) + 1))))
        for change in [dict(logic_version=f"{LOGIC['version']} ({other_build})"), dict(source_commit="f"*40), dict(locale="en-US"),
                       dict(evidence_sha256="0"*64), dict(cycles={}), dict(raw="/Users/private"),
                       dict(verdicts={"tracks.mute": "exercised"}), dict(release_version="v3.23.0")]:
            with patch.dict(self.ko, change), self.assertRaises(ValueError):
                self.refresh()
        with patch.dict(self.files, {q.ARCHIVES[0]: "wrong"}), self.assertRaises(ValueError):
            self.verify()
        del self.summary["projections"]["ko-KR"]
        with self.assertRaises(ValueError):
            self.refresh()

    def test_waiver_only_covers_its_exact_case_and_must_be_current(self):
        self.ko["verdicts"]["tracks.arm"] = "recipe_refused"
        private = dict(caseID="in-process/tracks.arm", reasonCode="known-limitation", owningIssue="#373",
                       affectedCapability="operation:tracks.arm", userImpact="private description",
                       affectsDefaultProfile=True, expiryVersion="3.24.0", releaseNoteVisible=True)
        self.ko.update(waivers=q.project_waivers([private]), waivers_sha256=q.swift_digest([private]))
        self.refresh()
        self.verify()
        self.assertNotIn("private description", json.dumps(self.summary))
        w = self.ko["waivers"][0]
        for change in [dict(owningIssue="#234"), dict(userImpactHash="e"*64), dict(expiryVersion="3.25.0")]:
            with patch.dict(w, change), self.assertRaises(ValueError):
                self.verify()
        for change in [dict(owningIssue="none"), dict(expiryVersion=self.version), dict(operation="tracks.mute"),
                       dict(reasonCode="other"), dict(capabilityHash="1"*64), dict(expiryVersion="3.24.0-rc.01")]:
            with patch.dict(w, change), self.assertRaises(ValueError):
                self.refresh()
        self.assertLess(q.release_number("v3.24.0-rc.2"), q.release_number("3.24.0-rc.10+abc"))
        self.assertLess(q.release_number(self.version), q.release_number("v3.24.0"))

    def test_embedded_summary_must_match_tag_digest(self):
        verifier = __import__("release-verify-candidate")
        data = q.encode(self.summary)
        digest = q.hashlib.sha256(data).hexdigest()
        text = (self.fixture.valid_tag_text() + f"Qualification-summary-sha256: {digest}\n"
                + f"Qualification-summary-data: {q.pack(data, digest)}\n")
        self.assertEqual(verifier.parse_tag(text, self.version, self.commit)["summary_sha256"], digest)
        with self.assertRaises(verifier.VerificationError):
            verifier.parse_tag(text.replace(digest, "f"*64), self.version, self.commit)

    def test_candidate_public_round_trip_and_substituted_summary(self):
        path = self.directory / q.NAME
        path.write_bytes(q.encode(self.summary))
        args = self.fixture.public_args(self.directory, f"Qualification-summary-sha256: {q.sha256(path)}\n")
        result = self.fixture.invoke(*args)
        self.assertEqual(result.returncode, 0, result.stderr)
        receipt = json.loads(result.stdout)
        self.assertEqual(receipt["accepted_manifests"], self.summary["accepted_manifests"])
        self.assertEqual(receipt["axes"], ["desktop/en-US/core/cold/empty", "desktop/ko-KR/core/cold/empty"])
        self.assertIn("memory_plateau", receipt["not_qualified_by_matrix"])
        path.write_bytes(path.read_bytes() + b" ")
        self.fixture.assert_rejected(args, "differs from pinned tag")

    def test_publish_requires_separate_accepted_evidence_before_creation(self):
        workflow = (q.ROOT / ".github/workflows/release.yml").read_text().split("\n  publish:", 1)[1]
        self.assertLess(workflow.index("--accepted-summary-sha"), workflow.index("gh release create"))
        self.assertNotIn("LPM_QUALIFIED_", workflow)
        self.assertIn("Qualification-summary-data:", workflow)
        self.assertIn("--draft", workflow)
        self.assertLess(workflow.index("--allow-missing-actual"), workflow.index("gh release upload"))
        self.assertLess(workflow.index("--actual-directory published"), workflow.index("--draft=false"))
        manifest = q.sha256(self.directory / "release-artifacts.sha256")
        data = q.encode(self.summary)
        digest = q.hashlib.sha256(data).hexdigest()
        args = self.fixture.package_args(self.directory, manifest) + ["--accepted-summary-sha", digest]
        with patch.dict("os.environ", NATIVE_SUMMARY=""):
            self.fixture.assert_rejected(args, "missing accepted")
        with patch.dict("os.environ", NATIVE_SUMMARY=q.pack(data, digest)):
            self.fixture.assert_rejected(args[:-1]+["b"*64], "differs from pinned tag")
            self.fixture.assert_rejected(args, "incomplete release census")
        self.assertEqual(q.unpack(q.pack(data, digest)), data)

    def test_publish_command_accepts_complete_native_inventory_and_rejects_undeclared_claim(self):
        import shutil
        import test_release_verify_candidate as candidate
        for item in ("Scripts/qualification_summary.py", "Scripts/release-verify-candidate.py",
                     "Scripts/ci-test-shard-manifest.py", "Scripts/livekit/recipe_runner.py",
                     "Sources/LogicProMCP/Server/OperationRegistry.swift",
                     "Sources/LogicProMCP/Qualification/QualificationRecipes.swift",
                     "Tests/not-run-on-hosted.json", "docs/qualification/not-qualified-logic13.json"):
            target = self.root / item
            target.parent.mkdir(parents=True, exist_ok=True)
            shutil.copyfile(q.ROOT / item, target)
        gaps = q.read_object(self.root / "docs/qualification/not-qualified-logic13.json")
        listed = {r["operation"]: r["reason"] for r in gaps["entries"]}
        gate = dict.fromkeys(q.registry_ops(self.root), "exercised")
        gate.update(listed)
        self.summary["gate"] = gate
        inventory = self.root / "Tests/not-run-on-hosted.json"
        tests = self.summary["tests_passed"]
        for lane in tests:
            host = lane == "host-tests"
            tests[lane] = q.manifest.listed_ids(inventory, "logic_host" if host else "live", None if host else lane)
        for loc, axis in self.summary["projections"].items():
            selected = q.release_keys(listed, loc)
            axis.update(verdicts=gate, recipes=dict(selected=selected, sha256=self.binary, locale=loc, complete=True,
                        results=dict.fromkeys(selected, "pass")) if selected else None)
        self.summary["recipes"] = self.ko["recipes"]
        self.refresh()
        data = q.encode(self.summary)
        digest = q.hashlib.sha256(data).hexdigest()
        manifest = q.sha256(self.directory / "release-artifacts.sha256")
        args = self.fixture.package_args(self.directory, manifest) + ["--accepted-summary-sha", digest]
        with patch.object(candidate, "VERIFIER", self.root / "Scripts/release-verify-candidate.py"), \
                patch.dict("os.environ", NATIVE_SUMMARY=q.pack(data, digest)):
            output = self.root / q.NAME
            result = self.fixture.invoke(*args, "--summary-out", output)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(output.read_bytes(), data)
            notes = self.root / "CHANGELOG.md"
            path = self.root / "docs/qualification/not-qualified-logic13.json"
            recipes = {r["op"] for r in q.recipe_runner.read_table()["recipes"]}
            hidden = next(op for op in listed if op not in recipes)
            for entries in ([e for e in gaps["entries"] if e["operation"] != hidden],
                            [*gaps["entries"], dict(operation="tracks.mute", reason="x")]):
                path.write_text(json.dumps(dict(gaps, entries=entries)))
                self.fixture.assert_rejected(args, "wrong native exceptions")
            path.write_text(json.dumps(gaps))
            before = notes.read_text()
            for line in ("Fixed `transport.goto_position`.", "Fixed panning. <!-- claims: mixer.set_pan -->"):
                notes.write_text(before + f"- {line}\n")
                self.fixture.assert_rejected(args, "missing declared release claims")

    def test_private_cycles_atlas_and_waivers_cannot_be_substituted(self):
        path = self.root / "evidence.json"
        gate = self.ko.copy()
        for key in ["tests_passed", "artifacts", "waivers", "recipes"]:
            del gate[key]
        def pair(scope):
            doc = dict(scope=scope, logicVersion=LOGIC["version"], capturedFrom="ax", locale="ko-KR",
                       root=dict(children=[{"role": "AXButton"}]))
            return dict(scope=scope, current=doc, baseline=doc)
        comparison = dict(schema="qualification-atlas-comparison/v1", binary_sha256=self.binary,
                          axis=dict(variant="desktop", locale="ko-KR", profile="core", cache="cold", fixture="empty"),
                          pairs=[pair(s) for s in ("Control Bar", "Track Headers")],
                          dropped=[])
        records = [dict(operation_id=op, pre_state="before", mutation="write", readback="after",
                        restore="restore", restore_readback="before") for op in gate["cycles"]]
        gate["cycles"] = {r["operation_id"]: q.swift_digest(r) for r in records}
        private = dict(comparison=comparison, records=records, waivers=[])
        def save():
            path.write_bytes(q.encode(private))
            gate["evidence_sha256"] = q.sha256(path)
            (self.root / "gate.json").write_bytes(q.encode(gate))
        def read():
            return q.native_axis(self.root, self.summary, self.version, self.files)
        save()
        self.assertEqual(read()["cycles"], gate["cycles"])
        saved = path.with_suffix(".saved")
        path.rename(saved)
        with self.assertRaises(ValueError):
            read()
        path.symlink_to(saved)
        with self.assertRaises(ValueError):
            read()
        path.unlink()
        saved.rename(path)
        path.write_bytes(b"{}")
        with self.assertRaisesRegex(ValueError, "changed private"):
            read()
        for change in [dict(records=[]), dict(waivers=[{}]), dict(comparison=dict(comparison, dropped=["missing"])),
                       dict(comparison=dict(comparison, pairs=[])), dict(records=records + records)]:
            with patch.dict(private, change), self.assertRaises(ValueError):
                save()
                read()


if __name__ == "__main__":
    unittest.main()
