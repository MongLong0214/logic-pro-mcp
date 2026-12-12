#!/usr/bin/env python3
"""Exercise the trusted publisher with an offline API, real merge commits and a real ZIP."""
import copy
import hashlib
import json
import os
import fcntl
import subprocess
import tempfile
import unittest
import zipfile
from pathlib import Path
from unittest import mock

import ci_native_proof as proof


def at(minute):
    return f"2026-12-01T00:{minute:02d}:00Z"


IMAGE = ["com.apple.logic10", "98.7", "65432", "plist-hash", 1, 2, 3]
WORKFLOW = Path(__file__).resolve().parents[1] / ".github/workflows/ci.yml"
SHARDS = proof.protected_shards(WORKFLOW.read_text())


def fixture(sha, head, base, digest, shards=len(SHARDS)):
    run = dict(id=7, event="pull_request", repository={"full_name": proof.REPO}, path=".github/workflows/ci.yml",
               head_sha=head, run_attempt=2, status="in_progress", conclusion=None, run_started_at=at(40),
               pull_requests=[dict(head={"sha": head}, base=dict(sha=base, ref="main",
                              repo={"url": f"https://api.github.com/repos/{proof.REPO}"}))])
    previous = dict(run, status="completed", conclusion="failure", run_attempt=1,
                    run_started_at=at(0), updated_at=at(35))
    status = dict(context=proof.CONTEXT, id=40, state="success",
                  target_url=f"https://github.com/{proof.REPO}/actions/runs/7/attempts/1",
                  description=f"Native PASS a=1 id=9 d={digest}", created_at=at(15))
    creator = dict(login="MongLong0214", id=97578200)
    fingerprint = proof.binding(sha, status["target_url"], status["description"], IMAGE)
    start = dict(status, state="pending", id=39, created_at=at(10), creator=creator,
                 description=f"Native RUN a=1 id=9 i={fingerprint}")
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
                artifact={"id": 9, "digest": "sha256:" + digest}, manifest={"logic": {"version": IMAGE[1], "build": IMAGE[2]}},
                combined=dict(sha=sha, repository=run["repository"], statuses=[status]),
                statuses=[dict(status, creator=creator), start])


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

    def check(self, data, image=IMAGE, expected=SHARDS):
        write(self.root, data)
        proof.check(self.root, self.sha, 7, 2, image, expected)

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

    def test_exact_protected_matrix(self):
        for count in (2, 4):
            data = fixture(self.sha, "a" * 40, "b" * 40, "0" * 64, count)
            job = "\n  test-shards:\n      matrix:\n        shard: "
            expected = proof.protected_shards(job + json.dumps(list(range(count))))
            self.check(data, expected=expected)
            with self.assertRaises(ValueError):
                self.check(data, expected=proof.protected_shards(job + json.dumps(list(range(6 - count)))))
        for workflow in ("", job + "[0]", job + "[0, 0]", job + "[0, 1]\n        exclude: []",
                         job + "[0, 1]\n        shard: [0, 1]"):
            with self.subTest(workflow=workflow), self.assertRaises(ValueError):
                proof.protected_shards(workflow)

    def test_only_unassigned_shards_or_the_unassigned_aggregate_are_reusable(self):
        self.check(self.data)
        data = fixture(self.sha, "a" * 40, "b" * 40, "0" * 64)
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
        workflow = Path(".github/workflows/ci.yml")
        (trusted / workflow).parent.mkdir(parents=True)
        (trusted / workflow).write_text((source.parent / workflow).read_text())
        (trusted / "json.py").write_text('raise RuntimeError("isolated Python is required")')
        (scripts / "release-qualify.sh").write_text(
            'touch "$FIXTURE/live"\n'
            'echo wrong > "$FIXTURE/before.json"\n'
            'echo wrong > "$FIXTURE/after.json"\n'
            'exit 0\n')
        helper = (source / "ci_native_proof.py").read_text()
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
    "GET repos/$REPO/actions/runs/7/attempts/2") reply=run ;;
    "GET repos/$REPO/actions/runs/7/attempts/1") reply=previous ;;
    "GET repos/$REPO/actions/runs/7/jobs?"*) reply=jobpage ;;
    "GET repos/$REPO/actions/runs/7/artifacts?"*) reply=artifacts ;;
    "GET repos/$REPO/actions/artifacts/9/zip") cat "$FIXTURE/runtime.zip"; return ;;
    "GET repos/$REPO/commits/$SHA/status?"*) reply=combined ;;
    "GET repos/$REPO/commits/$SHA/statuses?"*)
      reply=statuses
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
        (candidate / "json.py").write_text('raise RuntimeError("candidate code executed")')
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
        write(self.root, data)
        directory = self.root / ".cache/logic-pro-mcp/native"
        directory.mkdir(parents=True)
        def invoke(race="no", merge=sha, response="lost", reuse=True):
            args = ["/bin/bash", scripts / "ci-native-qualify.sh", merge, "7", candidate]
            if reuse:
                args.append("--reuse-only")
            return subprocess.run(args, cwd=candidate, env={"PATH": os.environ["PATH"],
                                  "HOME": str(self.root / "different-home"), "RESPONSE": response,
                                  "FIXTURE": str(self.root), "PYTHONPATH": str(candidate), "RACE": race},
                                  input="fixture-token\n", text=True, capture_output=True, timeout=30)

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
        alternate = fixture(other, changed, base, digest)
        write(self.root, {"run": alternate["run"], "previous": alternate["previous"],
                          "jobpage": alternate["jobs"][0], "combined": alternate["combined"]})
        self.assertEqual(invoke(merge=other).returncode, 76)
        self.assertFalse((self.root / "post").exists())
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
