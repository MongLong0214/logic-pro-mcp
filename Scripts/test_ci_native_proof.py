#!/usr/bin/env python3
"""Exercise the trusted publisher with an offline API, real merge commits and a real ZIP."""
import copy
import hashlib
import json
import os
import re
import fcntl
import plistlib
import shutil
from types import SimpleNamespace
import subprocess
import tempfile
import unittest
import zipfile
from pathlib import Path
from unittest import mock

import ci_native_proof as proof
import logic_canon as canon


def at(minute):
    return f"2026-12-01T00:{minute:02d}:00Z"


IMAGE = ["com.apple.logic10", "98.7", "65432", "plist-hash", 1, 2, 3]
WORKFLOW = Path(__file__).resolve().parents[1] / ".github/workflows/ci.yml"


def fixture(sha, head, base, digest):
    run = dict(id=7, event="pull_request", repository={"full_name": proof.REPO}, path=".github/workflows/ci.yml",
               head_sha=head, run_attempt=2, status="in_progress", conclusion=None, run_started_at=at(40),
               pull_requests=[dict(head={"sha": head}, base=dict(sha=base, ref="main",
                              repo={"url": f"https://api.github.com/repos/{proof.REPO}"}))])
    previous = dict(copy.deepcopy(run), status="completed", conclusion="failure", run_attempt=1,
                    run_started_at=at(0), updated_at=at(35))
    status = dict(context=proof.CONTEXT, id=40, state="success",
                  target_url=f"https://github.com/{proof.REPO}/actions/runs/7/attempts/1",
                  description=f"Native PASS a=1 id=9 d={digest}", created_at=at(15))
    creator = dict(login="MongLong0214", id=97578200)
    fingerprint = proof.binding(sha, status["target_url"], status["description"], IMAGE)
    start = dict(status, state="pending", id=39, created_at=at(10), creator=creator,
                 description=f"Native RUN a=1 id=9 i={fingerprint}")
    jobs = []
    for name in sorted(proof.PRODUCERS | set(proof.CONSUMERS)):
        job = dict(run_id=7, run_attempt=1, head_sha=head, name=name, started_at=at(1), completed_at=at(8),
                   status="completed", conclusion="success", steps=[], runner_name="hosted", runner_id=57)
        if name == "test-build":
            job.update(conclusion="cancelled", labels=["macos-15"], runner_id=0, runner_name="")
        if name in proof.CONSUMERS:
            job.update(conclusion="failure", steps=[dict(name=proof.CONSUMERS[name], conclusion="failure")])
        jobs.append(job)
    jobs.append(dict(next(j for j in jobs if j["name"] == "release-build"), run_attempt=2))
    return dict({"attempt-1": previous}, run=run, jobs=[dict(total_count=len(jobs), jobs=jobs)],
                artifact={"id": 9, "digest": "sha256:" + digest}, manifest={"logic": {"version": IMAGE[1], "build": IMAGE[2]}},
                combined=dict(sha=sha, repository=run["repository"].copy(), statuses=[status]),
                statuses=[dict(status, creator=creator), start])


def successful(data):
    data["attempt-1"]["conclusion"] = "success"
    for job in data["jobs"][0]["jobs"]:
        job.update(conclusion="success", steps=[], runner_id=57, runner_name="hosted")
    return data


def write(work, data):
    for key, value in data.items():
        (work / f"{key}.json").write_text(json.dumps(value))


class NativeProof(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.root = Path(folder.name)
        self.sha = "c" * 40
        self.data = fixture(self.sha, "a" * 40, "b" * 40, "0" * 64)

    def check(self, data, image=IMAGE, capacity_retry=True):
        write(self.root, data)
        proof.check(self.root, self.sha, 7, 2, image, capacity_retry=capacity_retry)

    def test_observed_build_requires_one_process_mapping_the_same_executable(self):
        image = (Path("/test/app"), IMAGE)
        for pids, mapped, after, valid in [
            ("42", "ftxt\ni2\nn/test/app", image, True),
            ("42\n43", "ftxt\ni2\nn/test/app", image, False),
            ("42", "ftxt\ni1\nn/test/app", image, False),
            ("42", "ftxt\ni2\nn/another/app", image, False),
            ("42", "ftxt\ni2\nn/test/app", (image[0], [*IMAGE[:-1], 9]), False),
        ]:
            with self.subTest(pids=pids, mapped=mapped, valid=valid), \
                    mock.patch.object(proof, "installation", side_effect=[image, after]), \
                    mock.patch.object(proof.subprocess, "check_output", side_effect=[pids, mapped]):
                if valid:
                    self.assertEqual(proof.observed_image(), ["42", IMAGE])
                else:
                    with self.assertRaises(ValueError):
                        proof.observed_image()

    def test_installation_comes_from_the_trusted_start_in_the_same_attempt(self):
        self.check(self.data)
        for mutation in (dict(id=41), dict(target_url="unrelated"), dict(description="missing proof"),
                         dict(state="failure"), dict(created_at=at(20)), dict(creator={"id": 0})):
            data = copy.deepcopy(self.data)
            data["statuses"][1].update(mutation)
            with self.subTest(mutation=mutation), self.assertRaises(ValueError):
                self.check(data)
        for field in (2, 3, 4, 5, 6):
            image = list(IMAGE)
            image[field] = "different"
            with self.subTest(changed=field), self.assertRaises(ValueError):
                self.check(self.data, image)
        self.data["statuses"].pop()
        # A matching file writable by the candidate can never replace GitHub's observation.
        (self.root / "build-proof").write_text(proof.binding(self.sha, "target", "receipt", IMAGE))
        with self.assertRaises(ValueError):
            self.check(self.data)

    def test_required_jobs_match_the_full_workflow(self):
        jobs = set(re.findall(r"^  ([a-z][a-z0-9-]+):$", WORKFLOW.read_text().split("\njobs:\n")[1], re.M))
        self.assertIn("        run: bash Scripts/ci-run-test-shards.sh 0 1 2 3\n", WORKFLOW.read_text())
        self.assertEqual(jobs, proof.PRODUCERS | set(proof.CONSUMERS))
        for name in jobs:
            partial = copy.deepcopy(self.data)
            page, = partial["jobs"]
            page["jobs"] = [job for job in page["jobs"] if job["name"] != name]
            page["total_count"] = len(page["jobs"])
            with self.subTest(name=name), self.assertRaisesRegex(ValueError, "incomplete or unexpected"):
                self.check(partial)
        next(j for j in self.data["jobs"][0]["jobs"] if j["name"] == "build")["name"] = "source-smoke"
        with self.assertRaises(ValueError):
            self.check(self.data)

    def test_only_unassigned_test_build_or_the_unassigned_aggregate_are_reusable(self):
        self.check(self.data)
        data = fixture(self.sha, "a" * 40, "b" * 40, "0" * 64)
        rows = data["jobs"][0]["jobs"]
        data["jobs"] = [dict(total_count=len(rows), jobs=part) for part in (rows[:6], rows[6:])]
        self.check(data)
        data["jobs"] = [dict(total_count=len(rows), jobs=rows)]
        jobs = {j["name"]: j for j in rows}
        jobs["test-build"].update(conclusion="success", runner_id=7, runner_name="hosted")
        jobs["product-validation"].update(conclusion="cancelled", runner_name="", runner_id=0,
                                           labels=["ubuntu-latest"], steps=[])
        self.check(data)

    def test_only_a_test_build_that_never_started_counts_as_capacity_loss(self):
        self.check(self.data)
        # Native does not wait for the tests: with a PASS its own job succeeds in the lost attempt.
        for native, valid in ((dict(conclusion="success", steps=[]), True), (dict(conclusion="cancelled"), False),
                              (dict(conclusion="skipped", steps=[]), False)):
            data = copy.deepcopy(self.data)
            next(j for j in data["jobs"][0]["jobs"] if j["name"] == "native-logic-e2e").update(native)
            with self.subTest(native=native):
                if valid:
                    self.check(data)
                else:
                    with self.assertRaisesRegex(ValueError, "unexpected failure in native"):
                        self.check(data)
        started = dict(runner_id=57, runner_name="hosted")
        for name, change in (
                ("test-build", dict(started, conclusion="success")), ("test-build", dict(started, conclusion="failure")),
                ("test-build", started), ("test-build", dict(started, status="in_progress", conclusion=None)),
                ("test-build", dict(conclusion="skipped"))):
            data = copy.deepcopy(self.data)
            next(j for j in data["jobs"][0]["jobs"] if j["name"] == name).update(change)
            with self.subTest(name=name, change=change), self.assertRaises(ValueError):
                self.check(data)

    def test_unexpected_shard_jobs_are_refused(self):
        for name in ("test-shards", "test-shards (0)", "test-shards (${{ matrix.shard }})"):
            data = copy.deepcopy(self.data)
            page = data["jobs"][0]
            page["jobs"].append(dict(page["jobs"][0], name=name))
            page["total_count"] += 1
            with self.subTest(name=name), self.assertRaisesRegex(ValueError, "incomplete or unexpected"):
                self.check(data)

    def carry_rows(self):
        """Attempt 2 repeats test-build; no release row is listed yet."""
        rows = [j for j in copy.deepcopy(self.data["jobs"][0]["jobs"]) if j["run_attempt"] == 1]
        previous = {j["name"]: j for j in rows}
        rows.append(dict(previous["change-scope"], run_attempt=2))
        rows.append(dict(previous["test-build"], run_attempt=2, status="in_progress", conclusion=None, runner_id=105,
                         runner_name="hosted", started_at=at(41), completed_at=None))
        return rows

    def carry(self, rows, attempt=2, *, live=False):
        run = dict(self.data["run"], run_attempt=attempt)
        write(self.root, dict(run=run, attempt=run, jobs=[dict(total_count=len(rows), jobs=rows)]))
        proof.verify_carry(self.root, 7, attempt, 1, live=live)

    def test_full_rerun_cannot_carry_the_previous_release(self):
        # Same run ID and head. The jobs API may show test-build before either
        # of its predecessors. No such snapshot proves a failed-only retry.
        for visible in ("neither", "scope", "release", "both"):
            rows = self.carry_rows()
            scope, build = rows[-2:]
            build.update(started_at=at(46))
            if visible in ("scope", "both"):
                scope.update(started_at=at(41), completed_at=at(42))
            else:
                rows.remove(scope)
            if visible in ("release", "both"):
                source = next(j for j in rows if j["name"] == "release-build")
                rows.append(dict(source, run_attempt=2, started_at=at(43), completed_at=at(45)))
            for live in (False, True):
                with self.subTest(visible=visible, live=live), self.assertRaises(ValueError):
                    self.carry(rows, live=live)

    def test_a_repeated_test_build_proves_the_carry_before_any_shard_starts(self):
        self.carry(self.carry_rows())
        rows = self.carry_rows()
        rows[-1].update(status="completed", conclusion="success", completed_at=at(42))
        self.carry(rows)
        for case in ("no scope", "new scope", "running scope", "no runner", "queued", "failed", "old build"):
            rows = self.carry_rows()
            scope, build = rows[-2:]
            if case == "no scope":
                rows.remove(scope)
            elif case == "new scope":  # a full rerun can still produce a new release
                scope.update(started_at=at(41), completed_at=at(42))
            elif case == "running scope":
                scope.update(status="in_progress", conclusion=None, completed_at=None)
            else:
                build.update({"no runner": dict(runner_id=0), "queued": dict(status="queued"),
                              "failed": dict(status="completed", conclusion="failure", completed_at=at(42)),
                              "old build": dict(started_at=at(8))}[case])
            with self.subTest(case=case), self.assertRaises(ValueError):
                self.carry(rows)

    def test_a_repeated_test_build_needs_the_same_release_in_the_previous_attempt(self):
        def rows(**change):
            result = [dict(j, run_attempt=3) if j["run_attempt"] == 2 else j for j in self.carry_rows()]
            release = next(j for j in result if j["name"] == "release-build")
            return result + [dict(release, run_attempt=2, **change)]
        self.carry(rows(), attempt=3)
        with self.assertRaises(ValueError):
            self.carry(rows()[:-1], attempt=3)
        for change in (dict(conclusion="failure"), dict(conclusion="cancelled"), dict(started_at=at(37), completed_at=at(38))):
            with self.subTest(change=change), self.assertRaises(ValueError):
                self.carry(rows(**change), attempt=3)

    def test_a_running_test_build_retry_reissues_the_pass_without_a_live_run(self):
        # Attempt 1: native passed while test-build waited for a runner. Attempt 2 is compiling again.
        publisher = self.publisher()
        for listed in (False, True):
            page = copy.deepcopy(publisher.data["jobpage"])
            rows = page["jobs"]
            release = rows.pop()
            previous = {j["name"]: j for j in rows}
            previous["native-logic-e2e"].update(conclusion="success", steps=[])
            rows += [dict(previous[name], run_attempt=2) for name in ("change-scope", "canon-locales", "native-logic-e2e")]
            rows.append(dict(previous["test-build"], run_attempt=2, status="in_progress", conclusion=None, runner_id=105,
                             runner_name="hosted", started_at=at(41), completed_at=None))
            if listed:
                rows.append(release)
            page["total_count"] = len(rows)
            write(self.root, {"jobpage": page})
            publisher.post.unlink(missing_ok=True)
            with self.subTest(release_listed=listed):
                done = publisher.invoke()
                self.assertEqual(done.returncode, 0, done.stderr)
                self.assertIn(publisher.message, publisher.post.read_text())
                self.assertFalse((self.root / "live").exists())
        # A test-build that really failed in attempt 1 still needs a fresh qualification.
        previous["test-build"].update(conclusion="failure", runner_id=57, runner_name="hosted")
        write(self.root, {"jobpage": page})
        publisher.post.unlink()
        self.assertEqual(publisher.invoke().returncode, 76)
        self.assertFalse(publisher.post.exists())

    def test_status_artifact_release_and_attempt_mismatches_require_a_new_run(self):
        for path, value in (
            ("combined.sha", "e" * 40), ("combined.repository.full_name", "other/repo"),
            ("attempt-1.repository.full_name", "other/repo"),
            ("attempt-1.id", 99), ("attempt-1.run_attempt", 0), ("attempt-1.status", "queued"),
            ("attempt-1.head_sha", "d" * 40), ("attempt-1.conclusion", "cancelled"),
            ("attempt-1.path", ".github/workflows/other.yml"), ("attempt-1.updated_at", at(14)),
            ("attempt-1.updated_at", at(41)), ("attempt-1.run_started_at", at(16)),
            ("statuses.0.creator.id", 33), ("statuses.0.creator.login", "someone"),
            ("statuses.0.id", 999), ("statuses.0.state", "failure"), ("statuses.0.context", "other"),
            ("statuses.0.description", "Native PASS"), ("statuses.0.target_url", "wrong"),
            ("artifact.id", 10), ("artifact.digest", "sha256:" + "1" * 64),
            ("jobs.0.total_count", 101), ("manifest.logic.version", "98.8"), ("manifest.logic.build", "65433"),
        ):
            with self.subTest(path=path, value=value), self.assertRaises(ValueError):
                data = copy.deepcopy(self.data)
                row = data
                for key in path.split(".")[:-1]:
                    row = row[int(key) if key.isdigit() else key]
                row[path.split(".")[-1]] = value
                self.check(data)
        with self.assertRaises(ValueError):
            self.check(self.data, ["other", *IMAGE[1:]])
        self.data["statuses"].insert(0, dict(self.data["statuses"][0], state="pending", id=41))
        with self.assertRaises(ValueError):
            self.check(self.data)

    def test_no_reuse_for_a_real_failure_or_ambiguous_history(self):
        for name, change in (
            ("test-build", {"runner_id": 4}), ("test-build", {"steps": [{"name": "started"}]}),
            ("test-build", {"runner_name": "assigned"}), ("test-build", {"labels": ["linux"]}),
            ("test-build", {"conclusion": "success"}), ("test-build", {"conclusion": "failure"}),
            ("test-build", {"name": "release-build"}), ("test-build", {"status": "in_progress"}),
            ("canon-locales", {"conclusion": "failure"}), ("release-build", {"conclusion": "skipped"}),
            ("product-validation", {"steps": [dict(name="Merge coverage", conclusion="failure")]}),
            ("native-logic-e2e", {"conclusion": "timed_out"}), ("build", {"head_sha": "other"}),
            ("build", {"run_id": 1}), ("build", {"name": "new job"}),
        ):
            with self.subTest(name=name, change=change), self.assertRaises(ValueError):
                data = copy.deepcopy(self.data)
                next(j for j in data["jobs"][0]["jobs"] if j["name"] == name).update(change)
                self.check(data)


    def publisher(self, changelog=None):
        # Replace the network and application location with a local bundle. The wrapper validates
        # two actual Git parents, the artifact bytes, the SHA inside and both API reads.
        trusted, candidate = self.root / "trusted", self.root / "candidate"
        source = Path(__file__).resolve().parent
        scripts = trusted / "Scripts"
        scripts.mkdir(parents=True)
        (trusted / "docs/canon").mkdir(parents=True)
        app = self.root / "Fixture.app"
        settings = app / "Contents/Resources/Plug-In Settings"
        settings.mkdir(parents=True)
        (app / "Contents/Info.plist").write_bytes(plistlib.dumps(
            dict(CFBundleShortVersionString=IMAGE[1], CFBundleVersion=IMAGE[2], CFBundleName="Logic Pro")))
        manifest = dict(logic=canon.app_build(str(app)), extractor_version=canon.EXTRACTOR_VERSION, sources={
            source: {"corpus_digest": canon.source_digest(str(app), source)} for source in canon.EXTRACTORS})
        (trusted / "docs/canon/MANIFEST.json").write_text(json.dumps(manifest))
        shutil.copyfile(source / "logic_canon.py", scripts / "logic_canon.py")
        workflow = Path(".github/workflows/ci.yml")
        (trusted / workflow).parent.mkdir(parents=True)
        (trusted / workflow).write_text((source.parent / workflow).read_text())
        (trusted / "json.py").write_text('raise RuntimeError("isolated Python is required")')
        (scripts / "release-qualify.sh").write_text(
            'touch "$FIXTURE/live"\n'
            'echo "${LPM_CLAIMED_OPERATIONS-unset}" > "$FIXTURE/claims"\n'
            'echo wrong > "$FIXTURE/before.json"\n'
            'echo wrong > "$FIXTURE/after.json"\n'
            'exit 0\n')
        helper = (source / "ci_native_proof.py").read_text().replace('"/Applications/Logic Pro.app"', repr(str(app)))
        main = 'if __name__ == "__main__":'
        (scripts / "ci_native_proof.py").write_text(helper.replace(main,
            f"def installation(): return None, {IMAGE!r}\n" +
            "import os\n"
            "def observed_image():\n"
            "    fixture = Path(os.environ['FIXTURE'])\n"
            "    pid = '99' if os.environ['RACE']=='app' and (fixture/'live').exists() else '42'\n"
            f"    return [pid, {IMAGE!r}]\n" + main))
        wrapper = (source / "ci-native-qualify.sh").read_text()
        stub = r"""
trusted_api() {
  echo "$*" >> "$FIXTURE/calls"
  local reply
  case "$1 $2" in
    "GET repos/$REPO/actions/runs/7")
      if [ -e "$work/runtime.zip" ] && [ "$RACE" = lock ]; then
        python3 -I - "$FIXTURE/.cache/logic-pro-mcp/native/$SHA.lock" <<'PY'
import fcntl, sys
with open(sys.argv[1], "a") as lock:
    try:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except BlockingIOError:
        sys.exit(0)
    sys.exit("a second publisher could write during the final GET")
PY
        touch "$FIXTURE/contended"
      fi
      reply=run ;;
    "GET repos/$REPO/actions/runs/7/attempts/"[23])
      reply=attempt-${2##*/}
      if [ ! -f "$FIXTURE/$reply.json" ]; then reply=run; fi ;;
    "GET repos/$REPO/actions/runs/7/attempts/1") reply=attempt-1 ;;
    "GET repos/$REPO/actions/runs/7/jobs?"*) reply=jobpage ;;
    "GET repos/$REPO/actions/runs/7/artifacts?"*) reply=artifacts ;;
    "GET repos/$REPO/actions/artifacts/9/zip")
      if [ "$RACE" = resources ]; then mkdir "$FIXTURE/Fixture.app/Contents/Resources/Plug-In Settings/New"; fi
      cat "$FIXTURE/runtime.zip"; return ;;
    "GET repos/$REPO/commits/$SHA/status?"*) reply=combined ;;
    "GET repos/$REPO/commits/$SHA/statuses?"*)
      reply=statuses
      case "$RACE" in
        page|page-error)
          if [[ "$2" != *'&page=2' ]]; then cat "$FIXTURE/unrelated.json"; return; fi
          if [ "$RACE" = page-error ]; then return 23; fi ;;
        late-page|unreadable-page|broken-page)
          if [ -e "$FIXTURE/post" ]; then
            if [[ "$2" != *'&page=2' ]]; then cat "$FIXTURE/unrelated.json"; return; fi
            if [ "$RACE" = unreadable-page ]; then return 23; fi
            if [ "$RACE" = broken-page ]; then echo '{'; return; fi
            cat "$FIXTURE/published.json"; return
          fi ;;
      esac
      if [ -e "$FIXTURE/post" ]; then
        if [ "$RESPONSE" = full ]; then
          if grep -q 'state success' "$FIXTURE/post"; then reply=published; fi
        elif [ "$RESPONSE" = lost ]; then reply=published
        else return 23; fi
      elif [ -f "$work/runtime.zip" ] && [ "$RACE" = yes ]; then reply=changed; fi ;;
    "POST repos/$REPO/statuses/$SHA")
      echo "$*" >> "$FIXTURE/post"
      if [ "$RESPONSE" = full ] || [ "$RESPONSE" = ack ]; then cat "$FIXTURE/ack.json"; return; fi
      echo "HTTP Error 502" >&2; return 23 ;;
    *) echo "unexpected API call $*" >&2; exit 99 ;;
  esac
  cat "$FIXTURE/$reply.json"
}
"""
        wrapper = wrapper[:wrapper.index("trusted_api() {")] + stub + wrapper[wrapper.index("post_status() {"):]
        wrapper = wrapper.replace('git -C "$TRUSTED_ROOT" fetch --quiet origin main', ":")
        self.assertNotIn(" fetch ", wrapper)
        # Never use the developer's actual publisher lock in an offline test.
        self.assertIn("pwd.getpwuid(os.getuid()).pw_dir", wrapper)
        wrapper = wrapper.replace("pwd.getpwuid(os.getuid()).pw_dir", 'os.environ["FIXTURE"]')
        git_probe = r"""
git() {
  if [ "${3:-}" = status ]; then
    local stage=before
    if [ -f "${work:-$FIXTURE}/runtime.zip" ] && [ -n "${work:-}" ]; then stage=after; fi
    if [ "${2##*/}-$stage" = "$RACE" ]; then touch "$FIXTURE/git-error"; return 128; fi
  fi
  command git "$@"
}
"""
        wrapper = wrapper.replace('require_release_origin() {', git_probe + 'require_release_origin() {')
        (scripts / "ci-native-qualify.sh").write_text(wrapper)

        def git(*args, repo=trusted):
            return subprocess.check_output(["git", "-c", "user.name=t", "-c", "user.email=t@example.invalid",
                                            *args], cwd=repo, text=True).strip()
        git("init", "-q", "-b", "main")
        if changelog is not None:
            (trusted / "CHANGELOG.md").write_text("Existing tracks.arm\nRemoved transport.stop\n")
            registry = Path("Sources/LogicProMCP/Server/OperationRegistry.swift")
            (trusted / registry).parent.mkdir(parents=True)
            shutil.copyfile(source.parent / registry, trusted / registry)
            listed = trusted / "docs/qualification/not-qualified-logic13.json"
            listed.parent.mkdir(parents=True)
            listed.write_text(json.dumps({"entries": [{"operation": "tracks.stack"}]}))
        git("remote", "add", "origin", f"https://github.com/{proof.REPO}")
        git("add", ".")
        git("commit", "-qm", "base")
        base = git("rev-parse", "HEAD")
        git("update-ref", "refs/remotes/origin/main", base)
        git("worktree", "add", "-q", "--detach", str(candidate), base)
        (candidate / "json.py").write_text('raise RuntimeError("candidate code executed")')
        if changelog is not None:
            (candidate / "CHANGELOG.md").write_text("Existing tracks.arm\n" + changelog)
        git("commit", "-qam", "head", repo=candidate)
        head = git("rev-parse", "HEAD", repo=candidate)
        git("checkout", "-q", "--detach", base, repo=candidate)
        git("merge", "--no-ff", "-qm", "merge", head, repo=candidate)
        sha = git("rev-parse", "HEAD", repo=candidate)
        with zipfile.ZipFile(self.root / "runtime.zip", "w") as archive:
            archive.writestr("candidate-sha.txt", sha)
            archive.writestr("LogicProMCP", '#!/bin/sh\ntouch "$FIXTURE/executed"\n')
        digest = hashlib.sha256((self.root / "runtime.zip").read_bytes()).hexdigest()
        data = fixture(sha, head, base, digest)
        data["jobpage"] = data["jobs"][0]
        data["artifacts"] = {"artifacts": [dict(data["artifact"], name="release-runtime-7-1", expired=False)]}
        message = f"Native PASS a=2 id=9 d={digest}"
        target = f"https://github.com/{proof.REPO}/actions/runs/7/attempts/2"
        data["published"] = [dict(data["statuses"][0], state="failure", id=42),
                             dict(data["statuses"][0], description=message, target_url=target, id=41)]
        data["changed"] = [dict(data["statuses"][0], state="failure")]
        data["ack"] = data["published"][1]
        data["unrelated"] = [dict(data["ack"], id=500-n, context=f"other-{n}") for n in range(100)]
        write(self.root, data)
        directory = self.root / ".cache/logic-pro-mcp/native"
        directory.mkdir(parents=True)
        def invoke(race="no", merge=sha, response="lost", reuse=True):
            args = ["/bin/bash", scripts / "ci-native-qualify.sh", merge, "7", candidate]
            if reuse:
                args.append("--reuse-only" if reuse is True else reuse)
            return subprocess.run(args, cwd=candidate, env={"PATH": os.environ["PATH"],
                                  "HOME": str(self.root / "different-home"), "RESPONSE": response,
                                  "FIXTURE": str(self.root), "PYTHONPATH": str(candidate), "RACE": race},
                                  input="fixture-token\n", text=True, capture_output=True, timeout=30)

        return SimpleNamespace(invoke=invoke, post=self.root / "post", settings=settings, data=data,
                               sha=sha, directory=directory, git=git, candidate=candidate, workflow=workflow,
                               base=base, digest=digest, target=target, message=message)

    def test_native_runner_receives_only_added_changelog_claims(self):
        publisher = self.publisher("- Fixed mixer.set_pan and `logic_audio analyze_file`.\n"
                                   "- Also `mixer.set_pan` and `tracks.solo`.\n")
        done = publisher.invoke(response="full", reuse=False)
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertEqual((self.root / "claims").read_text().strip(), "audio.analyze_file,mixer.set_pan,tracks.solo")

    def test_a_command_on_the_public_list_is_claimed_only_by_a_promise(self):
        for end, claims in ("", "mixer.set_pan"), (" <!-- claims: tracks.stack -->", "mixer.set_pan,tracks.stack"):
            with self.subTest(end=end):
                self.tearDown()
                self.setUp()
                publisher = self.publisher(f"- `tracks.stack` moves tracks, mixer.set_pan is faster.{end}\n")
                done = publisher.invoke(response="full", reuse=False)
                self.assertEqual(done.returncode, 0, done.stderr)
                self.assertEqual((self.root / "claims").read_text().strip(), claims)

    def test_native_runner_has_no_empty_claim_for_prose(self):
        publisher = self.publisher("- Updated documentation.\n")
        done = publisher.invoke(response="full", reuse=False)
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertEqual((self.root / "claims").read_text().strip(), "unset")

    def test_reissue_for_a_retry_and_read_only_verification_after_success(self):
        publisher = self.publisher()
        data = publisher.data
        successful(data)
        write(self.root, data)
        self.assertEqual(publisher.invoke(reuse="--verify-pass=2").returncode, 76)
        self.assertFalse(publisher.post.exists())
        done = publisher.invoke(reuse="--reuse-pass=2")
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertIn(publisher.message, publisher.post.read_text())
        self.assertFalse((self.root / "live").exists())
        publisher.post.unlink()
        data["run"].update(status="completed", conclusion="success", updated_at=at(55))
        write(self.root, data)
        done = publisher.invoke(reuse="--verify-pass=2")
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertFalse(publisher.post.exists() or (self.root / "live").exists())

        # Repeat with a receipt actually reissued on the completed attempt.
        page = data["jobpage"]
        page["jobs"].extend([dict(job, run_attempt=2) for job in page["jobs"]
                             if job["run_attempt"] == 1 and job["name"] != "release-build"])
        page["total_count"] = len(page["jobs"])
        latest = dict(data["ack"], created_at=at(45))
        data["statuses"].insert(0, latest)
        data["combined"]["statuses"] = [latest]
        write(self.root, data)
        done = publisher.invoke(reuse="--verify-pass=2")
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertFalse(publisher.post.exists() or (self.root / "live").exists())

    def finish_recovery(self, data, attempt=2):
        data["run"].update(run_attempt=attempt, status="completed", conclusion="success", updated_at=at(55))
        data[f"attempt-{attempt}"] = data["run"].copy()
        page = data["jobs"][0]
        retries = [dict(job, run_attempt=attempt, conclusion="success", steps=[], runner_id=57)
                   for job in page["jobs"] if job["run_attempt"] == 1 and job["conclusion"] != "success"]
        page["jobs"].extend(retries)
        page["total_count"] = len(page["jobs"])
        original = data["statuses"][0]
        latest = dict(original, id=41, created_at=at(45),
                      description=original["description"].replace("a=1 ", f"a={attempt} "),
                      target_url=original["target_url"][:-1] + str(attempt))
        data["statuses"].insert(0, latest)
        data["combined"]["statuses"] = [latest]

    def test_completed_capacity_recovery_verifies_read_only(self):
        publisher = self.publisher()
        done = publisher.invoke(response="full", reuse="--reuse-only")
        self.assertEqual(done.returncode, 0, done.stderr)
        publisher.post.unlink()
        self.finish_recovery(publisher.data)
        write(self.root, publisher.data)
        done = publisher.invoke(reuse="--verify-pass=2")
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertFalse(publisher.post.exists() or (self.root / "live").exists())

    def test_completed_capacity_recovery_rejects_real_failures_and_missing_retries(self):
        self.finish_recovery(self.data)
        self.check(self.data, capacity_retry=False)
        for number, name, mutation in (
                (1, "test-build", {"runner_id": 57}),
                (1, "test-build", {"conclusion": "failure"}),
                (1, "native-logic-e2e", {"steps": [{"name": "Real failure", "conclusion": "failure"}]}),
                (2, "native-logic-e2e", {"conclusion": "failure"}),
                (2, "test-build", {"conclusion": "failure"}),
                (2, "test-build", None)):
            changed = copy.deepcopy(self.data)
            page = changed["jobs"][0]
            job = next(j for j in page["jobs"] if j["run_attempt"] == number and j["name"] == name)
            if mutation:
                job.update(mutation)
            else:
                page["jobs"].remove(job)
                page["total_count"] -= 1
            with self.subTest(number=number, name=name, mutation=mutation), self.assertRaises(ValueError):
                self.check(changed, capacity_retry=False)

    def test_capacity_cancellation_alone_cannot_supply_a_pass(self):
        with self.assertRaises(ValueError):
            self.check(self.data, capacity_retry=False)
        self.data["run"].update(status="completed", conclusion="success")
        with self.assertRaises(ValueError):
            self.check(self.data, capacity_retry=False)

    def capacity_gap(self, data):
        # Run 49562723752: two unassigned builds, only the first attempt posted.
        data["run"].update(run_attempt=3)
        data["attempt-2"] = dict(data["attempt-1"], run_attempt=2, run_started_at=at(36), updated_at=at(39))
        page = data["jobs"][0]
        original = [job for job in page["jobs"] if job["run_attempt"] == 1]
        page["jobs"].extend(dict(job, run_attempt=2) for job in original if job["name"] != "release-build")
        release = next(job for job in original if job["name"] == "release-build")
        page["jobs"].append(dict(release, run_attempt=3))
        page["total_count"] = len(page["jobs"])
        return data

    def test_capacity_gap_reissues_and_verifies_the_live_pass(self):
        publisher = self.publisher()
        data = self.capacity_gap(publisher.data)
        ack = data["ack"]
        ack.update(description=ack["description"].replace("a=2 ", "a=3 "),
                   target_url=ack["target_url"][:-1] + "3")
        write(self.root, data)
        done = publisher.invoke(reuse="--reuse-pass=3", response="full")
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertIn(ack["description"], publisher.post.read_text())
        publisher.post.unlink()
        self.finish_recovery(data, attempt=3)
        write(self.root, data)
        done = publisher.invoke(reuse="--verify-pass=3")
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertFalse(publisher.post.exists() or (self.root / "live").exists())

    def test_recovery_requires_the_newly_cancelled_build(self):
        data = self.capacity_gap(self.data)
        page = data["jobs"][0]
        for job in page["jobs"]:
            if job["run_attempt"] == 1 and job["name"] == "test-build":
                job.update(conclusion="success", runner_id=57, runner_name="hosted")
            if job["run_attempt"] == 1 and job["name"] == "product-validation":
                job.update(conclusion="cancelled", labels=["ubuntu-latest"], steps=[], runner_id=0, runner_name="")
        # The first attempt only lost the aggregate. The second lost test-build.
        self.finish_recovery(data, attempt=3)
        write(self.root, data)
        with self.assertRaisesRegex(ValueError, "native consumer or shards"):
            proof.check(self.root, self.sha, 7, 3, IMAGE)
        retry = next(job for job in page["jobs"] if job["run_attempt"] == 3 and job["name"] == "product-validation")
        page["jobs"].append(dict(retry, name="test-build"))
        page["total_count"] += 1
        write(self.root, data)
        proof.check(self.root, self.sha, 7, 3, IMAGE)

    def test_silent_attempt_metadata(self):
        data = self.capacity_gap(self.data)
        write(self.root, data)
        proof.check(self.root, self.sha, 7, 3, IMAGE)
        for mutation in (dict(id=8), dict(run_attempt=1), dict(head_sha="other"), dict(event="push"),
                         dict(repository={"full_name": "other/repo"}), dict(path=".github/workflows/other.yml"),
                         dict(status="in_progress"), dict(conclusion="cancelled"), dict(conclusion="timed_out"),
                         dict(conclusion="success"), dict(run_started_at=at(34)), dict(updated_at=at(41)),
                         dict(updated_at=at(35))):
            write(self.root, {"attempt-2": dict(data["attempt-2"], **mutation)})
            with self.subTest(mutation=mutation), self.assertRaises(ValueError):
                proof.check(self.root, self.sha, 7, 3, IMAGE)

    def test_successful_origin_gap_rejects_real_build_failure(self):
        data = self.capacity_gap(self.data)
        data["attempt-1"]["conclusion"] = "success"
        for job in data["jobs"][0]["jobs"]:
            if job["run_attempt"] == 1:
                job.update(conclusion="success", steps=[], runner_id=57, runner_name="hosted")
        self.assert_gap_failure_rejected(data, 2)

    def assert_gap_failure_rejected(self, data, number):
        def check():
            write(self.root, data)
            proof.check(self.root, self.sha, 7, data["run"]["run_attempt"], IMAGE)

        check()
        shard = next(job for job in data["jobs"][0]["jobs"]
                     if job["run_attempt"] == number and job["name"] == "test-build")
        shard["conclusion"] = "failure"
        with self.assertRaisesRegex(ValueError, "test-build or a shard did not pass"):
            check()

    def test_multiple_receipt_gap_rejects_real_build_failure(self):
        self.assert_gap_failure_rejected(self.chain_fixture(), 3)

    def test_carried_receipt_requires_recovery_after_silent_failure(self):
        data = self.chain_fixture()
        data["statuses"].pop(0)
        data["combined"]["statuses"] = data["statuses"][:1]
        data["run"] = data["attempt-4"]
        page = data["jobs"][0]
        write(self.root, data)
        proof.check(self.root, self.sha, 7, 4, IMAGE)
        page["jobs"].remove(next(job for job in page["jobs"]
                                 if job["run_attempt"] == 4 and job["name"] == "test-build"))
        page["total_count"] -= 1
        write(self.root, data)
        with self.assertRaisesRegex(ValueError, "missing successful recovery"):
            proof.check(self.root, self.sha, 7, 4, IMAGE)

    def test_gap_native_failure_blocks_reuse(self):
        data = self.capacity_gap(self.data)
        write(self.root, data)
        proof.check(self.root, self.sha, 7, 3, IMAGE)
        original = data["statuses"][0]
        for state in ("failure", "error"):
            failed = dict(original, state=state, id=41, created_at=at(38), description="Native failed",
                          target_url=original["target_url"][:-1] + "2")
            data["combined"]["statuses"] = [failed]
            write(self.root, dict(data, statuses=[failed, *data["statuses"]]))
            with self.subTest(state=state), self.assertRaisesRegex(ValueError, "no live PASS"):
                proof.check(self.root, self.sha, 7, 3, IMAGE)

    def test_gap_native_failure_blocks_even_a_newer_reissue(self):
        data = self.capacity_gap(self.data)
        self.finish_recovery(data, attempt=3)
        data["statuses"][0]["id"] = 42
        write(self.root, data)
        proof.check(self.root, self.sha, 7, 3, IMAGE)
        for state in ("failure", "error"):
            failed = dict(data["statuses"][1], state=state, id=41, created_at=at(38),
                          target_url=data["statuses"][0]["target_url"][:-1] + "2")
            write(self.root, dict(data, statuses=[data["statuses"][0], failed, *data["statuses"][1:]]))
            with self.subTest(state=state), self.assertRaisesRegex(ValueError, "no live PASS"):
                proof.check(self.root, self.sha, 7, 3, IMAGE)

    def test_capacity_gap_requires_unchanged_conditions(self):
        data = self.capacity_gap(self.data)
        write(self.root, data)
        proof.check(self.root, self.sha, 7, 3, IMAGE)
        with self.assertRaisesRegex(ValueError, "no prior qualification"):
            proof.check(self.root, self.sha, 7, 3, [*IMAGE[:-1], 99])
        shard = next(job for job in data["jobs"][0]["jobs"]
                     if job["run_attempt"] == 2 and job["name"] == "test-build")
        shard["runner_id"] = 57
        write(self.root, data)
        with self.assertRaisesRegex(ValueError, "test-build or a shard did not pass"):
            proof.check(self.root, self.sha, 7, 3, IMAGE)

    def test_completed_capacity_recovery_requires_evidence_for_the_gap(self):
        self.data["attempt-2"] = dict(self.data["attempt-1"], run_attempt=2, run_started_at=at(36), updated_at=at(39))
        self.finish_recovery(self.data, attempt=3)
        write(self.root, self.data)
        with self.assertRaises(ValueError):
            proof.check(self.root, self.sha, 7, 3, IMAGE)

    def test_carried_receipt_cannot_hide_failed_current_consumer(self):
        data = successful(self.data)
        data["run"].update(status="completed", conclusion="success")
        page = data["jobs"][0]
        consumer = next(job for job in page["jobs"] if job["name"] == "native-logic-e2e")
        page["jobs"].append(dict(consumer, run_attempt=2, conclusion="failure"))
        page["total_count"] += 1
        with self.assertRaises(ValueError):
            self.check(data, capacity_retry=False)

    def test_only_successful_attempts_and_native_jobs_can_supply_a_pass(self):
        data = successful(self.data)
        self.check(data, capacity_retry=False)
        for conclusion in ("failure", "cancelled", "timed_out"):
            changed = copy.deepcopy(data)
            changed["attempt-1"]["conclusion"] = conclusion
            with self.subTest(conclusion=conclusion), self.assertRaises(ValueError):
                self.check(changed, capacity_retry=False)
        for name in ("test-build", "product-validation", "native-logic-e2e"):
            changed = copy.deepcopy(data)
            next(j for j in changed["jobs"][0]["jobs"] if j["name"] == name)["conclusion"] = "failure"
            with self.subTest(job=name), self.assertRaises(ValueError):
                self.check(changed, capacity_retry=False)

    def chain_fixture(self):
        gap = [dict(job, run_attempt=3) for job in self.data["jobs"][0]["jobs"] if job["run_attempt"] == 1]
        data = successful(self.data)
        data["attempt-3"] = dict(data["attempt-1"], run_attempt=3, conclusion="failure",
                                 run_started_at=at(43), updated_at=at(45))
        data["run"].update(run_attempt=5, run_started_at=at(55))
        page = data["jobs"][0]
        original = [job for job in page["jobs"] if job["run_attempt"] == 1]
        page["jobs"] = original + gap
        for n, minute in ((2, 36), (4, 45)):
            row = data["statuses"][0]
            updated = dict(row, id=40+n, target_url=row["target_url"].rsplit("/", 1)[0] + f"/{n}",
                           description=f"Native PASS a={n} id=9 d=" + "0"*64, created_at=at(minute+2))
            data["statuses"].insert(0, updated)
            data["combined"]["statuses"] = [updated]
            data[f"attempt-{n}"] = dict(data["attempt-1"], run_attempt=n, run_started_at=at(minute),
                                        updated_at=at(minute+7))
            page["jobs"].extend(dict(job, run_attempt=n) for job in original)
        page["total_count"] = len(page["jobs"])
        return data

    def test_intermediate_bindings(self):
        data = self.chain_fixture()
        write(self.root, data)
        proof.check(self.root, self.sha, 7, 5, IMAGE)
        for mutation in (dict(state="failure"), dict(creator=dict(data["statuses"][1]["creator"], id=1)),
                         dict(creator=dict(data["statuses"][1]["creator"], login="someone")),
                         dict(target_url="wrong"), dict(description="Native PASS a=2 id=9 d=" + "1"*64),
                         dict(description="Native PASS a=2 id=8 d=" + "0"*64), dict(id=45),
                         dict(created_at=at(35)), dict(created_at=at(43))):
            changed = copy.deepcopy(data)
            changed["statuses"][1].update(mutation)
            write(self.root, changed)
            with self.subTest(mutation=mutation), self.assertRaises(ValueError):
                proof.check(self.root, self.sha, 7, 5, IMAGE)

    def test_intermediate_attempt_identity(self):
        data = self.chain_fixture()
        for mutation in (dict(id=8), dict(run_attempt=3), dict(head_sha="other"), dict(status="queued"),
                         dict(conclusion="failure"), dict(updated_at=at(46))):
            changed = copy.deepcopy(data)
            changed["attempt-2"].update(mutation)
            write(self.root, changed)
            with self.subTest(mutation=mutation), self.assertRaises(ValueError):
                proof.check(self.root, self.sha, 7, 5, IMAGE)

    def test_intermediate_attempt_order(self):
        data = self.chain_fixture()
        row = data["statuses"][1]
        row.update(description=row["description"].replace("a=2", "a=6"), target_url=row["target_url"][:-1]+"6")
        write(self.root, data)
        with self.assertRaises(ValueError):
            proof.pass_chain(self.root, 7, 5)

    def test_missing_original_start(self):
        data = self.chain_fixture()
        data["statuses"].pop()
        write(self.root, data)
        with self.assertRaisesRegex(ValueError, "no trusted start"):
            proof.pass_chain(self.root, 7, 5)

    def test_only_the_pinned_installed_resources_can_be_reused(self):
        publisher = self.publisher()
        (publisher.settings / "New Empty Plug-in").mkdir()
        done = publisher.invoke()
        self.assertEqual(done.returncode, 76, done.stderr)
        self.assertFalse(publisher.post.exists())
        (publisher.settings / "New Empty Plug-in").rmdir()
        done = publisher.invoke(race="resources")
        self.assertEqual(done.returncode, 76, done.stderr)
        self.assertFalse(publisher.post.exists())

    def test_failed_only_live_retry_does_not_need_a_rebuilt_release(self):
        publisher = self.publisher()
        for mode in ("native", "test-build", "running", "too-early"):
            with self.subTest(mode=mode):
                page = copy.deepcopy(publisher.data["jobpage"])
                rows = page["jobs"]
                carried = rows.pop()
                active = dict(carried, runner_id=105, status="in_progress", conclusion=None,
                              started_at=at(41), completed_at=None)
                previous = {j["name"]: j for j in rows}
                if mode == "native":
                    for name in ("test-build", "product-validation"):
                        previous[name].update(status="completed", conclusion="success", steps=[], runner_id=57)
                    rows.append(dict(active, name="native-logic-e2e", steps=[
                        dict(name=proof.CONSUMERS["native-logic-e2e"], status="in_progress", conclusion=None)]))
                else:
                    previous["test-build"].update(conclusion="failure")
                    rows.append(dict(previous["change-scope"], run_attempt=2))
                    if mode == "test-build":
                        rows.append(dict(active, name="test-build", status="completed",
                                         conclusion="success", completed_at=at(42)))
                    else:
                        rows.append(dict(active, name="test-build", runner_id=105 if mode == "running" else 0))
                page["total_count"] = len(rows)
                write(self.root, {"jobpage": page})
                publisher.post.unlink(missing_ok=True)
                live = self.root / "live"
                live.unlink(missing_ok=True)
                done = publisher.invoke(response="full", reuse=False)
                if mode == "too-early":
                    self.assertEqual(done.returncode, 75, done.stderr)
                    self.assertFalse(publisher.post.exists() or live.exists())
                else:
                    self.assertEqual(done.returncode, 0, done.stderr)
                    self.assertTrue(live.exists())
                    self.assertIn(publisher.message, publisher.post.read_text())

    def test_early_rerun_with_no_release_information_cannot_reuse(self):
        publisher = self.publisher()
        pages = publisher.data["jobpage"]
        rows = pages["jobs"]
        release = rows.pop()
        current = dict(release, name="change-scope", status="in_progress", conclusion=None,
                       started_at=at(41), completed_at=None)
        rows.append(current)
        write(self.root, {"jobpage": pages})
        done = publisher.invoke()
        self.assertEqual(done.returncode, 76, done.stderr)
        self.assertFalse(publisher.post.exists())
        # An aggregate can start on failure. Only success proves the release.
        current.update(name="product-validation", runner_id=105)
        write(self.root, {"jobpage": pages})
        self.assertEqual(publisher.invoke().returncode, 76)
        current.update(name="product-validation", runner_id=105, status="completed",
                       conclusion="success", completed_at=at(42))
        write(self.root, {"jobpage": pages})
        done = publisher.invoke()
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertIn("state success", publisher.post.read_text())

    def test_a_trusted_success_on_the_next_page_is_not_overwritten(self):
        publisher = self.publisher()
        write(self.root, {"statuses": publisher.data["published"]})
        done = publisher.invoke("page", response="full", reuse=False)
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertFalse(publisher.post.exists() or (self.root / "live").exists())
        self.assertIn("&page=2", (self.root / "calls").read_text())

    def test_paged_proof_and_readback_do_not_require_a_second_post(self):
        publisher = self.publisher()
        done = publisher.invoke("page")
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertEqual(len(publisher.post.read_text().splitlines()), 1)
        self.assertIn("state success", publisher.post.read_text())

    def test_failure_cleanup_respects_paged_success_or_unknown_history(self):
        publisher = self.publisher()
        for race in ("late-page", "unreadable-page", "broken-page"):
            with self.subTest(race=race):
                publisher.post.unlink(missing_ok=True)
                done = publisher.invoke(race, reuse=False)
                self.assertNotEqual(done.returncode, 0)
                writes = publisher.post.read_text().splitlines()
                self.assertEqual(len(writes), 1, writes)
                self.assertIn("state pending", writes[0])
                self.assertFalse((self.root / "live").exists())

    def test_an_incomplete_status_read_is_not_permission_to_publish(self):
        publisher = self.publisher()
        done = publisher.invoke("page-error", response="full", reuse=False)
        self.assertEqual(done.returncode, 79, done.stderr)
        self.assertFalse(publisher.post.exists() or (self.root / "live").exists())

    def test_failed_status_probe_never_counts_as_a_clean_tree(self):
        publisher = self.publisher()
        for tree in ("trusted", "candidate"):
            for stage in ("before", "after"):
                with self.subTest(tree=tree, stage=stage):
                    publisher.post.unlink(missing_ok=True)
                    (self.root / "git-error").unlink(missing_ok=True)
                    done = publisher.invoke(f"{tree}-{stage}")
                    self.assertTrue((self.root / "git-error").exists(), done.stderr)
                    self.assertNotEqual(done.returncode, 0, done.stderr)
                    self.assertFalse(publisher.post.exists())

    def test_publisher_rechecks_before_posting_and_never_executes_a_candidate_in_reuse_mode(self):
        publisher = self.publisher()
        sha, data, invoke, directory = publisher.sha, publisher.data, publisher.invoke, publisher.directory
        git, candidate, workflow = publisher.git, publisher.candidate, publisher.workflow
        base, digest, target, message = publisher.base, publisher.digest, publisher.target, publisher.message
        with (directory / f"{sha}.lock").open("a") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX)
            blocked = invoke()
            self.assertEqual(blocked.returncode, 75, blocked.stderr)
        row = data["statuses"][0]
        (directory / f"{sha}-7").write_text(proof.binding(sha, row["target_url"], row["description"], IMAGE))
        write(self.root, {"statuses": [row]})
        self.assertEqual(invoke().returncode, 76, "an apparent local proof cannot replace the trusted start")
        write(self.root, data)
        self.assertEqual(invoke("yes").returncode, 76, "the second proof must catch a later failure")
        (candidate / workflow).write_text("name: changed consumer\n")
        git("commit", "-qam", "different guards", repo=candidate)
        changed = git("rev-parse", "HEAD", repo=candidate)
        git("checkout", "-q", "--detach", base, repo=candidate)
        git("merge", "--no-ff", "-qm", "other merge", changed, repo=candidate)
        other = git("rev-parse", "HEAD", repo=candidate)
        original_zip = (self.root / "runtime.zip").read_bytes()
        with zipfile.ZipFile(self.root / "runtime.zip", "w") as archive:
            archive.writestr("candidate-sha.txt", other)
            archive.writestr("LogicProMCP", '#!/bin/sh\ntouch "$FIXTURE/executed"\n')
        alternate_digest = hashlib.sha256((self.root / "runtime.zip").read_bytes()).hexdigest()
        alternate = fixture(other, changed, base, alternate_digest)
        write(self.root, {"run": alternate["run"], "attempt-1": alternate["attempt-1"],
                          "jobpage": alternate["jobs"][0], "combined": alternate["combined"],
                          "statuses": alternate["statuses"],
                          "published": [dict(alternate["statuses"][0], target_url=target, id=41,
                                             description=f"Native PASS a=2 id=9 d={alternate_digest}")],
                          "artifacts": {"artifacts": [dict(alternate["artifact"], name="release-runtime-7-1",
                                                           expired=False)]}})
        self.assertEqual(invoke(merge=other).returncode, 76)
        self.assertFalse((self.root / "post").exists())
        (self.root / "runtime.zip").write_bytes(original_zip)
        git("checkout", "-q", "--detach", sha, repo=candidate)
        write(self.root, data)
        done = invoke("lock")
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertTrue((self.root / "contended").exists())
        self.assertFalse((self.root / "live").exists() or (self.root / "executed").exists())
        self.assertEqual((self.root / "post").read_text().splitlines(), [
            f"POST repos/{proof.REPO}/statuses/{sha} state success context {proof.CONTEXT} "
            f"description {message} target_url {target}"])
        calls = (self.root / "calls").read_text().splitlines()
        self.assertTrue(calls[-1].endswith(f"/commits/{sha}/statuses?per_page=100"))
        self.assertTrue(calls[-3].endswith("/actions/runs/7"))

        post = self.root / "post"
        for response, code in (("ack", 0), ("uncertain", 79)):
            post.unlink()
            done = invoke(response=response)
            self.assertEqual(done.returncode, code, done.stderr)
            self.assertEqual(len(post.read_text().splitlines()), 1)
            self.assertIn("state success", post.read_text())
            self.assertNotIn("502", done.stderr)

        post.unlink()
        write(self.root, {"statuses": data["published"]})
        done = invoke(reuse=False)
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertFalse(post.exists() or (self.root / "live").exists())

        write(self.root, data)
        done = invoke(reuse=False)
        self.assertNotEqual(done.returncode, 0, "a lost pending POST must not start the candidate")
        self.assertFalse((self.root / "live").exists())
        self.assertIn("state pending", post.read_text())
        self.assertIn("i=" + proof.binding(sha, target, message, IMAGE), post.read_text())

        for race, code in (("no", 0), ("app", 1)):
            post.unlink()
            (self.root / "live").unlink(missing_ok=True)
            done = invoke(race=race, response="full", reuse=False)
            self.assertEqual(done.returncode, code, done.stderr)
            self.assertTrue((self.root / "live").exists())
            writes = post.read_text().splitlines()
            self.assertEqual(len(writes), 2)
            self.assertIn("state pending", writes[0])
            self.assertIn("i=" + proof.binding(sha, target, message, IMAGE), writes[0])
            self.assertIn("state success" if code == 0 else "state failure", writes[1])


if __name__ == "__main__":
    unittest.main()
