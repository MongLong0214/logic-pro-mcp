#!/usr/bin/env python3
"""The restored canon, locale and native gates are unconditional inputs to required `build`."""
import os
import re
import json
import pathlib
import shutil
import subprocess
import sys
import tarfile
import tempfile
import textwrap
import unittest

REPO = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))


def read(path):
    with open(os.path.join(REPO, path), encoding="utf-8") as handle:
        return handle.read()


def attempt_started(attempt):
    """run_started_at of an attempt in the fixtures: each attempt starts an hour after the last."""
    return f"2026-11-01T{attempt:02d}:00:00Z"


def release_jobs_pages(*jobs):
    """`gh api --paginate --slurp` output for the run jobs API, in the shape GitHub really returns:
    a release-build job that was NOT re-run still appears under the current run_attempt, with a new
    id and the ORIGINAL started_at/completed_at. Each job is (run_attempt, origin_attempt,
    conclusion): origin_attempt is the attempt that really ran it (equal to run_attempt when it
    ran in that attempt)."""
    listed = [{"name": "release-build", "id": 1000 + a, "run_attempt": a, "conclusion": c,
               "started_at": f"2026-11-01T{o:02d}:01:00Z", "completed_at": f"2026-11-01T{o:02d}:11:00Z"}
              for a, o, c in jobs]
    return [{"total_count": len(listed) + 1,
             "jobs": [{"name": "test-build", "run_attempt": 1, "conclusion": "success"}, *listed]}]


def write_attempt(directory, attempt):
    path = os.path.join(directory, "attempt.json")
    with open(path, "w", encoding="utf-8") as handle:
        json.dump({"run_attempt": int(attempt), "run_started_at": attempt_started(int(attempt))}, handle)
    return path


def job_body(workflow, name):
    match = re.search(rf"^  {re.escape(name)}:\n", workflow, re.M)
    if not match:
        return None
    tail = workflow[match.end():]
    next_job = re.search(r"^  [A-Za-z0-9_-]+:\n", tail, re.M)
    return tail[:next_job.start()] if next_job else tail


def native_consumer_script(workflow):
    native = job_body(workflow, "native-logic-e2e") or ""
    match = re.search(
        r'python3 - "\$RUNNER_TEMP/combined-status\.json".*?<<\'PY\'\n(.*?)\n          PY',
        native,
        re.S,
    )
    if not match:
        raise AssertionError("native status consumer heredoc not found")
    return textwrap.dedent(match.group(1))


def step_script(workflow, job, step):
    body = job_body(workflow, job) or ""
    match = re.search(rf"^      - name: {re.escape(step)}\n(.*?)(?=^      - |\Z)",
                      body, re.M | re.S)
    if not match:
        raise AssertionError(f"{job}/{step} not found")
    script = re.search(r"^        run: \|\n(.*)", match.group(1), re.M | re.S)
    if not script:
        raise AssertionError(f"{job}/{step} has no shell script")
    return textwrap.dedent(script.group(1))


def history_reading_scripts():
    """Every `Scripts/check-*.py` that compares against the merge base or a ratchet."""
    scripts = pathlib.Path(REPO, "Scripts")
    return sorted(
        path.name for path in scripts.glob("check-*.py")
        if re.search(r"merge[-_]base|ratchet", path.read_text(encoding="utf-8"), re.I)
    )


def history_checkout_problems(workflow, scripts):
    """Jobs that run a history-reading script without a full-history checkout."""
    problems = []
    for match in re.finditer(r"^  ([A-Za-z0-9_-]+):\n", workflow, re.M):
        job = match.group(1)
        body = job_body(workflow, job) or ""
        used = [name for name in scripts if re.search(rf"Scripts/{re.escape(name)}\b", body)]
        if not used:
            continue
        checkouts = re.findall(
            r"- uses: actions/checkout@\S+.*?\n((?:        .*\n)*)", body)
        if not checkouts:
            problems.append(f"{job}: runs {used[0]} with no checkout step")
        for options in checkouts:
            if not re.search(r"^          fetch-depth: 0\s*$", options, re.M):
                problems.append(f"{job}: runs {used[0]} but its checkout lacks fetch-depth: 0")
    return problems


def workflow_problems(workflow):
    problems = []
    canon = job_body(workflow, "canon-locales") or ""
    native = job_body(workflow, "native-logic-e2e") or ""
    build = job_body(workflow, "build") or ""
    release = job_body(workflow, "release-build") or ""
    shards = job_body(workflow, "test-build") or ""
    build_needs = re.search(r"^    needs:\s*(.*)$", build, re.M)
    build_dependencies = build_needs.group(1) if build_needs else ""
    if not canon:
        problems.append("missing canon-locales job")
    if re.search(r"^    if:.*(docs|full-validation|change-scope)", canon, re.M):
        problems.append("canon-locales is path-conditional")
    mutation = re.search(
        r"^      - name: Mutation drives prove tampering, stale canon and wrong locale maps fail\n"
        r"(.*?)(?=^      - |\Z)", canon, re.M | re.S)
    if mutation and re.search(r"^        if:", mutation.group(1), re.M):
        problems.append("required mutation step is conditional")
    for indent, body in ((4, canon), (8, mutation.group(1) if mutation else "")):
        tolerated = re.search(rf"^{' ' * indent}continue-on-error:\s*([^\n]+)", body, re.M)
        if tolerated and tolerated.group(1).split("#", 1)[0].strip() != "false":
            problems.append("canon-locales tolerates a required verification failure")
    for command in (
        "Scripts/check-canon-drift.py",
        "Scripts/check-canon-citations.py",
        "Scripts/check-policy-literals-against-canon.py",
        "Scripts/check-labelsets-are-derived.py",
        "Scripts/check-new-labelsets-name-a-row.py",
        "Scripts/check-labelset-census-only-shrinks.py",
        "Scripts/check-locale-labels-json.py",
        "Scripts/check-locale-detection-is-derived.py",
        "Scripts/check-locale-policy-coverage.py",
        "Scripts/check-observation-records.py",
        "Scripts/test_logic_canon.py",
        "Scripts/locale_labels.py --check",
        "Scripts/test_canon_citations_guard.py",
        "Scripts/test_labelsets_are_derived.py",
        "Scripts/test_new_labelsets_name_a_row.py",
        "Scripts/test_release_verify_candidate.py",
        "Scripts/test_locale_detection_is_derived.py",
        "Scripts/test_locale_policy_coverage.py",
    ):
        if command not in canon:
            problems.append(f"canon-locales does not run {command}")
    if not native:
        problems.append("missing native-logic-e2e job")
    if "logic-native-e2e" not in native or "Native PASS a=" not in native:
        problems.append("native job does not consume the exact live status")
    for binding in ("EXPECTED_ATTEMPT", "release-runtime-{run_id}-{artifact_attempt}",
                    "actions/runs/$RUN_ID/jobs?filter=all", 'job.get("name") == "release-build"',
                    'commits/$EXPECTED_SHA/status?per_page=100',
                    'commits/$EXPECTED_SHA/statuses?per_page=100',
                    'gh api --paginate --slurp',
                    'status_response.get("sha")',
                    'artifact.get("digest")', 'artifact.get("id")'):
        if binding not in native:
            problems.append(f"native job does not bind {binding}")
    if re.findall(r"^    if: (.*)$", native, re.M) != [
            "${{ !cancelled() && needs.change-scope.outputs.gate == 'build' }}"]:
        problems.append("native gate must run on every uncancelled integration")
    if re.findall(r"^    if: (.*)$", release, re.M) != ["${{ needs.change-scope.outputs.gate == 'build' }}"]:
        problems.append("only integration candidates should build the release artifact")
    attempt_artifact = "release-runtime-${{ github.run_id }}-${{ github.run_attempt }}"
    if attempt_artifact not in release:
        problems.append("release artifact is not bound to the run attempt")
    if f"runtime-artifact: {attempt_artifact}" not in release:
        problems.append("release-build does not publish its artifact name as a job output")
    if "name: ${{ needs.release-build.outputs.runtime-artifact }}" not in shards:
        problems.append("test shards do not download the artifact named by release-build")
    if re.search(r"release-runtime-[^\n]*run_attempt", shards):
        problems.append("test shards rebuild the artifact name from their own run attempt")
    listing = job_body(workflow, "linux-listing") or ""
    listing_name = "listing-macos-${{ github.run_id }}-${{ github.run_attempt }}"
    if (f"listing-artifact: {listing_name}" not in release or f"name: {listing_name}" not in release
            or "name: ${{ needs.release-build.outputs.listing-artifact || needs.test-build.outputs.listing-artifact }}" not in listing
            or "github.run_attempt" in listing):
        problems.append("Linux must compare the listing uploaded by the actual release attempt")
    for dependency in ("canon-locales", "linux-listing", "native-logic-e2e"):
        if dependency not in build_dependencies:
            problems.append(f"required build does not depend on {dependency}")
    for result in ("CANON_LOCALES", "LINUX_LISTING", "NATIVE_LOGIC"):
        if f'test "${result}" = success' not in build:
            problems.append(f"required build does not fail on {result}")
    return problems


# Only these jobs build or execute the arm64 artifacts. The profile reader on Linux
# consumes the same instrumented binary as data.
MACOS_JOBS = ("release-build", "test-build")
MACOS_LABEL = "macos-15"


SHARD_SCRIPT = "Scripts/ci-run-test-shards.sh"


def shard_problems(workflow, script=None):
    """The N-way shard split: every shard runs, every test is in exactly one, coverage is merged.
    `script` is the text of Scripts/ci-run-test-shards.sh, which test-build runs for both gates."""
    problems = []
    if script is None:
        script = read(SHARD_SCRIPT)
    declared = re.findall(r"^  TEST_SHARD_COUNT: '(\d+)'$", workflow, re.M)
    if len(declared) != 1 or int(declared[0]) < 2:
        return ["TEST_SHARD_COUNT is not declared once as a number of at least 2"]
    if declared != ["4"]:
        problems.append("expected exactly four serial manifests")
    build = job_body(workflow, "test-build") or ""
    if "matrix:" in build or "outputs.shards" in workflow or job_body(workflow, "test-shards"):
        problems.append("test-build must run the shards without fan-out")
    if '--shards "$TEST_SHARD_COUNT"' not in build or "ci-test-shard-manifest.py partition" not in build:
        problems.append("test-build does not deal the inventory into TEST_SHARD_COUNT shards")
    if "TEST_SHARD_SELECTOR" in workflow:
        problems.append("a hand-written suite selector is back")
    for needle, message in (
        ("    needs: [change-scope, release-build]\n", "test-build does not wait for release-build"),
        ("        run: bash Scripts/ci-run-test-shards.sh 0 1 2 3\n", "missing integration shards"),
        ("      - name: Keep shard evidence\n        if: always()\n", "a failure can hide shard evidence"),
        ("path: ${{ runner.temp }}/test-shard-results", "missing shard evidence directory"),
        ("        if: ${{ needs.change-scope.outputs.gate == 'source-smoke' }}\n", "smoke shards are not smoke only"),
        ("        run: bash Scripts/ci-run-test-shards.sh 0 2\n", "missing smoke shards"),
        ("name: test-shard-results-${{ github.run_id }}", "missing shard upload"),
    ):
        if needle not in build:
            problems.append(message)
    for needle, message in (
        ('  test "${indices[*]}" = "0 1 2 3"\n', "wrong integration shard sequence"),
        ('  test "${indices[*]}" = "0 2"\n', "missing smoke shards"),
        ('for index in "${indices[@]}"; do', "missing shard loop"),
        ('run_serial_shard "$index" &', "missing serial shard"),
        ('wait "$!" || failed=1', "shard can fail silently"),
        ('test "$failed" = 0', "shard failures ignored"),
        ('--no-parallel', "parallel tests enabled"),
        ('test "$SHARD" -lt "$TEST_SHARD_COUNT"', "a shard does not refuse an index outside the count"),
        ('--filter "$(cat "$runtime/shard-$SHARD.filter")"', "a shard does not run its own filter"),
        ('--expected "$runtime/shard-$SHARD.txt"', "a shard does not verify its xUnit output against its own manifest"),
        ('cp "$(cat "$RUNNER_TEMP/profiles-$SHARD.txt")" "$out/shard-$SHARD.profdata"', "a shard does not keep its coverage profile"),
    ):
        if needle not in script:
            problems.append(message)
    if re.search(r"--skip(?![-\w])", build + script):
        problems.append("a shard selects by exclusion instead of by its own manifest")
    validation = job_body(workflow, "product-validation") or ""
    if "name: test-shard-results-${{ github.run_id }}" not in validation:
        problems.append("product-validation does not download the shard evidence")
    if 'test "$TEST_BUILD" = success' not in validation:
        problems.append("product-validation does not require every integration shard")
    ordered = [validation.find(needle) for needle in (
        "ci-test-shard-manifest.py verify-union", "llvm-profdata-20 merge -sparse",
        "bash Scripts/ci-coverage-gate.sh")]
    if min(ordered) < 0 or ordered != sorted(ordered):
        problems.append("product-validation does not verify the union, then merge, then gate")
    for needle, message in (
        ('for ((shard = 0; shard < TEST_SHARD_COUNT; shard++)); do',
         "product-validation does not collect every shard"),
        ('union_args+=(--shard "$(cat "$RUNNER_TEMP/actual-$shard-paths.txt")")',
         "product-validation does not union each shard's executed tests"),
        ('profiles+=("$(cat "$RUNNER_TEMP/profile-$shard-paths.txt")")',
         "product-validation does not merge each shard's profile"),
        ('"${union_args[@]}"', "product-validation does not verify every shard in the union"),
        ('"${profiles[@]}" \\\n            -o ".build/$triple_debug/codecov/default.profdata"',
         "product-validation does not merge every profile into the one the gate reads"),
        ("-name 'actual-shard-*.txt' | grep -c .)\" = \"$TEST_SHARD_COUNT\"",
         "product-validation does not require exactly one result per shard"),
        ("-name 'shard-*.profdata' | grep -c .)\" = \"$TEST_SHARD_COUNT\"",
         "product-validation does not require exactly one profile per shard"),
    ):
        if needle not in validation:
            problems.append(message)
    return problems


def runner_problems(workflow, script=None):
    """Runner labels and job structure of the macOS path, as measured and chosen in ci.yml."""
    problems = []
    declared = re.findall(r"^    runs-on:\s*(.*?)\s*$", workflow, re.M)
    for label in declared:
        if "intel" in label or re.search(r"macos-(?!15\b)", label):
            problems.append(f"unmeasured or Intel macOS label: {label}")
    for name in (*MACOS_JOBS, "product-validation"):
        expected = MACOS_LABEL if name in MACOS_JOBS else "ubuntu-latest"
        body = job_body(workflow, name) or ""
        runs_on = re.search(r"^    runs-on:\s*(.*?)\s*$", body, re.M)
        if not runs_on:
            problems.append(f"{name}: missing runs-on")
        elif runs_on.group(1) != expected:
            problems.append(f"{name}: runs-on is {runs_on.group(1)}, not {expected}")
    release = job_body(workflow, "release-build") or ""
    if 'test "$(lipo -archs .build/release/LogicProMCP)" = arm64' not in release:
        problems.append("release-build does not assert the release-runtime artifact is arm64")
    build = job_body(workflow, "test-build") or ""
    if 'test "$(lipo -archs "$test_binary")" = arm64' not in build:
        problems.append("test-build does not assert the coverage test binary is arm64")
    problems.extend(shard_problems(workflow, script))
    for dependency in MACOS_JOBS:
        needs = re.search(r"^    needs:\s*(.*)$", job_body(workflow, "product-validation") or "", re.M)
        if not needs or dependency not in needs.group(1):
            problems.append(f"product-validation does not wait for {dependency}")
    return problems


def mutate_shard_inputs(workflow, script, needle, replacement):
    """Apply one mutation to whichever of ci.yml and the shard script holds the needle."""
    if needle in workflow:
        return workflow.replace(needle, replacement, 1), script
    return workflow, script.replace(needle, replacement, 1)


class RequiredVerificationWorkflow(unittest.TestCase):
    def test_real_workflow_is_fail_closed(self):
        self.assertEqual(workflow_problems(read(".github/workflows/ci.yml")), [])

    def test_source_smoke_and_integration_run_different_work(self):
        workflow = read(".github/workflows/ci.yml")
        script = step_script(workflow, "change-scope", "Classify candidate")
        shards = job_body(workflow, "test-build")
        product = job_body(workflow, "product-validation")
        native = job_body(workflow, "native-logic-e2e")
        verdict = job_body(workflow, "build")
        jobs = {name: job_body(workflow, name) for name in re.findall(r"^  ([a-zA-Z0-9_-]+):$", workflow, re.M)}
        mac = {name for name, body in jobs.items() if body and re.search(r"^    runs-on: macos-", body, re.M)}
        self.assertEqual(mac, {"test-build", "release-build"})
        self.assertIn("    needs: [change-scope, release-build]\n", shards)
        self.assertIn("    needs: [change-scope, release-build]\n", native)
        self.assertIn("    timeout-minutes: 360\n", shards)
        self.assertIn("    if: ${{ !cancelled() && needs.change-scope.result == 'success' && "
                      "(needs.change-scope.outputs.gate == 'source-smoke' || (needs.change-scope.outputs.gate == 'build' "
                      "&& needs.release-build.result == 'success')) }}\n", shards)
        self.assertIn("    if: ${{ needs.change-scope.outputs.gate == 'build' }}\n", jobs["release-build"])
        for step in ("Check the release executable artifact name", "Download release executable",
                     "Run all integration shards"):
            self.assertIn(f"      - name: {step}\n"
                          "        if: ${{ needs.change-scope.outputs.gate == 'build' }}\n", shards)
        self.assertIn("      - name: Run exact serial shards\n"
                      "        if: ${{ needs.change-scope.outputs.gate == 'source-smoke' }}\n", shards)
        self.assertNotRegex(shards + verdict, r"(?m)^ +continue-on-error:")
        with tempfile.TemporaryDirectory() as directory:
            root = pathlib.Path(directory)
            def git(*args):
                return subprocess.check_output(["git", "-c", "user.name=Test", "-c", "user.email=test@example.invalid",
                                                *args], cwd=root, text=True).strip()
            git("init", "-q")
            git("commit", "--allow-empty", "-qm", "base")
            base = git("rev-parse", "HEAD")
            (root / "Sources").mkdir()
            (root / "Sources/test.swift").touch()
            git("add", ".")
            git("commit", "-qm", "change source")
            sha = git("rev-parse", "HEAD")
            for event, ref, source in (
                ("pull_request", "feat/source", True), ("pull_request", "not-batch/example", True),
                ("pull_request", "batch/solo", False), ("pull_request", "batch/multi", False),
                ("pull_request", "main", False), ("pull_request", "", False),
                ("push", "", False), ("workflow_dispatch", "feat/source", False)
            ):
                with self.subTest(event=event, ref=ref):
                    output = root / "scope.txt"
                    output.write_text("")
                    subprocess.run([BASH32, "-c", script], cwd=root, check=True, env=dict(
                        os.environ, GITHUB_EVENT_NAME=event, GITHUB_HEAD_REF=ref, GITHUB_SHA=sha,
                        BASE_SHA=base, GITHUB_OUTPUT=str(output), RUNNER_TEMP=str(root)))
                    plan = dict(line.split("=", 1) for line in output.read_text().splitlines())
                    self.assertEqual(plan.get("gate"), "source-smoke" if source else "build")
                    self.assertNotIn("shards", plan)
                    scheduled = mac if plan["gate"] == "build" else {"test-build"}
                    self.assertEqual(len(scheduled), 1 if source else 2)
                    # The legacy driver watches the native-required marker.
                    # A smoke-only source must not request a native handoff.
                    self.assertEqual(plan["native-required"], "false" if source else "true")
            # Post-publish release PRs: only published metadata, or only the publishedVersion pin.
            pin = "Tests/LogicProMCPTests/VersionConsistencyTests.swift"
            (root / pin).parent.mkdir(parents=True)
            (root / pin).write_text('struct T {\n    func t() {\n        #expect(publishedVersion == "1.2.3")\n'
                                    '        #expect(other == 1)\n    }\n}\n')
            for path in ("README.md", "server.json"):
                (root / path).write_text("old\n")
            git("add", ".")
            git("commit", "-qm", "release base")
            release_base = git("rev-parse", "HEAD")
            def release_plan(mutate, event="pull_request", ref="release/v1.2.4-metadata"):
                git("checkout", "-qf", "--detach", release_base)
                mutate()
                git("add", "-A")
                git("commit", "-qm", "release candidate", "--allow-empty")
                head = git("rev-parse", "HEAD")
                output = root / ".git/scope.txt"  # untracked, so it is not part of the diff
                output.write_text("")
                subprocess.run([BASH32, "-c", script], cwd=root, check=True, env=dict(
                    os.environ, GITHUB_EVENT_NAME=event, GITHUB_HEAD_REF=ref, GITHUB_SHA=head,
                    BASE_SHA=release_base, GITHUB_OUTPUT=str(output), RUNNER_TEMP=str(root)))
                return dict(line.split("=", 1) for line in output.read_text().splitlines())
            def edit(path, old, new):
                return lambda: (root / path).write_text((root / path).read_text().replace(old, new))
            metadata_only = lambda: ((root / "README.md").write_text("new\n"), (root / "server.json").write_text("new\n"))
            for case, mutate, gate in (
                ("metadata", metadata_only, "metadata"),
                ("source", lambda: (metadata_only(), (root / "Sources/test.swift").write_text("x\n")), "build"),
                ("pin", edit(pin, '"1.2.3"', '"1.2.4"'), "metadata"),
                ("other_test_line", edit(pin, "other == 1", "other == 2"), "build"),
                ("pin_and_other_line", lambda: (edit(pin, '"1.2.3"', '"1.2.4"')(),
                                                edit(pin, "other == 1", "other == 2")()), "build"),
                ("pin_not_a_version", edit(pin, '"1.2.3"', 'other'), "build"),
                ("empty", lambda: None, "build"),
            ):
                with self.subTest(release=case):
                    plan = release_plan(mutate)
                    self.assertEqual(plan["gate"], gate)
                    self.assertEqual(plan["native-required"], "false" if gate == "metadata" else "true")
            # Only a release/* pull request can get the metadata plan.
            for event, ref in (("pull_request", "feat/release-notes"), ("pull_request", "batch/x"),
                               ("pull_request", "main"), ("push", "release/v1.2.4-metadata"),
                               ("workflow_dispatch", "release/v1.2.4-metadata")):
                with self.subTest(release_event=event, ref=ref):
                    self.assertNotEqual(release_plan(metadata_only, event, ref)["gate"], "metadata")
        for key in ("gate", "native-required"):
            self.assertIn(f"      {key}: ${{{{ steps.scope.outputs.{key} }}}}", job_body(workflow, "change-scope"))
        self.assertIn("    if: ${{ always() && needs.change-scope.outputs.gate == 'build' }}\n", product)
        self.assertIn("    if: ${{ !cancelled() && needs.change-scope.outputs.gate == 'build' }}\n", native)
        # Never produce a skipped or green required 'build' under the smaller source test plan.
        self.assertIn("    name: ${{ needs.change-scope.outputs.gate == 'metadata' && 'build' || "
                      "needs.change-scope.outputs.gate || 'unclassified' }}\n", verdict)
        self.assertIn("    if: always()\n", verdict)
        self.assertIn("        if: ${{ needs.change-scope.outputs.gate == 'source-smoke' }}\n", verdict)
        self.assertIn("      - name: Check post-publish metadata PR\n"
                      "        if: ${{ needs.change-scope.outputs.gate == 'metadata' }}\n", verdict)
        self.assertIn("      - name: Product validation must pass\n"
                      "        if: ${{ needs.change-scope.outputs.gate != 'source-smoke' && "
                      "needs.change-scope.outputs.gate != 'metadata' }}\n", verdict)
        self.assertIn("      - name: Published version agrees\n"
                      "        if: ${{ steps.scope.outputs.gate == 'metadata' }}\n", job_body(workflow, "change-scope"))
        metadata = step_script(workflow, "build", "Check post-publish metadata PR")
        for env, ok in ((dict(SCOPE="success", CANON_LOCALES="success"), True),
                        *((dict(SCOPE="success", CANON_LOCALES=bad), False) for bad in ("failure", "skipped", "")),
                        *((dict(SCOPE=bad, CANON_LOCALES="success"), False) for bad in ("failure", "skipped", ""))):
            with self.subTest(metadata_verdict=env):
                result = subprocess.run([BASH32, "-c", metadata], env=env)
                self.assertEqual(result.returncode == 0, ok)
        for producer in ("release-build", "test-build", "product-validation", "native-logic-e2e",
                         "change-scope", "canon-locales", "linux-listing"):
            self.assertIn(producer, re.search(r"^    needs: (.+)$", verdict, re.M)[1])

    def test_source_partition_does_not_require_the_release_executable(self):
        step = step_script(read(".github/workflows/ci.yml"), "test-build",
                           "Build one coverage runtime and exact shard manifests")
        start = step.index('rm "$artifact/inventory-raw.txt"')
        partition = step[start:step.index("triple_debug=", start)]
        release_test = "LogicProMCPTests.QualificationFaultInjectionTests/releaseBinaryIgnoresTimeoutFaultEnv()"
        debug = {f"LogicProMCPTests.Other/t{i}()" for i in range(8)}
        for gate in ("source-smoke", "build"):
            with self.subTest(gate=gate), tempfile.TemporaryDirectory() as directory:
                root = pathlib.Path(directory)
                (root / "inventory-raw.txt").touch()
                (root / "inventory.txt").write_text("\n".join(sorted(debug | {release_test})) + "\n")
                subprocess.run([BASH32, "-ec", partition], check=True, cwd=REPO, env=dict(
                    os.environ, GATE=gate, TEST_SHARD_COUNT="4", artifact=directory))
                actual = {case for path in root.glob("shard-*.txt") for case in path.read_text().splitlines()}
                self.assertEqual(actual, debug if gate == "source-smoke" else debug | {release_test})

    def test_source_requires_test_build_linux_and_smoke_without_native(self):
        workflow = read(".github/workflows/ci.yml")
        verdict = step_script(workflow, "build", "Check source PR")
        # Use the workflow's actual bindings so that wiring TEST_BUILD to the
        # successful smoke result cannot hide a failed producer.
        source = job_body(workflow, "build").split("      - name: Product validation must pass")[0]
        bindings = re.findall(r"^          (\w+): \$\{\{ needs\.([a-z-]+)\.result \}\}$", source, re.M)
        passed = {"change-scope", "canon-locales", "linux-listing", "test-build"}
        good = {name: "success" for name in passed}
        good.update({"release-build": "skipped", "native-logic-e2e": "skipped", "product-validation": "skipped"})

        def accepts(results):
            env = {key: results[producer] for key, producer in bindings}
            return subprocess.run([BASH32, "-c", verdict], env=env).returncode == 0

        self.assertTrue(accepts(good))
        for producer in sorted(passed):
            for result in ("skipped", "failure", "cancelled", ""):
                with self.subTest(producer=producer, result=result):
                    # Smoke stays green when the test build or either Linux check fails.
                    self.assertFalse(accepts({**good, producer: result}))
        for result in ("success", "failure", "cancelled", ""):
            self.assertFalse(accepts({**good, "release-build": result}))
        self.assertFalse(accepts({**good, "test-build": "skipped"}))

    def test_source_renames_cannot_reduce_validation(self):
        self.check_path_plans({
            "source_to_docs": lambda root: (root / "Sources/source.swift").rename(root / "docs/source.md"),
            "source_to_roadmap": lambda root: (root / "Sources/source.swift").rename(root / "docs/roadmap/README.md"),
        })

    def test_no_source_path_can_skip_the_build_or_smoke(self):
        self.check_path_plans({
            "roadmap": lambda root: (root / "docs/roadmap/README.md").write_text("updated\n"),
            "script": lambda root: (root / "Scripts/tool.py").write_text("updated\n"),
            "consumed_readme": lambda root: (root / "README.md").write_text("updated\n"),
            "canon": lambda root: (root / "docs/canon/MANIFEST.json").write_text("{}\n"),
            "locale": lambda root: (root / "docs/locale/ui-labels.json").write_text("{}\n"),
            "deleted": lambda root: (root / "docs/roadmap/README.md").unlink(),
            "added_roadmap": lambda root: (root / "docs/roadmap/README.md").write_text("new\n"),
            "executable": lambda root: (root / "docs/roadmap/README.md").chmod(0o755),
            "symlink": lambda root: ((root / "docs/roadmap/README.md").unlink(),
                                     (root / "docs/roadmap/README.md").symlink_to("../../README.md")),
            "mixed": lambda root: ((root / "docs/roadmap/README.md").write_text("updated\n"),
                                   (root / "README.md").write_text("updated\n")),
            "empty": lambda root: None,
            "missing_base": lambda root: None,
        })

    def check_path_plans(self, mutations):
        script = step_script(read(".github/workflows/ci.yml"), "change-scope", "Classify candidate")
        for case, mutate in mutations.items():
            with self.subTest(case=case), tempfile.TemporaryDirectory() as directory:
                root = pathlib.Path(directory)
                # A Swift test launched by a Git hook can inherit the caller's worktree and index.
                env = dict(HOME=directory, PATH=os.environ.get("PATH", os.defpath), GIT_CONFIG_NOSYSTEM="1",
                           GIT_AUTHOR_NAME="Test", GIT_COMMITTER_NAME="Test",
                           GITHUB_EVENT_NAME="pull_request",
                           GIT_AUTHOR_EMAIL="test@example.invalid",
                           GIT_COMMITTER_EMAIL="test@example.invalid")
                def git(*args):
                    return subprocess.check_output(["git", *args], cwd=root, env=env, text=True)
                git("init", "-q")
                for path in ("docs/roadmap/README.md", "README.md", "Sources/source.swift", "Scripts/tool.py",
                             "docs/canon/MANIFEST.json", "docs/locale/ui-labels.json"):
                    file = root / path
                    file.parent.mkdir(parents=True, exist_ok=True)
                    if path != "docs/roadmap/README.md" or case not in ("added_roadmap", "source_to_roadmap"):
                        file.write_text("baseline\n")
                git("add", ".")
                git("commit", "-qm", "baseline")
                base = git("rev-parse", "HEAD").strip()
                mutate(root)
                git("add", "-A")
                git("commit", "-qm", "candidate", "--allow-empty")
                head = git("rev-parse", "HEAD").strip()
                if case.startswith("source_to_"):
                    # A rename-aware, name-only diff can show just the document.
                    self.assertTrue(git("diff", "-M", "--name-status", base, head).startswith("R100\tSources/"))
                for ref, gate, native in (
                    ("feat/source", "source-smoke", "false"),
                    ("batch/2026-12-12-1", "build", "true"),
                ):
                    with self.subTest(ref=ref):
                        output = root / gate
                        result = subprocess.run([BASH32, "-c", script], cwd=root, text=True,
                            capture_output=True, env=dict(env, BASE_SHA="missing" if case == "missing_base" else base,
                                GITHUB_SHA=head, GITHUB_HEAD_REF=ref, GITHUB_OUTPUT=str(output), RUNNER_TEMP=str(root)))
                        if case == "missing_base":
                            self.assertNotEqual(result.returncode, 0, result.stderr)
                            self.assertFalse(output.exists(), "an absent base must not publish a scope")
                            continue
                        self.assertEqual(result.returncode, 0, result.stderr)
                        plan = dict(line.split("=", 1) for line in output.read_text().splitlines())
                        self.assertEqual(plan["gate"], gate)
                        self.assertNotIn("shards", plan)
                        self.assertEqual(plan["native-required"], native)

    def test_real_locale_refusals_reach_the_required_gate(self):
        workflow = read(".github/workflows/ci.yml")
        canon = step_script(workflow, "canon-locales",
                            "Verify pinned Apple corpus, citations and every declared locale")
        fan_in = step_script(workflow, "build", "Product validation must pass")
        source = read("Sources/LogicProMCP/Accessibility/AXLocalePolicy.swift")
        mutations = {
            "wrong_translation": ('"Ablage", "Bearbeiten", "Spur"',
                                  '"Datei", "Bearbeiten", "Spur"'),
            "missing_locale": ('("zh-TW", ["檔案", "編輯", "音軌"]),', ""),
        }
        for case, (old, new) in mutations.items():
            with self.subTest(case=case), tempfile.TemporaryDirectory() as directory:
                self.assertIn(old, source)
                root = pathlib.Path(directory)
                policy = root / "Menu.swift"
                policy.write_text(source.replace(old, new, 1))
                # Other validators are healthy producers in this isolated propagation test.
                # The failing producer executes the real guard against the mutated Swift file.
                runner = root / "python3"
                runner.write_text(f"#!{sys.executable}\nimport os,sys\n"
                    "if sys.argv[1] == 'Scripts/check-locale-detection-is-derived.py':\n"
                    f"    os.execv(sys.executable, [sys.executable, {os.path.join(REPO, 'Scripts/check-locale-detection-is-derived.py')!r}])\n")
                runner.chmod(0o755)
                result = subprocess.run(["bash", "-c", canon], cwd=REPO, text=True,
                    capture_output=True, env=dict(os.environ, PATH=directory + os.pathsep + os.environ["PATH"],
                                                 LPM_POLICY_SWIFT=str(policy)))
                self.assertNotEqual(result.returncode, 0, f"{case}: {result.stdout} {result.stderr}")
                self.assertIn("problem(s) with locale detection", result.stderr)
                result = subprocess.run(["bash", "-c", fan_in], text=True, capture_output=True,
                    env=dict(os.environ, SCOPE="success", CANON_LOCALES="failure",
                             LINUX_LISTING="success", NATIVE_LOGIC="success", VALIDATION="success", PRODUCT="success"))
                self.assertNotEqual(result.returncode, 0, "a failed locale gate reached required success")

    def test_required_fan_in_rejects_every_non_success_verification_result(self):
        script = step_script(read(".github/workflows/ci.yml"), "build", "Product validation must pass")
        healthy = dict(os.environ, SCOPE="success", CANON_LOCALES="success",
                       LINUX_LISTING="success", NATIVE_LOGIC="success", VALIDATION="success", PRODUCT="success")
        self.assertEqual(subprocess.run(["bash", "-c", script], env=healthy).returncode, 0)
        for field in ("SCOPE", "CANON_LOCALES", "LINUX_LISTING", "VALIDATION", "PRODUCT", "NATIVE_LOGIC"):
            for state in ("failure", "cancelled", "skipped", ""):
                with self.subTest(field=field, state=state):
                    result = subprocess.run(["bash", "-c", script], env=dict(healthy, **{field: state}))
                    self.assertNotEqual(result.returncode, 0)

    def _assert_release_candidate_suite_blocks(self, workflow):
        self.assertEqual(workflow_problems(workflow), [])
        script = step_script(workflow, "canon-locales",
                             "Mutation drives prove tampering, stale canon and wrong locale maps fail")
        fan_in = step_script(workflow, "build", "Product validation must pass")
        target = "Scripts/test_release_verify_candidate.py"
        with tempfile.TemporaryDirectory() as directory:
            root = pathlib.Path(directory)
            runner = root / "python3"
            # The unchanged producer suite drives the real verifier CLI. This probe isolates
            # wiring: only that producer's controlled nonzero may fail the actual shell step.
            runner.write_text(f"#!{sys.executable}\nimport os,sys\n"
                "with open(os.environ['TRACE'], 'a') as out: out.write(sys.argv[1] + '\\n')\n"
                f"if sys.argv[1] == {target!r}: sys.exit(int(os.environ['TARGET_EXIT']))\n")
            runner.chmod(0o755)
            for status in (0, 23):
                trace = root / str(status)
                result = subprocess.run(["bash", "-c", script], text=True, capture_output=True,
                    env=dict(os.environ, PATH=directory + os.pathsep + os.environ["PATH"],
                             TRACE=str(trace), TARGET_EXIT=str(status)))
                self.assertEqual(trace.read_text().splitlines().count(target), 1,
                                 "the required mutation step must invoke the release suite exactly once")
                self.assertEqual(result.returncode, status, result.stdout + result.stderr)
                gate = subprocess.run(["bash", "-c", fan_in], text=True, capture_output=True,
                    env=dict(os.environ, SCOPE="success",
                             CANON_LOCALES="failure" if result.returncode else "success",
                             LINUX_LISTING="success", NATIVE_LOGIC="success", VALIDATION="success", PRODUCT="success"))
                self.assertEqual(gate.returncode == 0, status == 0, gate.stdout + gate.stderr)

    def test_release_candidate_suite_runs_and_blocks_required_build(self):
        self._assert_release_candidate_suite_blocks(read(".github/workflows/ci.yml"))

    def test_release_candidate_suite_cannot_be_dropped_or_its_failure_tolerated(self):
        workflow = read(".github/workflows/ci.yml")
        target = "Scripts/test_release_verify_candidate.py"
        self.assertTrue(target in workflow, "required release suite invocation is absent")
        step = "      - name: Mutation drives prove tampering, stale canon and wrong locale maps fail\n"
        mutations = {
            "deleted": workflow.replace(target, "", 1),
            "commented": workflow.replace(target, "# " + target, 1),
            "failure_swallowed": workflow.replace('python3 "$test_file"',
                                                   'python3 "$test_file" || true', 1),
            "docs_condition": workflow.replace(step, step + "        if: needs.change-scope.outputs.mode != 'docs-only'\n", 1),
            "step_tolerates_failure": workflow.replace(step, step + "        continue-on-error: true\n", 1),
            "job_tolerates_failure": workflow.replace("  canon-locales:\n",
                                                       "  canon-locales:\n    continue-on-error: true\n", 1),
        }
        for case, mutated in mutations.items():
            with self.subTest(case=case), self.assertRaises(AssertionError):
                self._assert_release_candidate_suite_blocks(mutated)

    def test_real_labelset_proofs_reach_required_build(self):
        workflow = read(".github/workflows/ci.yml")
        canon = step_script(workflow, "canon-locales",
                            "Verify pinned Apple corpus, citations and every declared locale")
        fan_in = step_script(workflow, "build", "Product validation must pass")
        row_guard = "Scripts/check-new-labelsets-name-a-row.py"
        census_guard = "Scripts/check-labelset-census-only-shrinks.py"
        waiver_path = "docs/canon/LABELSETS-WITHOUT-A-ROW.json"
        census_path = "docs/canon/LABELSETS-WITHOUT-A-ROW-LEGACY.json"
        policy_path = os.path.join(REPO, "Sources/LogicProMCP/Accessibility/AXLocalePolicy.swift")
        cases = (("valid_composition", row_guard, None),
                 ("valid_census", census_guard, None),
                 ("wrong_composition_factor", row_guard, "template_values[de]"),
                 ("missing_composition_locale", row_guard, "missing locales ['es']"),
                 ("omitted_waiver", census_guard, "transportRecordArmExclusion"),
                 ("omitted_legacy", census_guard, "automationModeTrim"))
        for case, guard, diagnostic in cases:
            with self.subTest(case=case), tempfile.TemporaryDirectory() as directory:
                root = pathlib.Path(directory)
                waivers = json.loads(read(waiver_path))
                census = json.loads(read(census_path))
                if case == "wrong_composition_factor":
                    waivers["labelsets"]["showLibraryMenuItem"]["composed_from"]["template_values"]["de"] = "Wrong %@"
                elif case == "missing_composition_locale":
                    composition = waivers["labelsets"]["showLibraryMenuItem"]["composed_from"]
                    del composition["template_values"]["es"]
                    del composition["noun_values"]["es"]
                elif case == "omitted_waiver":
                    del waivers["labelsets"]["transportRecordArmExclusion"]
                elif case == "omitted_legacy":
                    del census["undeclared"]["automationModeTrim"]
                (root / "waivers.json").write_text(json.dumps(waivers))
                (root / "census.json").write_text(json.dumps(census))
                invoked = root / "invoked"
                # Isolate the producer under test; other commands are healthy. Both guards
                # execute their real main(), using the committed source/corpus and disposable
                # inputs. The row guard has no waiver-path environment seam, so only that
                # input path is redirected after loading it; no predicate/canon is replaced.
                runner = root / "python3"
                runner.write_text(f"#!{sys.executable}\nimport importlib.util,os,sys\n"
                    f"with open({str(invoked)!r}, 'a') as out: out.write(sys.argv[1] + '\\n')\n"
                    f"if sys.argv[1] == {row_guard!r}:\n"
                    f"    spec = importlib.util.spec_from_file_location('row_guard', {os.path.join(REPO, row_guard)!r})\n"
                    "    module = importlib.util.module_from_spec(spec)\n"
                    "    spec.loader.exec_module(module)\n"
                    "    module.WAIVERS = os.environ['LPM_LABELSET_WAIVERS']\n"
                    "    sys.exit(module.main())\n"
                    f"if sys.argv[1] == {census_guard!r}:\n"
                    f"    os.execv(sys.executable, [sys.executable, {os.path.join(REPO, census_guard)!r}])\n")
                runner.chmod(0o755)
                env = dict(os.environ, CI="true", PATH=directory + os.pathsep + os.environ["PATH"],
                           LPM_LABELSET_WAIVERS=str(root / "waivers.json"),
                           LPM_LABELSET_CENSUS=str(root / "census.json"),
                           LPM_LABELSET_BASE_JSON=os.path.join(REPO, census_path),
                           LPM_LABELSET_BASE_POLICY=policy_path)
                direct = subprocess.run([str(runner), guard], cwd=REPO, env=env,
                                        text=True, capture_output=True)
                expected = 1 if diagnostic else 0
                self.assertEqual(direct.returncode, expected, direct.stdout + direct.stderr)
                if diagnostic:
                    self.assertIn(diagnostic, direct.stderr)
                invoked.unlink()
                result = subprocess.run(["bash", "-c", canon], cwd=REPO, env=env,
                                        text=True, capture_output=True)
                self.assertEqual(result.returncode, expected, result.stdout + result.stderr)
                self.assertIn(guard, invoked.read_text().splitlines())
                if diagnostic:
                    self.assertIn(diagnostic, result.stderr)
                gate = subprocess.run(["bash", "-c", fan_in], text=True, capture_output=True,
                    env=dict(os.environ, SCOPE="success",
                             CANON_LOCALES="failure" if result.returncode else "success",
                             LINUX_LISTING="success", NATIVE_LOGIC="success", VALIDATION="success", PRODUCT="success"))
                self.assertEqual(gate.returncode, expected, gate.stdout + gate.stderr)

    def test_real_policy_coverage_guard_refuses_an_omitted_label_set(self):
        source = read("Sources/LogicProMCP/Accessibility/AXLocalePolicy.swift")
        block = re.search(r"static let allLabelSets: \[LabelSet\] = \[(.*?)\n    \]", source, re.S)
        self.assertIsNotNone(block)
        entry = re.search(r"^        [A-Za-z0-9_]+,\n", block.group(1), re.M).group()
        with tempfile.TemporaryDirectory() as directory:
            root = pathlib.Path(directory)
            script = root / "Scripts/check-locale-policy-coverage.py"
            script.parent.mkdir()
            shutil.copy2(os.path.join(REPO, "Scripts/check-locale-policy-coverage.py"), script)
            ledger = root / "docs/locale/ui-labels.json"
            ledger.parent.mkdir(parents=True)
            shutil.copy2(os.path.join(REPO, "docs/locale/ui-labels.json"), ledger)
            policy = root / "Sources/LogicProMCP/Accessibility/AXLocalePolicy.swift"
            policy.parent.mkdir(parents=True)
            policy.write_text(source)
            control = subprocess.run([sys.executable, str(script)], text=True, capture_output=True)
            self.assertEqual(control.returncode, 0, control.stdout + control.stderr)
            policy.write_text(source[:block.start(1)] + block.group(1).replace(entry, "", 1)
                              + source[block.end(1):])
            result = subprocess.run([sys.executable, str(script)], text=True, capture_output=True)
            self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
            self.assertIn("is missing 1", result.stdout)
            self.assertIn(entry.strip().rstrip(","), result.stdout)

    def test_docs_only_condition_is_detected(self):
        workflow = read(".github/workflows/ci.yml").replace(
            "  canon-locales:\n", "  canon-locales:\n    if: needs.change-scope.outputs.full-validation == 'true'\n", 1)
        self.assertIn("canon-locales is path-conditional", workflow_problems(workflow))

    def test_detaching_native_from_required_build_is_detected(self):
        workflow = read(".github/workflows/ci.yml").replace(
            "linux-listing, native-logic-e2e, product-validation", "linux-listing, product-validation", 1)
        self.assertIn("required build does not depend on native-logic-e2e",
                      workflow_problems(workflow))

    def test_native_status_can_only_follow_the_real_gate(self):
        wrapper = read("Scripts/ci-native-qualify.sh")
        qualifier = wrapper.index('bash "$TRUSTED_ROOT/Scripts/release-qualify.sh"')
        success = wrapper.index('post_status success "$receipt"')
        self.assertLess(qualifier, success)
        self.assertIn('test "$(cat "$work/runtime/candidate-sha.txt")" = "$SHA"', wrapper)
        self.assertIn('post_status failure "Exact artifact failed native Logic qualification"', wrapper)
        self.assertNotIn("LOGIC_PRO_MCP_RUN_LIVE_QA=0", wrapper)

    def run_validate_run(self, status, conclusion, mode):
        """Run the wrapper's own validate_run Python on a run document, up to the ended check."""
        wrapper = read("Scripts/ci-native-qualify.sh")
        start = wrapper.index("validate_run() {")
        body = wrapper[wrapper.index("<<'PY'\n", start) + len("<<'PY'\n"):]
        code = body[:body.index("\nPY\n")]
        with tempfile.TemporaryDirectory() as tmp:
            run_path = pathlib.Path(tmp, "run.json")
            run_path.write_text(json.dumps({
                "id": 7, "repository": {"full_name": "o/r"}, "event": "pull_request",
                "path": ".github/workflows/ci.yml", "run_attempt": 2,
                "status": status, "conclusion": conclusion}))
            return subprocess.run(
                [sys.executable, "-c", code, str(run_path), "a" * 40, "7", "o/r",
                 str(pathlib.Path(tmp, "attempt.txt")), tmp, "2", mode],
                text=True, capture_output=True, check=False)

    def test_a_run_that_ended_before_publishing_posts_nothing_a_rerun_could_consume(self):
        wrapper = read("Scripts/ci-native-qualify.sh")
        self.assertNotIn("allow-ended", wrapper)
        self.assertNotIn("re-run the native-logic-e2e job to consume it", wrapper)
        for status, conclusion in (("completed", "success"), ("completed", "cancelled")):
            result = self.run_validate_run(status, conclusion, "final")
            self.assertEqual(result.returncode, 75, result.stderr)
            self.assertIn("fresh attempt is needed", result.stderr)
            self.assertIn("native qualification must be repeated", result.stderr)
            self.assertNotIn("consume it", result.stderr + result.stdout)
        # The same document is refused at the start too, with the ordinary message.
        started = self.run_validate_run("completed", "success", "")
        self.assertNotEqual(started.returncode, 75)
        self.assertIn("requires an active non-cancelled run", started.stderr)
        # A run that is still in progress passes the ended check and fails only on a later one.
        active = self.run_validate_run("in_progress", None, "final")
        self.assertIn("exactly one pull request identity", active.stderr)
        # So does a run whose remaining jobs wait for a runner: GitHub reports it as queued
        # (seen on run 46143548361 on 2026-11-28), and it is alive at the start and at the end.
        for stage in ("", "final"):
            queued = self.run_validate_run("queued", None, stage)
            self.assertNotEqual(queued.returncode, 75, queued.stderr)
            self.assertNotIn("requires an active non-cancelled run", queued.stderr)
            self.assertIn("exactly one pull request identity", queued.stderr)
        # The ended exit never reaches the success post; it posts a failure that says why.
        ended_exit = wrapper.index('[ "$validate_status" -ne 75 ] || run_ended=1')
        self.assertLess(ended_exit, wrapper.index('post_status success "$receipt"'))
        self.assertIn("repeat it on a fresh attempt", wrapper)

    def run_publication_tail(self, cancel_at=None, fork=False):
        """Run the wrapper's real publication tail, validate_run and the fork pull request
        resolver with only the GitHub calls stubbed.

        The stubbed API reports an in-progress run until the request named by `cancel_at`
        ("artifacts" or "pulls"), which also cancels the run: the windows between the last
        artifact/job call, or the fork pull request lookup, and the success POST. With `fork` the
        run carries an empty `pull_requests` array, as the run of a fork pull request does, so
        its identity has to come from the pull request lookup.
        """
        wrapper = read("Scripts/ci-native-qualify.sh")
        function = wrapper[wrapper.index("validate_run() {"):]
        function = function[:function.index("\n}\n") + 3]
        resolver = wrapper[wrapper.index("lookup_fork_pull_request() {"):
                           wrapper.index('trusted_api GET "repos/$REPO/actions/runs/$RUN_ID" > "$work/run.json"')]
        tail = wrapper[wrapper.index('trusted_api GET "repos/$REPO/actions/runs/$RUN_ID/artifacts?per_page=100" \\\n  > "$work/artifacts-success.json"'):]
        tail = tail[:tail.index("trap - EXIT INT TERM")]
        with tempfile.TemporaryDirectory() as tmp:
            repo = pathlib.Path(tmp, "repo")
            repo.mkdir()
            git = lambda *args: subprocess.run(
                ["git", "-C", str(repo), "-c", "user.name=t", "-c", "user.email=t@example.invalid", *args],
                text=True, capture_output=True, check=True).stdout.strip()
            git("init", "-q", "-b", "main")
            git("commit", "-q", "--allow-empty", "-m", "base")
            base = git("rev-parse", "HEAD")
            git("checkout", "-q", "-b", "topic")
            git("commit", "-q", "--allow-empty", "-m", "head")
            head = git("rev-parse", "HEAD")
            git("checkout", "-q", "main")
            git("merge", "-q", "--no-ff", "-m", "merge", "topic")
            merge = git("rev-parse", "HEAD")
            pull = {"state": "open",
                    "head": {"sha": head, "repo": {"full_name": "fork/r"}},
                    "base": {"sha": base, "ref": "main", "repo": {"full_name": "o/r",
                                                                    "url": "https://api.github.com/repos/o/r"}}}
            run = {
                "id": 7, "repository": {"full_name": "o/r"}, "event": "pull_request",
                "path": ".github/workflows/ci.yml", "run_attempt": 2, "head_sha": head,
                "status": "in_progress", "conclusion": None,
                "pull_requests": [] if fork else [pull],
                "head_repository": {"full_name": "fork/r", "owner": {"login": "fork"}},
                "head_branch": "topic",
            }
            work = pathlib.Path(tmp, "work")
            work.mkdir()
            (work / "active.json").write_text(json.dumps(run))
            (work / "run-raw.json").write_text(json.dumps(run))
            (work / "pulls-response.json").write_text(json.dumps([pull]))
            (work / "cancelled.json").write_text(json.dumps(
                dict(run, status="completed", conclusion="cancelled")))
            (work / "artifact.json").write_text('{"id": 1}\n')
            harness = f"""set -euo pipefail
SHA={merge} RUN_ID=7 REPO=o/r CANDIDATE_ROOT={repo} work={work}
run_attempt=2 artifact_attempt=2 receipt=receipt target_url=target run_ended=0 reuse_only=0 policy=cancel succeeded=0 CANCEL_AT={cancel_at or "none"}
trusted_api() {{
  echo "$2" >> "$work/calls"
  case "$2" in
    */artifacts*) [ "$CANCEL_AT" != artifacts ] || touch "$work/cancelled" ;;
    "repos/$REPO/pulls?"*)
      [ "$CANCEL_AT" != pulls ] || touch "$work/cancelled"
      cat "$work/pulls-response.json" ;;
    "repos/$REPO/actions/runs/$RUN_ID")
      if [ -e "$work/cancelled" ]; then cat "$work/cancelled.json"; else cat "$work/active.json"; fi ;;
  esac
}}
{resolver}
fetch_run_jobs() {{ :; }}
select_artifact_attempt() {{ echo 2; }}
validate_artifacts() {{ echo '{{"id": 1}}' > "$3"; }}
post_status() {{ echo "$1" >> "$work/posts"; echo '{{}}' > "$work/status-ack.json"; }}
proof() {{ return 1; }}
success_already_published() {{ :; }}
{function}
{tail}
echo REACHED_THE_END_OF_THE_TAIL
"""
            result = subprocess.run(["bash", "-c", harness], text=True, capture_output=True, check=False)
            posts = (work / "posts").read_text().split() if (work / "posts").exists() else []
            calls = (work / "calls").read_text().split()
            return result, posts, calls

    def test_cancellation_during_the_artifact_refresh_posts_no_success(self):
        # Control: the run is alive for the whole tail, so success is posted, after the last
        # artifact call and following one more liveness read.
        alive, posts, calls = self.run_publication_tail()
        self.assertEqual(alive.returncode, 0, alive.stderr)
        self.assertEqual(posts, ["success"])
        self.assertEqual(calls[-1], "repos/o/r/actions/runs/7")
        self.assertTrue(calls[-2].startswith("repos/o/r/actions/runs/7/artifacts"), calls)
        # The run is cancelled while the artifacts are read again: nothing is posted as success
        # and the caller is told the attempt ended (75), which posts the failure naming why.
        cancelled, posts, calls = self.run_publication_tail(cancel_at="artifacts")
        self.assertEqual(cancelled.returncode, 75, cancelled.stdout + cancelled.stderr)
        self.assertEqual(posts, [])
        self.assertNotIn("REACHED_THE_END_OF_THE_TAIL", cancelled.stdout)
        self.assertIn("fresh attempt is needed", cancelled.stderr)
        self.assertEqual(calls[-1], "repos/o/r/actions/runs/7")

    def test_fork_identity_is_resolved_before_the_final_liveness_read(self):
        # A fork pull request run has no pull request in its run document, so the real resolver
        # makes one more API call. It runs here, not stubbed out of the path, and the liveness
        # read is still the last call before the success POST.
        alive, posts, calls = self.run_publication_tail(fork=True)
        self.assertEqual(alive.returncode, 0, alive.stderr)
        self.assertEqual(posts, ["success"])
        lookups = [index for index, call in enumerate(calls) if call.startswith("repos/o/r/pulls?")]
        self.assertEqual(len(lookups), 1, calls)
        self.assertEqual(calls[-1], "repos/o/r/actions/runs/7")
        self.assertEqual(lookups[0], len(calls) - 2, calls)
        # Cancelled while the pull request is looked up: the read after it sees the end.
        cancelled, posts, calls = self.run_publication_tail(cancel_at="pulls", fork=True)
        self.assertEqual(cancelled.returncode, 75, cancelled.stdout + cancelled.stderr)
        self.assertEqual(posts, [])
        self.assertNotIn("REACHED_THE_END_OF_THE_TAIL", cancelled.stdout)
        self.assertIn("fresh attempt is needed", cancelled.stderr)
        self.assertEqual(calls[-1], "repos/o/r/actions/runs/7")
        # Cancelled while the artifacts are read again: also caught on the fork branch.
        cancelled, posts, calls = self.run_publication_tail(cancel_at="artifacts", fork=True)
        self.assertEqual(cancelled.returncode, 75, cancelled.stdout + cancelled.stderr)
        self.assertEqual(posts, [])

    def test_no_api_call_follows_the_final_liveness_read(self):
        wrapper = read("Scripts/ci-native-qualify.sh")
        tail = wrapper[wrapper.index('> "$work/artifacts-success.json"'):wrapper.index('post_status success "$receipt"')]
        read_run = tail.index('trusted_api GET "repos/$REPO/actions/runs/$RUN_ID" > "$work/run-success.json"')
        self.assertLess(tail.index("lookup_fork_pull_request"), read_run)
        self.assertEqual(tail[read_run:].count("trusted_api"), 1)
        self.assertNotIn("lookup_fork_pull_request", tail[read_run:])

    def test_native_candidate_binds_the_run_base_and_head(self):
        wrapper = read("Scripts/ci-native-qualify.sh")
        self.assertIn('run.get("head_sha") != head_sha', wrapper)
        self.assertIn('parents != [base_sha, head_sha]', wrapper)
        self.assertNotIn('run.get("head_sha") != expected_sha', wrapper)

    def test_native_host_separates_trust_from_candidate(self):
        wrapper = read("Scripts/ci-native-qualify.sh")
        self.assertIn('require_release_origin "$TRUSTED_ROOT"', wrapper)
        self.assertIn('require_release_origin "$CANDIDATE_ROOT"', wrapper)
        self.assertIn('["git", "-C", sys.argv[6], "show"', wrapper)
        self.assertIn('rev-parse origin/main', wrapper)
        self.assertIn('"$TRUSTED_ROOT/Scripts/release-qualify.sh"', wrapper)
        self.assertIn('${LOGIC_NATIVE_STATUS_TOKEN+x}', wrapper)
        self.assertIn('if ! IFS= read -r status_token || [ -z "$status_token" ]; then', wrapper)
        self.assertNotIn('GH_TOKEN="$status_token"', wrapper)
        self.assertIn('env -u GH_TOKEN -u GITHUB_TOKEN -u LOGIC_NATIVE_STATUS_TOKEN -u status_token', wrapper)
        self.assertIn('"$work/runtime/LogicProMCP" "$CANDIDATE_ROOT" < /dev/null', wrapper)

    def test_required_job_accepts_only_the_trusted_status_publisher(self):
        workflow = read(".github/workflows/ci.yml")
        native = job_body(workflow, "native-logic-e2e") or ""
        self.assertIn("actions: read", native)
        self.assertIn('creator.get("login") != "MongLong0214"', native)
        self.assertIn('creator.get("id") != 97578200', native)

    def test_native_receipt_binds_run_attempt_and_current_artifact_bytes(self):
        wrapper = read("Scripts/ci-native-qualify.sh")
        workflow = read(".github/workflows/ci.yml")
        native = job_body(workflow, "native-logic-e2e") or ""
        for required in ("run_attempt", "artifact_id", "artifact_digest", "runtime.zip"):
            self.assertIn(required, wrapper)
        for required in ("EXPECTED_ATTEMPT", 'artifact.get("id")',
                         'artifact.get("digest")', "Native PASS a=",
                         "release-runtime-{run_id}-{artifact_attempt}"):
            self.assertIn(required, native)

    def test_run_attempt_artifact_binding_cannot_be_removed_silently(self):
        workflow = read(".github/workflows/ci.yml").replace(
            "release-runtime-${{ github.run_id }}-${{ github.run_attempt }}",
            "release-runtime-${{ github.run_id }}")
        problems = workflow_problems(workflow)
        self.assertIn("release artifact is not bound to the run attempt", problems)
        self.assertIn("release-build does not publish its artifact name as a job output", problems)

    def test_shards_cannot_go_back_to_naming_the_artifact_by_their_own_attempt(self):
        # The failure this guards: after `gh run rerun --failed` release-build is not run again, so
        # no artifact named for the new attempt exists and every shard failed in about 30 seconds.
        workflow = read(".github/workflows/ci.yml").replace(
            "name: ${{ needs.release-build.outputs.runtime-artifact }}",
            "name: release-runtime-${{ github.run_id }}-${{ github.run_attempt }}")
        problems = workflow_problems(workflow)
        self.assertIn("test shards do not download the artifact named by release-build", problems)
        self.assertIn("test shards rebuild the artifact name from their own run attempt", problems)

    def test_shards_download_what_release_build_published_whichever_attempt_ran_it(self):
        workflow = read(".github/workflows/ci.yml")
        release = job_body(workflow, "release-build") or ""
        shards = job_body(workflow, "test-build") or ""
        # One name expression, evaluated in the attempt that ran release-build, feeds both the
        # upload and the job output the shards read.
        self.assertEqual(release.count("release-runtime-${{ github.run_id }}-${{ github.run_attempt }}"), 2)
        self.assertIn("runtime-artifact: release-runtime-${{ github.run_id }}-${{ github.run_attempt }}",
                      release)
        self.assertIn("name: release-runtime-${{ github.run_id }}-${{ github.run_attempt }}", release)
        self.assertEqual(shards.count("needs.release-build.outputs.runtime-artifact"), 2)
        self.assertNotIn("github.run_attempt", shards.split("Check the release executable artifact name")[1])

    def test_a_delayed_retry_can_still_read_all_producer_artifacts(self):
        workflow = read(".github/workflows/ci.yml")
        uploads = [block for block in re.split(r"^      - ", workflow, flags=re.M)
                   if "uses: actions/upload-artifact@" in block]
        for prefix in ("release-runtime-", "listing-macos-", "listing-debug-", "test-runtime-", "test-shard-results-"):
            with self.subTest(input=prefix):
                transfer, = [block for block in uploads if "          name: " + prefix in block]
                days = int(re.search(r"^          retention-days: (\d+)$", transfer, re.M).group(1))
                self.assertGreater(days, 30, f"{prefix} can expire while a failed-only rerun is still queued")

    def test_linux_listing_uses_the_producing_attempt_and_blocks_required_success(self):
        workflow = read(".github/workflows/ci.yml")
        compare = step_script(workflow, "linux-listing", "Diff the listing against the macOS server's")
        with tempfile.TemporaryDirectory() as directory:
            root = pathlib.Path(directory)
            (root / "listing").mkdir()
            (root / "Scripts").mkdir()
            (root / "Scripts/listing_snapshot.py").write_text('print("snapshot")')
            # Only stub package installation. Execute the real build output comparison.
            (root / "apt-get").write_text("#!/bin/sh\nexit 0\n")
            (root / "apt-get").chmod(0o755)
            snapshot = root / "listing/macos.json"
            for content in (None, "different\n", "snapshot\n"):
                if content is not None:
                    snapshot.write_text(content)
                result = subprocess.run([BASH32, "-c", compare], cwd=root, capture_output=True,
                                        env=dict(os.environ, RUNNER_TEMP=directory, PATH=directory + ":" + os.environ["PATH"]))
                self.assertEqual(result.returncode == 0, content == "snapshot\n", result.stderr)
        check = step_script(workflow, "linux-listing", "Check the macOS listing artifact name")
        for gate, kind in (("build", "macos"), ("source-smoke", "debug")):
            for name in ("listing-macos-123-1", "listing-macos-123-2", "", "listing-macos-124-1",
                         "listing-macos-123-3", "listing-macos-123-01", "release-runtime-123-1",
                         "listing-debug-123-1", "listing-debug-123-2", "listing-debug-123-3"):
                result = subprocess.run([BASH32, "-c", check], capture_output=True,
                                        env=dict(os.environ, GITHUB_RUN_ID="123", GITHUB_RUN_ATTEMPT="2",
                                                 GATE=gate, LISTING_ARTIFACT=name))
                self.assertEqual(result.returncode == 0, name in (
                    f"listing-{kind}-123-1", f"listing-{kind}-123-2"), (gate, name))
        for old, new in (
            ("name: ${{ needs.release-build.outputs.listing-artifact || needs.test-build.outputs.listing-artifact }}",
             "name: listing-macos-${{ github.run_id }}-${{ github.run_attempt }}"),
            ("canon-locales, linux-listing, native-logic-e2e", "canon-locales, native-logic-e2e"),
            ('test "$LINUX_LISTING" = success', "true"),
        ):
            self.assertTrue(workflow_problems(workflow.replace(old, new)), old)

    def run_artifact_name_check(self, name, run_id="123", attempt="2"):
        script = step_script(read(".github/workflows/ci.yml"), "test-build",
                             "Check the release executable artifact name")
        return subprocess.run(
            [BASH32, "-c", script],
            env={"PATH": os.environ["PATH"], "RUNTIME_ARTIFACT": name,
                 "GITHUB_RUN_ID": run_id, "GITHUB_RUN_ATTEMPT": attempt},
            text=True, capture_output=True, check=False)

    def test_failed_only_rerun_shards_accept_the_artifact_an_earlier_attempt_uploaded(self):
        if not os.path.exists(BASH32):
            self.skipTest("no /bin/bash")
        # Attempt 2 of run 123, release-build carried over from attempt 1: its output names -1.
        self.assertEqual(self.run_artifact_name_check("release-runtime-123-1").returncode, 0)
        # A full rerun runs release-build again in this attempt.
        self.assertEqual(self.run_artifact_name_check("release-runtime-123-2").returncode, 0)
        self.assertEqual(self.run_artifact_name_check("release-runtime-123-1", attempt="1").returncode, 0)
        self.assertEqual(self.run_artifact_name_check("release-runtime-123-9", attempt="10").returncode, 0)

    def test_shards_refuse_a_name_that_is_not_this_runs_earlier_or_current_artifact(self):
        if not os.path.exists(BASH32):
            self.skipTest("no /bin/bash")
        for name in ("",                                  # would download every artifact of the run
                     "release-runtime-123-3",             # an attempt that has not happened yet
                     "release-runtime-124-1",             # another run
                     "release-runtime-1234-1",
                     "release-runtime-123-0",
                     "release-runtime-123-01",
                     "release-runtime-123-",
                     "release-runtime-123",               # the pre-attempt name
                     "release-runtime-123-1-similar",
                     "xrelease-runtime-123-1",
                     "test-runtime-123",
                     "release-runtime-123-1\nrelease-runtime-123-2"):
            result = self.run_artifact_name_check(name)
            self.assertNotEqual(result.returncode, 0, repr(name))

    def test_replaced_artifact_binding_cannot_be_removed_silently(self):
        workflow = read(".github/workflows/ci.yml").replace(
            'artifact.get("digest")', 'None', 1)
        self.assertIn('native job does not bind artifact.get("digest")',
                      workflow_problems(workflow))

    def test_combined_status_sha_binding_cannot_be_removed_silently(self):
        workflow = read(".github/workflows/ci.yml").replace(
            'status_response.get("sha")', 'None', 1)
        self.assertIn('native job does not bind status_response.get("sha")',
                      workflow_problems(workflow))

    def test_combined_status_accepts_a_realistic_row_without_sha(self):
        sha = "a" * 40
        run_id = "123"
        attempt = "2"
        digest = "b" * 64
        target = f"https://github.com/MongLong0214/logic-pro-mcp/actions/runs/{run_id}/attempts/{attempt}"
        receipt = f"Native PASS a={attempt} id=42 d={digest}"
        status = {
            "sha": sha,
        }
        status_pages = [[{
                "context": "logic-native-e2e",
                "target_url": target,
                "state": "success",
                "description": receipt,
                "creator": {"login": "MongLong0214", "id": 97578200},
        }]]
        artifacts = {"artifacts": [{
            "name": f"release-runtime-{run_id}-{attempt}",
            "expired": False,
            "id": 42,
            "digest": f"sha256:{digest}",
        }]}
        with tempfile.TemporaryDirectory() as directory:
            status_path = os.path.join(directory, "status.json")
            status_pages_path = os.path.join(directory, "status-pages.json")
            artifacts_path = os.path.join(directory, "artifacts.json")
            jobs_path = os.path.join(directory, "jobs.json")
            with open(status_path, "w", encoding="utf-8") as handle:
                json.dump(status, handle)
            with open(status_pages_path, "w", encoding="utf-8") as handle:
                json.dump(status_pages, handle)
            with open(artifacts_path, "w", encoding="utf-8") as handle:
                json.dump(artifacts, handle)
            with open(jobs_path, "w", encoding="utf-8") as handle:
                json.dump(release_jobs_pages((2, 2, "success")), handle)
            result = subprocess.run(
                ["python3", "-", status_path, status_pages_path, artifacts_path,
                 sha, target, attempt, run_id, jobs_path, write_attempt(directory, attempt)],
                input=native_consumer_script(read(".github/workflows/ci.yml")),
                text=True,
                capture_output=True,
                check=False,
            )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("Current run-attempt artifact passed native Logic qualification", result.stdout)

    def run_native_consumer(self, rows, release_jobs=((2, 2, "success"),), artifact_attempts=(2,),
                            receipt_id=42, attempt="2"):
        """Run the consumer as attempt 2 (or `attempt`). `release_jobs` is the (run_attempt, origin_attempt, conclusion) of every
        release-build job the jobs API lists; `artifact_attempts` the attempts that have an artifact."""
        sha, run_id, digest = "a" * 40, "123", "b" * 64
        target = f"https://github.com/MongLong0214/logic-pro-mcp/actions/runs/{run_id}/attempts/{attempt}"
        artifacts = {"artifacts": [{"name": f"release-runtime-{run_id}-{a}",
                                    "expired": False, "id": 40 + a, "digest": f"sha256:{digest}"}
                                   for a in artifact_attempts]}
        creator = {"login": "MongLong0214", "id": 97578200}
        pages = [[{"context": "logic-native-e2e", "creator": creator,
                   "target_url": target.replace(f"/attempts/{attempt}", f"/attempts/{a}") if a else target,
                   "state": state, "description": f"Native PASS a={a or attempt} id={receipt_id} d={digest}"}
                  for a, state in rows]]
        with tempfile.TemporaryDirectory() as directory:
            paths = [os.path.join(directory, name) for name in ("s.json", "p.json", "a.json", "j.json")]
            for path, body in zip(paths, ({"sha": sha}, pages, artifacts,
                                          release_jobs_pages(*release_jobs))):
                with open(path, "w", encoding="utf-8") as handle:
                    json.dump(body, handle)
            return subprocess.run(
                ["python3", "-", *paths[:3], sha, target, attempt, run_id, paths[3],
                 write_attempt(directory, attempt)],
                input=native_consumer_script(read(".github/workflows/ci.yml")),
                text=True, capture_output=True, check=False)

    def test_native_deferral_cannot_suppress_qualification_failure(self):
        def check(workflow):
            scope = job_body(workflow, "change-scope")
            self.assertIn("      - name: Native candidate ${{ github.sha }}\n"
                          "        if: ${{ steps.scope.outputs.native-required == 'true' && github.event.pull_request.head.repo.full_name == 'MongLong0214/logic-pro-mcp' && github.head_ref != '' && !startsWith(github.head_ref, 'batch/') }}", scope)
            native = job_body(workflow, "native-logic-e2e")
            self.assertNotRegex(native, r"(?m)^\s+continue-on-error:")
            self.assertIn("""      - name: Require successful exact-artifact native Logic qualification
        id: qualify
        if: ${{ needs.change-scope.outputs.native-required != 'false' }}""", native)
            self.assertIn("""      - name: 'Record native #${{ github.event.pull_request.number }} ${{ steps.qualify.outputs.deferred }}'
        if: ${{ failure() && steps.qualify.outputs.deferred != '' }}""", native)

        workflow = read(".github/workflows/ci.yml")
        check(workflow)
        for before, after in (
                ("        id: qualify", "        id: qualify\n        continue-on-error: true"),
                ("        if: ${{ needs.change-scope.outputs.native-required != 'false' }}", "        if: false"),
                ("      - name: 'Record native ", "      - name: 'Omitted "),
                (" && !startsWith(github.head_ref, 'batch/')", ""),
                (" && github.event.pull_request.head.repo.full_name == 'MongLong0214/logic-pro-mcp'", "")):
            with self.subTest(mutation=after + before):
                with self.assertRaises(AssertionError):
                    check(workflow.replace(before, after))

    def test_driver_admits_and_withdraws_the_exact_source_without_granting_a_pass(self):
        from native_deferral import NativeDeferral
        handoff = NativeDeferral(41, "a" * 40, 123, 2, 65, "c" * 40)
        actor = {"login": "MongLong0214", "id": 97578200}
        rows = [{**handoff.status(False), "state": "failure", "target_url": handoff.target[:-1] + "1"}]
        def current(source):
            self.assertEqual(source, handoff.source)
            return handoff.run, handoff.attempt
        def history(sha):
            self.assertEqual(sha, "a" * 40)
            return rows
        def publish(sha, status):
            self.assertEqual(sha, "a" * 40)
            self.assertIn(status["state"], ("pending", "error"))
            rows.insert(0, dict(status, creator=actor))

        self.assertFalse(handoff.update(history, publish, withdraw=True, current_attempt=current))
        self.assertTrue(handoff.update(history, publish, current_attempt=current))
        self.assertTrue(handoff.update(history, publish, current_attempt=current))
        self.assertEqual(len(rows), 2)
        result, output = self.native_wait(marker=rows[0]["description"], state=rows[0]["state"])
        self.assertEqual(result.returncode, 4, result.stderr)
        self.assertEqual(output, "deferred=" + handoff.outcome + "\n")
        for state in ("success", "failure"):
            newer = dict(rows[0], state=state, target_url=handoff.target[:-1] + "3")
            rows.insert(0, newer)
            self.assertFalse(handoff.update(history, publish, withdraw=True, current_attempt=current))
            self.assertIs(rows.pop(0), newer)
        self.assertFalse(handoff.update(history, publish, withdraw=True, current_attempt=lambda n: (123, 3)))
        self.assertFalse(handoff.update(history, publish, withdraw=True, current_attempt=lambda n: (124, 2)))
        self.assertEqual(len(rows), 2)
        self.assertTrue(handoff.update(history, publish, withdraw=True, current_attempt=current))
        self.assertTrue(handoff.update(history, publish, withdraw=True, current_attempt=current))
        self.assertEqual(len(rows), 3)
        self.assertEqual(self.native_wait(newer=rows[0])[0].returncode, 98)
        for state in ("success", "pending", "failure", "error"):
            rows[0].update(state=state, description="Native qualification")
            self.assertFalse(handoff.update(history, publish, current_attempt=current))
            self.assertFalse(handoff.update(history, publish, withdraw=True, current_attempt=current))
        rows[0] = dict(handoff.status(False), creator={**actor, "id": 7})
        self.assertFalse(handoff.update(history, publish, withdraw=True, current_attempt=current))
        self.assertEqual(len(rows), 3)
        with self.assertRaises(RuntimeError):
            handoff.update(lambda sha: [], lambda sha, status: None, current_attempt=current)

    def test_train_admission_reads_current_attempt_when_only_post_is_guarded(self):
        from native_deferral import NativeDeferral
        from unittest.mock import patch
        handoff = NativeDeferral(41, "a"*40, 123, 2, 65, "c"*40)
        run = dict(id=123, run_attempt=2, status="in_progress", event="pull_request",
                   path=".github/workflows/ci.yml", pull_requests=[dict(number=41)])
        rows = []
        def post(sha, fields):
            rows.insert(0, dict(fields, creator=dict(login="MongLong0214", id=97578200)))
        with tempfile.TemporaryDirectory() as tmp, patch("pwd.getpwuid") as user, patch("subprocess.check_output") as api:
            user.return_value.pw_dir = tmp
            api.return_value = json.dumps(dict(run, run_attempt=3))
            self.assertFalse(handoff.update(lambda sha: rows, self.fail))
            api.return_value = json.dumps(run)
            self.assertTrue(handoff.update(lambda sha: rows, post))
            self.assertEqual(rows[0]["state"], "error")

    def test_controller_journals_require_drop_and_unattended_paths(self):
        from native_deferral import NativeDeferral
        from unittest.mock import patch
        with patch.object(sys, "path", [os.path.join(REPO, "Scripts/livekit"), *sys.path]):
            import probe_1403 as probe
        h = NativeDeferral(41, "a"*40, 123, 2, 65, "c"*40)
        source, other = dict(n=41, head="b"*40), dict(n=42, head="d"*40)
        old = dict(pr=65, members=[source, other], handoffs={"41": vars(h)}, expected=[1, 1, h.merge],
                   failure="red", stage="done", todo=[dict(members=[other]), dict(members=[source])])
        new = dict(pr=66, members=[other], stage="done", merged="e"*40)
        exhausted = dict(pr=67, members=[source], failed=[source], failure="red", stage="done")
        probe.check_drop(old, new, h, source["head"])
        for member in (source, dict(n=43, head=source["head"]), dict(n=41, head="f"*40)):
            with self.assertRaises(ValueError):
                probe.check_drop(old, dict(new, members=[other, member]), h, source["head"])
        with self.assertRaises(ValueError):
            probe.check_continuation(old, new, exhausted)
        for record in (old, new, exhausted):
            record.update(human_dependent_transitions=0, human_intervention_requests=0)
        probe.check_continuation(old, new, exhausted)
        for change in (dict(approval_offset=0), dict(human_intervention_requests=1),
                       dict(human_dependent_transitions=1), dict(stage="awaiting-go")):
            with self.assertRaises(ValueError):
                probe.check_continuation(old, dict(new, **change), exhausted)
        with self.assertRaises(ValueError):
            probe.check_continuation(old, new, dict(exhausted, failed=[]))

    def test_stale_admission_cannot_cover_a_newer_attempt(self):
        from native_deferral import NativeDeferral
        handoff = NativeDeferral(41, "a" * 40, 123, 2, 65, "c" * 40)
        from unittest.mock import patch
        with tempfile.TemporaryDirectory() as tmp, patch("pwd.getpwuid") as user, patch("subprocess.check_output", return_value=b"{}"):
            user.return_value.pw_dir = tmp
            self.assertFalse(handoff.update(lambda sha: [], self.fail))
        for attempt in (None, (123, 3), (124, 2)):
            self.assertFalse(handoff.update(lambda sha: [], self.fail, current_attempt=lambda source: attempt))
        newer = dict(handoff.status(False), state="success", target_url=handoff.target[:-1] + "3")
        self.assertFalse(handoff.update(lambda sha: [newer], self.fail, current_attempt=lambda source: (123, 2)))

    def test_drop_can_only_retry_a_confirmed_deferred_source(self):
        from native_deferral import NativeDeferral, source_candidate
        handoff = NativeDeferral(41, "a" * 40, 123, 2, 65, "c" * 40)
        def step(name, conclusion="success"):
            return dict(name=name, conclusion=conclusion)
        jobs = {name: step(name) for name in ("canon-locales", "linux-listing", "release-build", "product-validation")}
        jobs["change-scope"] = dict(conclusion="success", steps=[step("Native candidate " + handoff.candidate)])
        jobs["native-logic-e2e"] = dict(conclusion="failure", steps=[
            step("Require successful exact-artifact native Logic qualification", "failure"),
            step("Record native #41 " + handoff.outcome)])
        jobs["build"] = dict(conclusion="failure", steps=[step("Product validation must pass", "failure")])
        for job in jobs.values():
            job.update(run_id=123, run_attempt=2)
        self.assertTrue(handoff.only_deferred(jobs))
        for other in ((41, 123, 3), (41, 124, 2), (42, 123, 2)):
            source, run, attempt = other
            with self.subTest(other=other):
                stale = NativeDeferral(source, handoff.candidate, run, attempt, 65, handoff.merge)
                self.assertFalse(stale.only_deferred(jobs))
        for job in ("native-logic-e2e", "build"):
            for key in ("run_id", "run_attempt"):
                mixed = {**jobs, job: {**jobs[job], key: 1}}
                self.assertFalse(handoff.only_deferred(mixed))
        for name in jobs:
            self.assertFalse(handoff.only_deferred({k: v for k, v in jobs.items() if k != name}))
        self.assertFalse(handoff.only_deferred({**jobs, "other": step("other", "failure")}))
        jobs["native-logic-e2e"]["steps"][-1]["conclusion"] = "skipped"
        self.assertFalse(handoff.only_deferred(jobs))
        jobs["change-scope"]["steps"][0]["conclusion"] = "skipped"
        self.assertIsNone(source_candidate(jobs))
        for n, sha in ((41, "c" * 40), (65, "a" * 40), (0, "c" * 40), (65, "c" * 39)):
            with self.assertRaises(ValueError):
                NativeDeferral(41, handoff.candidate, 123, 2, n, sha)

    def native_wait(self, *, number="41", ref="feat/source", repo="MongLong0214/logic-pro-mcp",
                    marker=None, actor=97578200, state="error", attempt="2", newer=None, status_sha=None, missing=False):
        """Run the workflow's actual poll loop; neither the network nor a real sleep is allowed."""
        sha, run_id = "a" * 40, "123"
        target = f"https://github.com/MongLong0214/logic-pro-mcp/actions/runs/{run_id}/attempts/2"
        row = {"context": "logic-native-e2e", "creator": {"login": "MongLong0214", "id": actor},
               "target_url": target.replace("attempts/2", "attempts/" + attempt), "state": state,
               "description": marker or "Native #41 deferred to integration #65 at " + "c" * 40}
        rows = [row] if newer is None else [{**row, **newer}, row]
        runtime = {"name": "release-runtime-123-1", "expired": False, "id": 41, "digest": "sha256:" + "d" * 64}
        workflow = read(".github/workflows/ci.yml")
        command = step_script(workflow, "native-logic-e2e", "Require successful exact-artifact native Logic qualification")
        with tempfile.TemporaryDirectory() as directory:
            root = pathlib.Path(directory)
            write_attempt(directory, 2)
            for name, body in (("combined", {"sha": status_sha or sha}), ("statuses", [[]] if missing else [rows]), ("artifacts", {"artifacts": [runtime]}),
                               ("jobs", release_jobs_pages((1, 1, "success"), (2, 1, "success")))):
                (root / name).write_text(json.dumps(body))
            fake = r"""
                gh() {
                  case "$*" in
                    */status\?*) cat combined ;;
                    */statuses\?*) cat statuses ;;
                    */artifacts\?*) cat artifacts ;;
                    */jobs\?*) cat jobs ;;
                    */attempts/2) cat attempt.json ;;
                    *) exit 97 ;;
                  esac
                }
                sleep() { exit 98; }
            """
            output = root / "output"
            output.touch()
            env = dict(os.environ, GITHUB_REPOSITORY="MongLong0214/logic-pro-mcp",
                       SOURCE_PR=number, SOURCE_REPO=repo, GITHUB_HEAD_REF=ref,
                       RUNNER_TEMP=directory, GITHUB_OUTPUT=str(output), NATIVE_WAIT_MINUTES="180",
                       RELEASE_BUILD="success", PRODUCT_VALIDATION="success", EXPECTED_SHA=sha,
                       EXPECTED_ATTEMPT="2", EXPECTED_TARGET=target, RUN_ID=run_id)
            result = subprocess.run(["bash", "-c", fake + command], env=env, cwd=directory,
                                    timeout=10, capture_output=True, text=True)
            return result, output.read_text()

    def test_deferred_source_stops_without_passing_native_or_build(self):
        result, output = self.native_wait()
        self.assertEqual(result.returncode, 4, result.stderr)
        self.assertIn("::notice", result.stdout)
        message = "deferred to integration #65 at " + "c" * 40
        self.assertIn(message, result.stdout)
        self.assertEqual(output, "deferred=" + message + "\n")
        workflow = read(".github/workflows/ci.yml")
        gate = step_script(workflow, "build", "Product validation must pass")
        for native in ("failure", "skipped", "cancelled", "deferred", "success"):
            env = dict(os.environ, SCOPE="success", CANON_LOCALES="success", LINUX_LISTING="success",
                       NATIVE_LOGIC=native, VALIDATION="success", PRODUCT="success")
            build = subprocess.run(["bash", "-c", gate], env=env)
            self.assertEqual(build.returncode == 0, native == "success")

    def test_deferral_is_limited_to_this_owner_source_and_attempt(self):
        for change in (dict(number="65"), dict(number="40"), dict(actor=123),
                       dict(ref="batch/2026-12-12-1"), dict(repo="fork/logic-pro-mcp"),
                       dict(state="success"), dict(state="failure"),
                       dict(marker="Native #41 deferred to integration #41 at " + "c" * 40),
                       dict(marker="Native #41 deferred to integration #65 at " + "a" * 40),
                       dict(marker="Native #41 deferred to integration #65 at " + "c" * 39),
                       dict(marker="Native #41 deferred to integration #65 at " + "c" * 40 + "\nextra")):
            with self.subTest(change=change):
                result, output = self.native_wait(**change)
                self.assertEqual(result.returncode, 1, result.stderr)
                self.assertFalse(output)
        for change in (dict(attempt="1"), dict(newer={"state": "pending", "description": "Individual native required"})):
            result, output = self.native_wait(**change)
            self.assertEqual(result.returncode, 98, result.stderr)
            self.assertFalse(output)
        result, output = self.native_wait(newer={
            "state": "success", "description": "Native PASS a=2 id=41 d=" + "d" * 64})
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertFalse(output)

    def test_integration_requires_its_own_native_receipt(self):
        batch = dict(ref="batch/2026-12-12-1", number="65", state="success",
                     marker="Native PASS a=2 id=41 d=" + "d" * 64)
        for change, expected in (({}, 0), (dict(missing=True), 98), (dict(status_sha="b" * 40), 1),
                                 (dict(actor=123), 1), (dict(attempt="1"), 98)):
            with self.subTest(change=change):
                result, output = self.native_wait(**batch, **change)
                self.assertEqual(result.returncode, expected, result.stderr)
                self.assertFalse(output)

    def test_native_consumer_waits_on_pending_for_this_attempt(self):
        result = self.run_native_consumer([(None, "pending")])
        self.assertEqual(result.returncode, 3, result.stderr)

    def test_native_consumer_ignores_other_attempts_statuses(self):
        # Newest first: an old attempt's failure sits above this attempt's pending/missing status.
        self.assertEqual(self.run_native_consumer([("1", "failure")]).returncode, 3)
        self.assertEqual(self.run_native_consumer([("1", "success")]).returncode, 3)
        result = self.run_native_consumer([("1", "failure"), (None, "success")])
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_native_consumer_fails_at_once_on_failure_for_this_attempt(self):
        for state in ("failure", "error"):
            result = self.run_native_consumer([(None, state), (None, "pending")])
            self.assertEqual(result.returncode, 1, result.stderr)
            self.assertIn("not success", result.stderr)

    def test_failed_only_rerun_uses_the_earlier_attempts_artifact(self):
        # Attempt 2 re-ran only native and build: its release-build job is carried over from
        # attempt 1 (same times), so attempt 1's artifact is used. The status is still attempt 2's.
        result = self.run_native_consumer(
            [(None, "success")], release_jobs=((1, 1, "success"), (2, 1, "success")),
            artifact_attempts=(1,), receipt_id=41)
        self.assertEqual(result.returncode, 0, result.stderr)
        # Attempt 4 failed-only after a full rerun (3): the attempt that really ran it is 3.
        result = self.run_native_consumer(
            [(None, "success")], attempt="4",
            release_jobs=((1, 1, "success"), (2, 1, "success"), (3, 3, "success"), (4, 3, "success")),
            artifact_attempts=(3,), receipt_id=43)
        self.assertEqual(result.returncode, 0, result.stderr)
        # Carried through two failed-only reruns: the EARLIEST attempt with those times (1).
        result = self.run_native_consumer(
            [(None, "success")], attempt="3",
            release_jobs=((1, 1, "success"), (2, 1, "success"), (3, 1, "success")),
            artifact_attempts=(1,), receipt_id=41)
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_attempt_five_needs_reissued_pass_for_the_same_runtime(self):
        kwargs = dict(attempt="5", release_jobs=((1, 1, "success"), (5, 1, "success")),
                      artifact_attempts=(1,), receipt_id=41)
        self.assertEqual(self.run_native_consumer([("1", "success")], **kwargs).returncode, 3)
        result = self.run_native_consumer([(None, "success"), ("1", "success")], **kwargs)
        self.assertEqual(result.returncode, 0, result.stderr)
        kwargs["receipt_id"] = 42
        self.assertEqual(self.run_native_consumer([(None, "success")], **kwargs).returncode, 1)

    def test_failed_only_rerun_still_binds_the_current_attempts_status(self):
        kwargs = dict(release_jobs=((1, 1, "success"), (2, 1, "success")),
                      artifact_attempts=(1,), receipt_id=41)
        # An old attempt's success never satisfies this attempt; only this attempt's does.
        self.assertEqual(self.run_native_consumer([("1", "success")], **kwargs).returncode, 3)
        self.assertEqual(self.run_native_consumer([("1", "failure")], **kwargs).returncode, 3)
        # Its receipt must carry the artifact that was actually used (attempt 1's id).
        result = self.run_native_consumer([(None, "success")], **{**kwargs, "receipt_id": 42})
        self.assertEqual(result.returncode, 1)
        self.assertIn("does not bind the current artifact", result.stderr)

    def test_release_build_in_this_attempt_refuses_an_older_artifact(self):
        # release-build really ran in attempt 2 (its times are attempt 2's), so attempt 1's
        # artifact must not be used when attempt 2's is missing.
        result = self.run_native_consumer(
            [(None, "success")], release_jobs=((1, 1, "success"), (2, 2, "success")),
            artifact_attempts=(1,), receipt_id=41)
        self.assertEqual(result.returncode, 1)
        self.assertIn("expected one current 'release-runtime-123-2' artifact, found 0", result.stderr)

    def test_failed_only_rerun_still_needs_exactly_one_candidate_artifact(self):
        carried = ((1, 1, "success"), (2, 1, "success"))
        for attempts in ((), (1, 1)):
            result = self.run_native_consumer(
                [(None, "success")], release_jobs=carried, artifact_attempts=attempts, receipt_id=41)
            self.assertEqual(result.returncode, 1, attempts)
            self.assertIn("expected one current 'release-runtime-123-1' artifact", result.stderr)
        # The attempt that really ran it did not succeed: nothing to fall back to.
        result = self.run_native_consumer(
            [(None, "success")], release_jobs=((1, 1, "failure"), (2, 1, "success")),
            artifact_attempts=(1,), receipt_id=41)
        self.assertEqual(result.returncode, 1)
        self.assertIn("no earlier successful attempt that ran it", result.stderr)
        # A current-attempt artifact beside a fallback is contradictory and refused.
        result = self.run_native_consumer(
            [(None, "success")], release_jobs=carried, artifact_attempts=(1, 2), receipt_id=41)
        self.assertEqual(result.returncode, 1)
        self.assertIn("an artifact exists for this attempt", result.stderr)

    def test_rerun_with_no_release_build_entry_for_this_attempt_is_carried_over(self):
        # `gh run rerun --failed`: attempt 2 has no release-build entry; attempt 1's succeeded.
        only_first = ((1, 1, "success"),)
        result = self.run_native_consumer(
            [(None, "success")], release_jobs=only_first, artifact_attempts=(1,), receipt_id=41)
        self.assertEqual(result.returncode, 0, result.stderr)
        # Most recent earlier success wins (attempt 3 absent; 1 failed, 2 succeeded).
        result = self.run_native_consumer(
            [(None, "success")], attempt="3",
            release_jobs=((1, 1, "failure"), (2, 2, "success")), artifact_attempts=(2,), receipt_id=42)
        self.assertEqual(result.returncode, 0, result.stderr)
        # No earlier success, missing artifact, duplicate artifact, or a current artifact: refused.
        result = self.run_native_consumer(
            [(None, "success")], release_jobs=((1, 1, "failure"),), artifact_attempts=(1,), receipt_id=41)
        self.assertEqual(result.returncode, 1)
        self.assertIn("no earlier successful attempt that ran it", result.stderr)
        for attempts in ((), (1, 1)):
            result = self.run_native_consumer(
                [(None, "success")], release_jobs=only_first, artifact_attempts=attempts, receipt_id=41)
            self.assertEqual(result.returncode, 1, attempts)
            self.assertIn("expected one current 'release-runtime-123-1' artifact", result.stderr)
        result = self.run_native_consumer(
            [(None, "success")], release_jobs=only_first, artifact_attempts=(1, 2), receipt_id=41)
        self.assertEqual(result.returncode, 1)
        self.assertIn("an artifact exists for this attempt", result.stderr)
        # The status is still bound to the current attempt.
        self.assertEqual(self.run_native_consumer(
            [("1", "success")], release_jobs=only_first, artifact_attempts=(1,), receipt_id=41).returncode, 3)

    def test_native_producer_picks_the_artifact_attempt_like_the_consumer(self):
        wrapper = read("Scripts/ci-native-qualify.sh")
        self.assertIn("actions/runs/$RUN_ID/jobs?filter=all", wrapper)
        self.assertIn("actions/runs/$RUN_ID/attempts/$run_attempt", wrapper)
        self.assertIn('select_artifact_attempt "$work/jobs.json"', wrapper)
        self.assertIn('"$artifact_attempt"', wrapper)
        # The status stays bound to the current attempt, not the artifact's.
        self.assertIn('target_url="https://github.com/$REPO/actions/runs/$RUN_ID/attempts/$run_attempt"', wrapper)
        self.assertIn('receipt="Native PASS a=$run_attempt id=$artifact_id d=$artifact_hash"', wrapper)

    def test_native_producer_selects_the_same_attempt_as_the_consumer(self):
        wrapper = read("Scripts/ci-native-qualify.sh")
        match = re.search(r'select_artifact_attempt\(\) \{\n  python3 -I - .*?<<\'PY\'\n(.*?)\nPY\n', wrapper, re.S)
        self.assertTrue(match, "producer attempt selector not found")

        def select(current, *jobs):
            with tempfile.TemporaryDirectory() as directory:
                path = os.path.join(directory, "jobs.json")
                with open(path, "w", encoding="utf-8") as handle:
                    json.dump(release_jobs_pages(*jobs), handle)
                return subprocess.run(
                    ["python3", "-", path, str(current), write_attempt(directory, current)],
                    input=match.group(1), text=True, capture_output=True, check=False)

        self.assertEqual(select(2, (1, 1, "success"), (2, 1, "success")).stdout.strip(), "1")
        self.assertEqual(select(4, (1, 1, "success"), (2, 1, "success"), (3, 3, "success"),
                                (4, 3, "success")).stdout.strip(), "3")
        self.assertEqual(select(3, (1, 1, "success"), (2, 1, "success"),
                                (3, 1, "success")).stdout.strip(), "1")
        # release-build really ran in this attempt: only this attempt counts.
        self.assertEqual(select(2, (1, 1, "success"), (2, 2, "success")).stdout.strip(), "2")
        self.assertNotEqual(select(2, (1, 1, "failure"), (2, 1, "success")).returncode, 0)
        self.assertEqual(select(2, (1, 1, "success")).stdout.strip(), "1")
        self.assertNotEqual(select(2, (1, 1, "failure")).returncode, 0)

    def test_combined_status_rejects_a_wrong_top_level_sha(self):
        workflow = read(".github/workflows/ci.yml")
        script = native_consumer_script(workflow)
        self.assertIn('status_response.get("sha") != expected_sha', script)
        self.assertNotIn('latest.get("sha")', script)
        with tempfile.TemporaryDirectory() as directory:
            status_path = os.path.join(directory, "status.json")
            status_pages_path = os.path.join(directory, "status-pages.json")
            artifacts_path = os.path.join(directory, "artifacts.json")
            jobs_path = os.path.join(directory, "jobs.json")
            with open(jobs_path, "w", encoding="utf-8") as handle:
                json.dump([], handle)
            with open(status_path, "w", encoding="utf-8") as handle:
                json.dump({"sha": "b" * 40}, handle)
            with open(status_pages_path, "w", encoding="utf-8") as handle:
                json.dump([[]], handle)
            with open(artifacts_path, "w", encoding="utf-8") as handle:
                json.dump({"artifacts": []}, handle)
            result = subprocess.run(
                ["python3", "-", status_path, status_pages_path, artifacts_path, "a" * 40,
                 "https://example.invalid/attempt", "1", "123", jobs_path, jobs_path],
                input=script,
                text=True,
                capture_output=True,
                check=False,
            )
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("combined native status response SHA mismatch", result.stderr)

    def test_release_gate_uses_real_logic_and_exact_bytes(self):
        gate = read("Scripts/release-qualify.sh")
        for required in (
            'pgrep -xq "Logic Pro"',
            ".build/release/LogicProMCP --check-permissions",
            "verify_candidate_bytes",
            "Scripts/logic_canon.py status",
        ):
            self.assertIn(required, gate)
        self.assertNotIn("skip", gate.lower())
        # The live tests are the data file's `live` entries: the script names none of them.
        self.assertNotIn("QualificationRunnerTests", gate)
        self.assertNotIn("realReleaseBinary", gate)
        self.assertNotIn("live_tests=(", gate)

    def test_the_logic_host_runs_the_candidates_host_tests_after_the_live_ones(self):
        gate = read("Scripts/release-qualify.sh")
        debug_loop = gate.index("run_live_lane debug\n")
        host = gate.index('bash "$TRUSTED_ROOT/Scripts/host-tests.sh" Tests/not-run-on-hosted.json')
        final = gate.index("trap - EXIT INT TERM")
        self.assertLess(gate.index("run_live_lane release\n"), debug_loop)
        self.assertLess(debug_loop, host)
        self.assertLess(host, final)
        # The trusted copy decides which operator exemptions exist, before anything is driven.
        trusted = gate.index('verify-trusted --not-run "$NOT_RUN" --trusted "$TRUSTED_ROOT/$NOT_RUN"')
        self.assertLess(trusted, gate.index('test_inventory="$(swift test list $LPM_SWIFT_TEST_BUILD_FLAGS)"'))
        self.assertLess(trusted, gate.index('pgrep -xq "Logic Pro"'))
        # Each live test is judged from its own xUnit output, not from the exit status.
        self.assertIn("--xunit-output", gate)
        self.assertIn("verify-host --not-run", gate)
        # The host rule reads structured results; nothing counts console lines or names tests.
        self.assertNotIn("host_gated", gate)
        self.assertNotIn("grep -c", gate)
        runner = read("Scripts/host-tests.sh")
        self.assertIn("--xunit-output", runner)
        self.assertIn("verify-host", runner)
        self.assertNotIn("grep", runner)

    def test_a_live_result_is_written_where_the_score_driver_accepts_it_and_copied_to_the_evidence(self):
        """v3.23.0 stopped at its tag: with LPM_NATIVE_RESULTS set, as release.sh sets it, the results went to the
        evidence directory, and exclusive.py takes a parent test only with its results in .build/live-tests."""
        gate = read("Scripts/release-qualify.sh")
        lane = gate[gate.index("run_live_lane() {"):gate.index("run_live_lane release\n")]
        stubs = {
            "python3": """\
                #!/bin/bash
                case "$2" in
                list-ids) echo "Tests.A/one()"; echo "Tests.A/two()" ;;
                host-filter) echo filter ;;
                verify-host) while [ $# -gt 1 ]; do shift; done; test -s "$1/results.xml" ;;
                esac
                """,
            "swift": """\
                #!/bin/bash
                while [ $# -gt 0 ]; do [ "$1" = --xunit-output ] && out=$2; shift; done
                echo "$out" >> "$CALLS"
                echo "<testsuites/>" > "$out"
                """,
        }
        for evidence in (True, False):
            with self.subTest(evidence=evidence), tempfile.TemporaryDirectory() as directory:
                root = pathlib.Path(directory).resolve()
                (root / "bin").mkdir()
                for name, body in stubs.items():
                    path = root / "bin" / name
                    path.write_text(textwrap.dedent(body), encoding="utf-8")
                    path.chmod(0o755)
                env = {"PATH": f"{root / 'bin'}:/usr/bin:/bin", "CALLS": str(root / "calls"),
                       "HELPER": "helper", "NOT_RUN": "list"}
                if evidence:
                    (root / "evidence").mkdir()
                    env["LPM_NATIVE_RESULTS"] = str(root / "evidence")
                script = "set -euo pipefail\nverify_candidate_bytes() { :; }\n" + lane + "run_live_lane release\n"
                done = subprocess.run(["/bin/bash", "-c", script], cwd=root, env=env, capture_output=True, text=True)
                self.assertEqual(done.returncode, 0, done.stderr)
                calls = (root / "calls").read_text(encoding="utf-8").split()
                self.assertEqual(len(calls), 2)
                for call in calls:
                    self.assertRegex(call, r"^\.build/live-tests/release\.[A-Za-z0-9]{6}/results\.xml$")
                    copied = root / "evidence/release" / pathlib.Path(call).parent.name / "results.xml"
                    self.assertEqual(copied.is_file(), evidence)

    def test_the_tests_are_built_before_they_are_listed(self):
        """On a tree without a build, `swift test list` printed the compiler's output into the inventory."""
        gate = read("Scripts/release-qualify.sh")
        build = gate.index("\nswift build --build-tests $LPM_SWIFT_TEST_BUILD_FLAGS >&2\n")
        self.assertLess(build, gate.index('test_inventory="$(swift test list $LPM_SWIFT_TEST_BUILD_FLAGS)"'))

    def test_hosted_shards_and_the_merge_check_the_not_run_list(self):
        workflow = read(".github/workflows/ci.yml")
        for text, command in ((read(SHARD_SCRIPT), "verify-xunit"), (workflow, "verify-union")):
            start = text.index(f"ci-test-shard-manifest.py {command}")
            self.assertIn("--not-run Tests/not-run-on-hosted.json", text[start:start + 400], command)

    def test_every_job_that_reads_git_history_checks_out_full_history(self):
        scripts = history_reading_scripts()
        self.assertIn("check-canon-citations.py", scripts)
        self.assertIn("check-observation-ratchets.py", scripts)
        for name in ("ci.yml", "release.yml"):
            self.assertEqual(
                history_checkout_problems(read(f".github/workflows/{name}"), scripts), [], name)

    def test_a_checkout_without_full_history_is_detected(self):
        scripts = history_reading_scripts()
        release = read(".github/workflows/release.yml")
        body = job_body(release, "candidate-package")
        # Drop only this job's fetch-depth line, whatever its neighbours are.
        shallow_body = re.sub(r"^ +fetch-depth: 0\n", "", body, count=1, flags=re.M)
        self.assertNotEqual(shallow_body, body)
        shallow = release.replace(body, shallow_body, 1)
        self.assertNotEqual(shallow, release)
        problems = history_checkout_problems(shallow, scripts)
        self.assertTrue(any(p.startswith("candidate-package:") for p in problems), problems)


    def test_macos_path_uses_one_measured_arm64_label_and_keeps_its_structure(self):
        self.assertEqual(runner_problems(read(".github/workflows/ci.yml")), [])

    def test_a_job_moved_to_another_macos_label_is_detected(self):
        workflow = read(".github/workflows/ci.yml")
        for name, label in (("release-build", "macos-15-intel"), ("test-build", "macos-26")):
            with self.subTest(job=name, label=label):
                body = job_body(workflow, name)
                moved = workflow.replace(body, body.replace(
                    f"runs-on: {MACOS_LABEL}\n", f"runs-on: {label}\n", 1), 1)
                self.assertNotEqual(moved, workflow)
                self.assertTrue(runner_problems(moved), label)
        validation = job_body(workflow, "product-validation")
        moved = workflow.replace(validation, validation.replace(
            "runs-on: ubuntu-latest", f"runs-on: {MACOS_LABEL}", 1), 1)
        self.assertNotEqual(moved, workflow)
        self.assertTrue(runner_problems(moved))

    def test_dropping_the_arm64_artifact_assertions_or_the_shard_structure_is_detected(self):
        workflow = read(".github/workflows/ci.yml")
        script = read(SHARD_SCRIPT)
        for needle, replacement in (
            ('          test "$(lipo -archs .build/release/LogicProMCP)" = arm64\n', ""),
            ('          test "$(lipo -archs "$test_binary")" = arm64\n', ""),
            ("ci-run-test-shards.sh 0 1 2 3", "ci-run-test-shards.sh 0 1"),
            ("name: test-shard-results-", "name: other-"),
            ("name: product-validation\n    needs: [change-scope, release-build, test-build]",
             "name: product-validation\n    needs: [change-scope, release-build]"),
            ('test "$TEST_BUILD" = success', "true"),
        ):
            with self.subTest(needle=needle):
                mutant, mutant_script = mutate_shard_inputs(workflow, script, needle, replacement)
                self.assertNotEqual((mutant, mutant_script), (workflow, script))
                self.assertTrue(runner_problems(mutant, mutant_script))

    def test_shard_split_is_exact_and_merged_in_the_real_workflow(self):
        workflow = read(".github/workflows/ci.yml")
        self.assertEqual(shard_problems(workflow), [])
        self.assertEqual(re.findall(r"^  TEST_SHARD_COUNT: '(\d+)'$", workflow, re.M), ["4"])

    def test_product_validation_refuses_any_profile_without_counters(self):
        # Execute the whole collector and the real union verifier. The stand-in
        # merge deliberately ignores empty inputs and the floor would pass.
        script = step_script(read(".github/workflows/ci.yml"), "product-validation",
                             "Verify exact union and merge coverage")
        with tempfile.TemporaryDirectory() as directory:
            root = pathlib.Path(directory)
            runtime = root / "test-runtime"
            shards = root / "test-shards"
            for path in (runtime, shards, root / "Scripts", root / "Tests", root / "triple/debug"):
                path.mkdir(parents=True)
            shutil.copy(pathlib.Path(REPO, "Scripts/ci-test-shard-manifest.py"), root / "Scripts")
            (root / "Tests/not-run-on-hosted.json").write_text('{"tests":[]}')
            (root / "Scripts/ci-coverage-gate.sh").write_text('touch measured\n')
            (runtime / "candidate-sha.txt").write_text("candidate\n")
            (runtime / "build-root.txt").write_text("/builder\n")
            (root / "debug").symlink_to("triple/debug")
            with tarfile.open(runtime / "runtime.tar.gz", "w:gz") as archive:
                for name in ("debug", "triple"):
                    archive.add(root / name, arcname=".build/" + name)
            tests = [f"LogicProMCPTests.Pair/t{i}()\n" for i in range(4)]
            (runtime / "inventory.txt").write_text("".join(tests))
            for i, test in enumerate(tests):
                (shards / f"actual-shard-{i}.txt").write_text(test)
            tool = root / "llvm-profdata-20"
            tool.write_text("""#!/bin/bash
if [[ $1 == show ]]; then
    count=$(cat "$2")
    [[ $count != corrupt ]] || exit 1
    echo "Maximum function count: $count"
else
    touch merged
fi
""")
            tool.chmod(0o755)
            for bad, payload in [(None, ""), *[(i, "") for i in range(4)], (1, "0"), (2, "corrupt")]:
                with self.subTest(shard=bad, payload=payload):
                    for flag in ("measured", "merged"):
                        (root / flag).unlink(missing_ok=True)
                    for i in range(4):
                        (shards / f"shard-{i}.profdata").write_text(payload if i == bad else "300")
                    result = subprocess.run([BASH32, "-c", script], cwd=root, timeout=20, text=True,
                                            capture_output=True, env=dict(
                                                os.environ, PATH=directory + os.pathsep + os.environ["PATH"],
                                                GITHUB_SHA="candidate", GITHUB_WORKSPACE=directory,
                                                RUNNER_TEMP=directory, TEST_SHARD_COUNT="4"))
                    self.assertEqual(result.returncode == 0, bad is None, result.stdout + result.stderr)
                    self.assertEqual((root / "merged").exists(), bad is None)
                    self.assertEqual((root / "measured").exists(), bad is None)

    def test_serial_shards_produce_independent_evidence_and_propagate_each_failure(self):
        script = os.path.join(REPO, SHARD_SCRIPT)
        # Execute the actual shard script with a tiny runtime, real manifest verifier and a fake SwiftPM.
        # A failing process still writes valid xUnit and profile data, so only its exit can catch it.
        swift = r'''
import os, sys, time
from pathlib import Path
args = sys.argv[1:]
root = Path(os.environ["RUNNER_TEMP"])
runtime = root / "test-runtime"
scratch = Path(args[args.index("--scratch-path") + 1])
if "list" in args:
    print((runtime / "inventory.txt").read_text(), end="")
    sys.exit()
assert {"--skip-build", "--no-parallel", "--enable-code-coverage"} <= set(args)
index = int(args[args.index("--filter") + 1])
assert os.environ["TMPDIR"] == str(root / f"tmp-{index}") + "/"
assert os.environ["LLVM_PROFILE_FILE"] == str(root / f"logicpromcp-profraw-{index}/%m-%p.profraw")
assert Path.cwd() == Path(os.environ["GITHUB_WORKSPACE"]).resolve() == scratch.resolve().parent
assert Path(".build/debug/LogicProMCP").is_file()
assert Path(".build/release/LogicProMCP").is_file() == (os.environ["GATE"] == "build")
inventory = Path("Resources/library-inventory.json")
assert inventory.read_text() == "original"
inventory.write_text(str(index))
(scratch / "driver.lock").touch(exist_ok=False)
lock = root / "active"
lock.touch(exist_ok=False)
with (root / "order").open("a") as log:
    print(index, file=log)
time.sleep(0.02)
lock.unlink()
assert inventory.read_text() == str(index)
xml = Path(args[args.index("--xunit-output") + 1])
xml.write_text(f'<testsuite><testcase classname="LogicProMCPTests.Pair" name="t{index}()"/></testsuite>')
profile = scratch / "triple/debug/codecov/default.profdata"
profile.parent.mkdir()
profile.write_text(str(index))
sys.exit(17 if str(index) == os.environ["FAIL_SHARD"] else 0)
'''
        for gate, expected in (("build", (0, 1, 2, 3)), ("source-smoke", (0, 2))):
            for failing in ("", *map(str, expected)):
                with self.subTest(gate=gate, failing=failing), tempfile.TemporaryDirectory() as directory:
                    root = pathlib.Path(directory)
                    workspace = root / "checkout"
                    workspace.mkdir()
                    (workspace / "Scripts").symlink_to(pathlib.Path(REPO, "Scripts"))
                    (workspace / "Tests").mkdir()
                    (workspace / "Tests/not-run-on-hosted.json").write_text('{"tests":[]}')
                    (workspace / "Resources").mkdir()
                    (workspace / "Resources/library-inventory.json").write_text("original")
                    def git(*args):
                        return subprocess.check_output(["git", "-c", "user.name=test", "-c", "user.email=test@example.org",
                                                        *args], cwd=workspace, text=True).strip()
                    git("init", "-q")
                    git("add", "Scripts", "Tests", "Resources")
                    git("commit", "-qm", "fixture")
                    candidate = git("rev-parse", "HEAD")
                    driver = root / "swift"
                    driver.write_text(f"#!{sys.executable}\n" + swift)
                    driver.chmod(0o755)
                    runtime = root / "test-runtime"
                    release = root / "release-runtime"
                    runtime.mkdir()
                    (runtime / "candidate-sha.txt").write_text(candidate + "\n")
                    if gate == "build":
                        release.mkdir()
                        (release / "candidate-sha.txt").write_text(candidate + "\n")
                        (release / "LogicProMCP").touch()
                    debug = root / "image/triple/debug"
                    debug.mkdir(parents=True)
                    (root / "image/debug").symlink_to("triple/debug")
                    for name in ("LogicProMCP", "LogicProMCPPackageTests.xctest/Contents/MacOS/LogicProMCPPackageTests"):
                        binary = debug / name
                        binary.parent.mkdir(parents=True, exist_ok=True)
                        binary.touch(mode=0o755)
                    with tarfile.open(runtime / "runtime.tar.gz", "w:gz") as archive:
                        archive.add(root / "image", arcname=".build")
                    tests = [f"LogicProMCPTests.Pair/t{i}()\n" for i in range(4)]
                    (runtime / "inventory.txt").write_text("".join(tests))
                    for index, test in enumerate(tests):
                        (runtime / f"shard-{index}.txt").write_text(test)
                        (runtime / f"shard-{index}.filter").write_text(str(index))
                    def run(*indices):
                        return subprocess.run([BASH32, script, *map(str, indices)], cwd=workspace, timeout=20,
                                              text=True, capture_output=True, env=dict(
                                                  os.environ, PATH=directory + os.pathsep + os.environ["PATH"],
                                                  GITHUB_SHA=candidate, GITHUB_WORKSPACE=str(workspace),
                                                  RUNNER_TEMP=directory, TEST_SHARD_COUNT="4",
                                                  GATE=gate, FAIL_SHARD=failing))
                    refused = run(0, 1) if gate == "build" else run(0, 1, 2, 3)
                    self.assertNotEqual(refused.returncode, 0, "the script ran a shard set its gate does not allow")
                    self.assertFalse((root / "order").exists())
                    result = run(*expected)
                    self.assertEqual(result.returncode == 0, not failing, result.stdout + result.stderr)
                    self.assertEqual((root / "order").read_text().splitlines(), list(map(str, expected)))
                    self.assertFalse(list(root.glob("checkout-*")))
                    for index in expected:
                        if str(index) == failing:
                            continue
                        out = root / f"test-shard-results/shard-{index}"
                        self.assertEqual((out / f"shard-{index}.profdata").read_text(), str(index))
                        self.assertEqual((out / f"actual-shard-{index}.txt").read_text(), tests[index])

    def test_every_way_of_dropping_a_shard_from_the_union_or_the_merge_is_detected(self):
        workflow = read(".github/workflows/ci.yml")
        script = read(SHARD_SCRIPT)
        for name, needle, replacement in (
            ("count raised", "TEST_SHARD_COUNT: '4'", "TEST_SHARD_COUNT: '5'"),
            ("integration shard dropped", "ci-run-test-shards.sh 0 1 2 3", "ci-run-test-shards.sh 0 1 2"),
            ("unchecked integration set", '  test "${indices[*]}" = "0 1 2 3"\n', ""),
            ("one failure hides evidence", "Keep shard evidence\n        if: always()", "Keep shard evidence"),
            ("partial upload", "path: ${{ runner.temp }}/test-shard-results", "path: shard-0"),
            ("wrong download", "name: test-shard-results-${{ github.run_id }}\n          path: ${{ runner.temp }}/test-shards", "name: other"),
            ("smoke shard dropped", "ci-run-test-shards.sh 0 2", "ci-run-test-shards.sh 0"),
            ("smoke script shard dropped", 'test "${indices[*]}" = "0 2"', 'test "${indices[*]}" = "0"'),
            ("ignore failure", 'wait "$!" || failed=1', 'wait "$!" || true'),
            ("parallel", "--no-parallel", "--parallel"),
            ("inventory not dealt by count", '--shards "$TEST_SHARD_COUNT"', "--shards 2"),
            ("selector back", "  TEST_SHARD_COUNT: '4'\n",
             "  TEST_SHARD_COUNT: '4'\n  TEST_SHARD_SELECTOR: 'x'\n"),
            ("shard runs a different filter", '"$(cat "$runtime/shard-$SHARD.filter")"', '"x"'),
            ("shard skips by exclusion", '--filter "$(cat "$runtime/shard-$SHARD.filter")"',
             '--skip "$(cat "$runtime/shard-$SHARD.filter")"'),
            ("shard checks no manifest", '--expected "$runtime/shard-$SHARD.txt"',
             '--expected "$runtime/shard-0.txt"'),
            ("shard index unchecked", '  test "$SHARD" -lt "$TEST_SHARD_COUNT"\n', ""),
            ("union ignores shards", '"${union_args[@]}"', '--shard "$RUNNER_TEMP/none"'),
            ("union drops each result", 'union_args+=(--shard "$(cat "$RUNNER_TEMP/actual-$shard-paths.txt")")',
             "union_args+=()"),
            ("merge drops all but one profile", '"${profiles[@]}" \\\n',
             '"${profiles[0]}" \\\n'),
            ("merge drops each profile", 'profiles+=("$(cat "$RUNNER_TEMP/profile-$shard-paths.txt")")',
             "profiles+=()"),
            ("loop stops early", "shard < TEST_SHARD_COUNT; shard++", "shard < 1; shard++"),
            ("result count not required", "-name 'actual-shard-*.txt' | grep -c .)\" = \"$TEST_SHARD_COUNT\"",
             "-name 'actual-shard-*.txt' | grep -c .)\" -ge 1"),
        ):
            with self.subTest(name=name):
                mutant, mutant_script = mutate_shard_inputs(workflow, script, needle, replacement)
                self.assertNotEqual((mutant, mutant_script), (workflow, script))
                self.assertTrue(shard_problems(mutant, mutant_script))

    def test_the_universal_release_is_still_installed_on_both_architectures(self):
        release = read(".github/workflows/release.yml")
        self.assertEqual(re.findall(r"^        os: \[(.*)\]$", release, re.M),
                         ["macos-15-intel, macos-26", "macos-15-intel, macos-26"])


RELEASE_PATH_SCRIPTS = (
    "release.sh", "release-qualify.sh", "release-stable.sh", "release-package.sh",
    "release-fetch-qualified-inputs.sh", "release-build-universal.sh",
    "release-verify-formula-install-paths.sh", "ci-native-qualify.sh", "host-tests.sh",
)
BASH32 = "/bin/bash"
# Constructs that fail on the macOS stock bash 3.2 (or, for a bare array
# expansion, only when the array is empty under `set -u`).
BASH4_ONLY = (
    (r'(?<!\+)"\$\{\w+\[[@*]\]\}"', "bare array expansion (unbound when empty under set -u)"),
    (r"(?<!\+)(?<![\"\w])\$\{\w+\[[@*]\]\}", "unquoted bare array expansion"),
    (r"\bdeclare\s+-[a-zA-Z]*A", "declare -A"),
    (r"\b(mapfile|readarray)\b", "mapfile/readarray"),
    (r"\$\{\w+(,,|\^\^|,|\^)\}", "case-modifying expansion"),
    (r"&>>", "&>>"),
    (r"\|&", "|&"),
    (r"\[-\d+\]", "negative array index"),
    (r"\bwait\s+-n\b", "wait -n"),
    (r"\blocal\s+-n\b|\bdeclare\s+-n\b", "namerefs"),
    (r"\$\{\w+@[QEPAa]\}", "${var@op}"),
    (r"\[\[\s+-v\s", "[[ -v ]]"),
)


class ReleaseScriptsRunOnBash32(unittest.TestCase):
    """The release path must run on /bin/bash 3.2, the macOS stock shell."""

    def test_no_construct_that_breaks_bash32(self):
        problems = []
        for name in RELEASE_PATH_SCRIPTS:
            text = read(f"Scripts/{name}")
            for number, line in enumerate(text.splitlines(), 1):
                if line.lstrip().startswith("#"):
                    continue
                for pattern, label in BASH4_ONLY:
                    if re.search(pattern, line):
                        problems.append(f"{name}:{number}: {label}: {line.strip()}")
        self.assertEqual(problems, [])

    def test_scripts_parse_under_stock_bash(self):
        if not os.path.exists(BASH32):
            self.skipTest("no /bin/bash")
        for name in RELEASE_PATH_SCRIPTS:
            result = subprocess.run([BASH32, "-n", os.path.join(REPO, "Scripts", name)],
                                    capture_output=True, text=True)
            self.assertEqual(result.returncode, 0, f"{name}: {result.stderr}")

    def run_fetch_candidate_evidence(self, run_attempt):
        if not os.path.exists(BASH32):
            self.skipTest("no /bin/bash")
        match = re.search(r"^fetch_candidate_evidence\(\) \{\n.*?^\}\n",
                          read("Scripts/release.sh"), re.S | re.M)
        self.assertTrue(match, "fetch_candidate_evidence not found in release.sh")
        with tempfile.TemporaryDirectory() as tmp:
            script = textwrap.dedent("""\
                set -euo pipefail
                REPO=o/r RUN_ID=1 QUALIFIED=abc RUN_ATTEMPT="$1" EVIDENCE_DIR="$2"
                gh() { echo '{"run_attempt": 1}'; }
                python3() {
                  if [ "$1" = - ]; then command python3 "$@"; else echo "$@" > "$EVIDENCE_DIR/argv"; fi
                }
                """) + match.group(0) + "fetch_candidate_evidence first\n"
            result = subprocess.run([BASH32, "-c", script, "bash", run_attempt, tmp],
                                    cwd=REPO, text=True, capture_output=True)
            argv = pathlib.Path(tmp, "argv").read_text() if pathlib.Path(tmp, "argv").exists() else ""
            return result, argv

    def test_fetch_candidate_evidence_with_empty_run_attempt(self):
        result, argv = self.run_fetch_candidate_evidence("")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertNotIn("--expected-attempt", argv)

    def test_fetch_candidate_evidence_with_run_attempt(self):
        result, argv = self.run_fetch_candidate_evidence("2")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("--expected-attempt 2", argv)


if __name__ == "__main__":
    unittest.main(verbosity=2)
