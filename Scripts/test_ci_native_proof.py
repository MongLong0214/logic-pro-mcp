#!/usr/bin/env python3
"""Exercise the trusted publisher with an offline API, real merge commits and a real ZIP."""
import copy
import hashlib
import json
import os
import plistlib
import subprocess
import tempfile
import unittest
import zipfile
from pathlib import Path

import ci_native_proof as proof


def at(minute):
    return f"2026-12-01T00:{minute:02d}:00Z"


def fixture(sha, head, base, digest, shards=2):
    run = dict(id=7, event="pull_request", repository={"full_name": proof.REPO}, path=".github/workflows/ci.yml",
               head_sha=head, run_attempt=2, status="in_progress", conclusion=None, run_started_at=at(40),
               pull_requests=[dict(head={"sha": head}, base=dict(sha=base, ref="main",
                              repo={"url": f"https://api.github.com/repos/{proof.REPO}"}))])
    previous = dict(run, status="completed", conclusion="failure", run_attempt=1,
                    run_started_at=at(0), updated_at=at(35))
    status = dict(context=proof.CONTEXT, id=40, state="success",
                  target_url=f"https://github.com/{proof.REPO}/actions/runs/7/attempts/1",
                  description=f"Native PASS a=1 id=9 d={digest}", created_at=at(15))
    jobs = []
    for name in sorted(proof.PRODUCERS | set(proof.CONSUMERS) | {f"test-shards ({i})" for i in range(shards)}):
        job = dict(run_id=7, run_attempt=1, head_sha=head, name=name, started_at=at(1), completed_at=at(8),
                   status="completed", conclusion="success", steps=[], runner_name="hosted", runner_id=57)
        if name == "test-shards (1)":
            job.update(conclusion="cancelled", labels=["macos-15"], runner_id=0, runner_name="")
        if name in proof.CONSUMERS:
            job.update(conclusion="failure", steps=[dict(name=proof.CONSUMERS[name], conclusion="failure")])
        jobs.append(job)
    jobs.append(dict(next(j for j in jobs if j["name"] == "release-build"), run_attempt=2))
    return dict(run=run, previous=previous, jobs=[dict(total_count=len(jobs), jobs=jobs)],
                artifact={"id": 9, "digest": "sha256:" + digest}, manifest={"logic": {"version": "13.0", "build": "7801"}},
                combined=dict(sha=sha, repository=run["repository"], statuses=[status]),
                statuses=[dict(status, creator=dict(login="MongLong0214", id=97578200))])


def write(work, data):
    for key, value in data.items():
        (work / f"{key}.json").write_text(json.dumps(value))


INSTALLED = dict(CFBundleIdentifier="com.apple.logic10", CFBundleShortVersionString="13.0", CFBundleVersion="7801")


class NativeProof(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.root = Path(folder.name)
        self.sha = "c" * 40
        self.data = fixture(self.sha, "a" * 40, "b" * 40, "0" * 64)

    def check(self, data, installed=INSTALLED):
        write(self.root, data)
        proof.check(self.root, self.sha, 7, 2, installed)

    def test_only_unassigned_shards_or_the_unassigned_aggregate_are_reusable(self):
        self.check(self.data)
        data = fixture(self.sha, "a" * 40, "b" * 40, "0" * 64, 4)
        rows = data["jobs"][0]["jobs"]
        data["jobs"] = [dict(total_count=len(rows), jobs=part) for part in (rows[:6], rows[6:])]
        self.check(data)
        jobs = {j["name"]: j for j in rows}
        jobs["test-shards (1)"].update(conclusion="success", runner_id=7, runner_name="hosted")
        jobs["product-validation"].update(conclusion="cancelled", runner_name="", runner_id=0,
                                           labels=["macos-15"], steps=[])
        self.check(data)

    def test_status_artifact_release_and_attempt_mismatches_require_a_new_run(self):
        for path, value in (
            ("combined.sha", "e" * 40), ("combined.repository.full_name", "other/repo"),
            ("previous.id", 99), ("previous.run_attempt", 0), ("previous.status", "queued"),
            ("previous.head_sha", "d" * 40), ("previous.conclusion", "cancelled"),
            ("previous.path", ".github/workflows/other.yml"), ("previous.updated_at", at(14)),
            ("previous.updated_at", at(41)), ("previous.run_started_at", at(16)),
            ("statuses.0.creator.id", 33), ("statuses.0.creator.login", "someone"),
            ("statuses.0.id", 999), ("statuses.0.state", "failure"), ("statuses.0.context", "other"),
            ("statuses.0.description", "Native PASS"), ("statuses.0.target_url", "wrong"),
            ("artifact.id", 10), ("artifact.digest", "sha256:" + "1" * 64),
            ("jobs.0.total_count", 101), ("manifest.logic.version", "13.1"), ("manifest.logic.build", "7900"),
        ):
            with self.subTest(path=path, value=value), self.assertRaises(ValueError):
                data = copy.deepcopy(self.data)
                row = data
                for key in path.split(".")[:-1]:
                    row = row[int(key) if key.isdigit() else key]
                row[path.split(".")[-1]] = value
                self.check(data)
        with self.assertRaises(ValueError):
            self.check(self.data, dict(INSTALLED, CFBundleIdentifier="other"))
        self.data["statuses"].insert(0, dict(self.data["statuses"][0], state="pending", id=41))
        with self.assertRaises(ValueError):
            self.check(self.data)

    def test_no_reuse_for_a_real_failure_or_ambiguous_history(self):
        for name, change in (
            ("test-shards (1)", {"runner_id": 4}), ("test-shards (1)", {"steps": [{"name": "started"}]}),
            ("test-shards (1)", {"runner_name": "assigned"}), ("test-shards (1)", {"labels": ["linux"]}),
            ("test-shards (1)", {"conclusion": "success"}), ("test-shards (0)", {"conclusion": "failure"}),
            ("test-shards (1)", {"name": "test-shards (0)"}), ("test-build", {"status": "in_progress"}),
            ("canon-locales", {"conclusion": "failure"}), ("release-build", {"conclusion": "skipped"}),
            ("product-validation", {"steps": [dict(name="Merge coverage", conclusion="failure")]}),
            ("native-logic-e2e", {"conclusion": "timed_out"}), ("build", {"head_sha": "other"}),
            ("build", {"run_id": 1}), ("build", {"name": "new job"}),
        ):
            with self.subTest(name=name, change=change), self.assertRaises(ValueError):
                data = copy.deepcopy(self.data)
                next(j for j in data["jobs"][0]["jobs"] if j["name"] == name).update(change)
                self.check(data)


    def test_publisher_rechecks_before_posting_and_never_executes_a_candidate_in_reuse_mode(self):
        # Replace network calls and the installed plist only. The wrapper validates
        # two actual Git parents, the artifact bytes, the SHA inside and both API reads.
        trusted, candidate = self.root / "trusted", self.root / "candidate"
        source = Path(__file__).resolve().parent
        scripts = trusted / "Scripts"
        scripts.mkdir(parents=True)
        (trusted / "docs/canon").mkdir(parents=True)
        (trusted / "docs/canon/MANIFEST.json").write_text(json.dumps(self.data["manifest"]))
        (self.root / "Info.plist").write_bytes(plistlib.dumps(INSTALLED))
        (scripts / "release-qualify.sh").write_text('touch "$FIXTURE/live"; exit 8\n')
        helper = (source / "ci_native_proof.py").read_text()
        (scripts / "ci_native_proof.py").write_text(helper.replace(
            "/Applications/Logic Pro.app/Contents/Info.plist", str(self.root / "Info.plist")))
        wrapper = (source / "ci-native-qualify.sh").read_text()
        stub = r"""
trusted_api() {
  echo "$*" >> "$FIXTURE/calls"
  local reply
  case "$1 $2" in
    "GET repos/$REPO/actions/runs/7") reply=run ;;
    "GET repos/$REPO/actions/runs/7/attempts/2") reply=run ;;
    "GET repos/$REPO/actions/runs/7/attempts/1") reply=previous ;;
    "GET repos/$REPO/actions/runs/7/jobs?"*) reply=jobpage ;;
    "GET repos/$REPO/actions/runs/7/artifacts?"*) reply=artifacts ;;
    "GET repos/$REPO/actions/artifacts/9/zip") cat "$FIXTURE/runtime.zip"; return ;;
    "GET repos/$REPO/commits/$SHA/status?"*) reply=combined ;;
    "GET repos/$REPO/commits/$SHA/statuses?"*)
      reply=statuses
      if [ -e "$FIXTURE/post" ]; then reply=published
      elif [ -f "$work/runtime.zip" ] && [ "$RACE" = yes ]; then reply=changed; fi ;;
    "POST repos/$REPO/statuses/$SHA") echo "$*" >> "$FIXTURE/post"; return ;;
    *) echo "unexpected API call $*" >&2; exit 99 ;;
  esac
  cat "$FIXTURE/$reply.json"
}
"""
        wrapper = wrapper[:wrapper.index("trusted_api() {")] + stub + wrapper[wrapper.index("post_status() {"):]
        wrapper = wrapper.replace('git -C "$TRUSTED_ROOT" fetch --quiet origin main', ":")
        self.assertNotIn(" fetch ", wrapper)
        (scripts / "ci-native-qualify.sh").write_text(wrapper)

        def git(*args, repo=trusted):
            return subprocess.check_output(["git", "-c", "user.name=t", "-c", "user.email=t@example.invalid",
                                            *args], cwd=repo, text=True).strip()
        git("init", "-q", "-b", "main")
        git("remote", "add", "origin", f"https://github.com/{proof.REPO}")
        git("add", ".")
        git("commit", "-qm", "base")
        base = git("rev-parse", "HEAD")
        git("update-ref", "refs/remotes/origin/main", base)
        git("worktree", "add", "-q", "--detach", str(candidate), base)
        git("commit", "-qm", "head", "--allow-empty", repo=candidate)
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
        data["published"] = [dict(data["statuses"][0], description=message, target_url=target, id=41)]
        data["changed"] = [dict(data["statuses"][0], state="failure")]
        write(self.root, data)
        for race in ("yes", "no"):
            done = subprocess.run(["/bin/bash", scripts / "ci-native-qualify.sh", sha, "7", candidate, "--reuse-only"],
                                  env={"PATH": os.environ["PATH"], "FIXTURE": str(self.root), "RACE": race},
                                  input="fixture-token\n", text=True, capture_output=True, timeout=30)
            self.assertEqual(done.returncode, 76 if race == "yes" else 0, done.stderr)
            self.assertFalse((self.root / "live").exists() or (self.root / "executed").exists())
            if race == "yes":
                self.assertFalse((self.root / "post").exists())
        self.assertEqual((self.root / "post").read_text().splitlines(), [
            f"POST repos/{proof.REPO}/statuses/{sha} state success context {proof.CONTEXT} "
            f"description {message} target_url {target}"])
        calls = (self.root / "calls").read_text().splitlines()
        self.assertTrue(calls[-1].endswith(f"/commits/{sha}/statuses?per_page=100"))
        self.assertTrue(calls[-3].endswith("/actions/runs/7"))


if __name__ == "__main__":
    unittest.main()
