"""Verify native PASS provenance across attempts of the same CI run.

The caller has already checked the active run, its ordered parents and the release artifact.
This code runs from protected main and reads only data. Any uncertainty requires fresh qualification.
"""
import hashlib
import json
import plistlib
import re
import subprocess
import sys
from datetime import datetime
from pathlib import Path

REPO = "MongLong0214/logic-pro-mcp"
CONTEXT = "logic-native-e2e"
APP = Path("/Applications/Logic Pro.app")
CONSUMERS = {"product-validation": "Require complete product producers",
             "native-logic-e2e": "Require successful exact-artifact native Logic qualification",
             "build": "Product validation must pass"}
SHARDS = {f"test-shards ({index})" for index in range(4)}
# GitHub never expands the matrix of a skipped job: the API lists it once, under this literal name.
SKIPPED_SHARDS = "test-shards (${{ matrix.shard }})"
PRODUCERS = {"change-scope", "release-build", "linux-listing", "canon-locales", "test-build"} | SHARDS


def require(condition, reason):
    if not condition:
        raise ValueError(reason)


def timestamp(text):
    value = datetime.fromisoformat(text.replace("Z", "+00:00"))
    require(value.tzinfo is not None, "missing time zone")
    return value


def unassigned(job, label):
    return (job["conclusion"] == "cancelled" and job["labels"] == [label]
            and type(job["runner_id"]) is int and job["runner_id"] == 0
            and job["runner_name"] == "" and job["steps"] == [])


def attempt_jobs(pages, run_id, attempt, head):
    rows = [job for page in pages for job in page["jobs"]]
    require(all(page["total_count"] == len(rows) for page in pages), "incomplete job history")
    jobs = {}
    for job in rows:
        if job["run_attempt"] != attempt:
            continue
        name = job["name"]
        require(job["run_id"] == run_id and job["head_sha"] == head and job["status"] == "completed"
                and name not in jobs, "ambiguous job identity")
        jobs[name] = job
    return jobs


def check_cancellations(pages, run_id, attempt, head):
    jobs = attempt_jobs(pages, run_id, attempt, head)
    shards = {SKIPPED_SHARDS} if SKIPPED_SHARDS in jobs else SHARDS
    require(set(jobs) == PRODUCERS - SHARDS | shards | set(CONSUMERS), "incomplete or unexpected job set")
    require(all(jobs[name]["conclusion"] == "success" for name in PRODUCERS - SHARDS - {"test-build"}),
            "producer did not succeed")
    # A started macOS job (the coverage compile or a shard) must succeed even if the aggregate
    # was never assigned.
    cancelled = unassigned(jobs["test-build"], "macos-15")
    require(cancelled or jobs["test-build"]["conclusion"] == "success", "test-build or a shard did not pass")
    # The shards are skipped as one job exactly when test-build never got a runner.
    require(cancelled == (SKIPPED_SHARDS in jobs), "shards do not match the test-build result")
    if cancelled:
        skipped = jobs[SKIPPED_SHARDS]
        require(skipped["conclusion"] == "skipped" and not skipped["runner_id"] and not skipped["runner_name"]
                and skipped["steps"] == [], "the skipped shards started")
    else:
        lost = {name for name in SHARDS if unassigned(jobs[name], "macos-15")}
        require(all(jobs[name]["conclusion"] == "success" for name in SHARDS - lost),
                "test-build or a shard did not pass")
        cancelled = bool(lost)
    aggregate_cancelled = unassigned(jobs["product-validation"], "ubuntu-latest")
    require(cancelled or aggregate_cancelled, "no unassigned cancellation")
    # These steps check predecessor results before coverage or native validation can begin.
    for name, step in CONSUMERS.items():
        job = jobs[name]
        if name == "product-validation" and aggregate_cancelled:
            continue
        # Native does not wait for the tests, so its own consumer can pass in this attempt.
        if name == "native-logic-e2e" and job["conclusion"] == "success":
            continue
        failures = [s["name"] for s in job["steps"] if s["conclusion"] not in ("success", "skipped")]
        require(job["conclusion"] == "failure" and failures == [step], f"unexpected failure in {name}")
    return jobs


def verify_resources(manifest):
    """Use the protected extractor and only the committed data from the candidate."""
    import runpy
    canon = runpy.run_path(str(Path(__file__).resolve().with_name("logic_canon.py")))
    problems = canon["drift_offline"](manifest)
    require(not problems, f"unsupported installation manifest: {problems}")
    problems = canon["drift_host"](manifest, str(APP))
    require(not problems, f"installed resources have changed: {problems}")


def verify_carry(work, run_id, attempt, origin, *, live=False):
    """An absent release producer alone says nothing while jobs are still appearing."""
    run = json.loads((work / "run.json").read_text(encoding="utf-8"))
    current = json.loads((work / "attempt.json").read_text(encoding="utf-8"))
    require(0 < origin < attempt and current["id"] == run_id and current["run_attempt"] == attempt
            and current["head_sha"] == run["head_sha"] and current["run_started_at"] == run["run_started_at"],
            "wrong current attempt")
    started = timestamp(current["run_started_at"])
    pages = json.loads((work / "jobs.json").read_text(encoding="utf-8"))
    rows = [job for page in pages for job in page["jobs"]]
    require(all(page["total_count"] == len(rows) for page in pages), "incomplete jobs")
    active = {}
    releases = []
    for job in rows:
        require(job["run_id"] == run_id and job["head_sha"] == run["head_sha"], "different CI run")
        if job["run_attempt"] == attempt:
            require(job["name"] not in active, "ambiguous current jobs")
            active[job["name"]] = job
        if job["name"] == "release-build" and job["run_attempt"] == origin:
            releases.append(job)
    source, = releases
    require(source["status"] == "completed" and source["conclusion"] == "success"
            and timestamp(source["started_at"]) <= timestamp(source["completed_at"]) < started,
            "missing successful release before the retry")
    if "release-build" in active:
        carried = active["release-build"]
        require(all(carried[k] == source[k] for k in ("started_at", "completed_at", "status", "conclusion")),
                "the current release is not a carried success")
        return
    # A new change-scope means a full rerun could still produce a new release.
    if "change-scope" in active:
        scope = active["change-scope"]
        require(scope["status"] == "completed" and scope["conclusion"] == "success"
                and timestamp(scope["completed_at"]) < started, "scope cannot be carried on this attempt")
    # test-build can run again before any shard exists. It does not need release-build, so its start
    # proves the carry only with a carried change-scope (not a full rerun) and a release that was
    # still the same success in the previous attempt (a failed-only rerun does not repeat it).
    build = active.get("test-build", {})
    before = [j for j in rows if j["name"] == "release-build" and j["run_attempt"] == attempt - 1]
    if ("change-scope" in active and build.get("runner_id") and timestamp(build["started_at"]) >= started
            and (build["status"] == "in_progress" or build["conclusion"] == "success")
            and len(before) == 1
            and all(before[0][k] == source[k] for k in ("started_at", "completed_at", "status", "conclusion"))):
        return
    # Each integration shard requires a successful release. A shard's runner
    # assignment proves that dependency even before the other shards finish.
    for name in sorted(SHARDS & active.keys()):
        shard = active[name]
        passed = shard["status"] == "completed" and shard["conclusion"] == "success"
        if (passed or shard["status"] == "in_progress") and shard["runner_id"] and timestamp(shard["started_at"]) >= started:
            return
        require(passed and timestamp(shard["completed_at"]) < started, "a shard cannot be carried")
    # A retry of just native and build has no new shard. Its running native
    # consumer and a successful prior aggregate establish artifact provenance.
    # Reusing a PASS separately requires the original installation commitment.
    consumer = active.get("native-logic-e2e", {})
    if (live and consumer.get("status") == "in_progress" and consumer.get("runner_id")
            and timestamp(consumer["started_at"]) >= started
            and any(s.get("name") == CONSUMERS["native-logic-e2e"] and s.get("status") == "in_progress"
                    for s in consumer.get("steps", []))):
        previous = [j for j in rows if j["name"] == "product-validation" and j["run_attempt"] == attempt - 1]
        if (len(previous) == 1 and previous[0]["conclusion"] == "success"
                and timestamp(previous[0]["completed_at"]) < started):
            return
    # product-validation can also start on failure, so require success.
    require(any(name == "product-validation" and job["status"] == "completed"
                and job["conclusion"] == "success" and job["runner_id"]
                and timestamp(job["started_at"]) >= started for name, job in active.items()),
            "no current dependent of the carried release has run")


def installation():
    """Identify the installed bundle, including executable replacement with preserved mtimes."""
    contents = APP / "Contents"
    raw = (contents / "Info.plist").read_bytes()
    info = plistlib.loads(raw)
    executable = contents / "MacOS" / info["CFBundleExecutable"]
    stat = executable.stat()
    identity = (info["CFBundleIdentifier"], info["CFBundleShortVersionString"], str(info["CFBundleVersion"]))
    image = [*identity, hashlib.sha256(raw).hexdigest(), stat.st_dev, stat.st_ino, stat.st_ctime_ns]
    return executable, image


def observed_image():
    """Only a single running process mapping this executable can seed a reuse proof."""
    executable, image = installation()
    pids = subprocess.check_output(["/usr/bin/pgrep", "-x", "Logic Pro"], text=True, timeout=5).splitlines()
    require(len(pids) == 1 and pids[0].isdigit(), "expected one running app")
    mapped = subprocess.check_output(["/usr/sbin/lsof", "-nP", "-a", "-p", pids[0], "-d", "txt",
                                      "-Ffin", "--", str(executable)], text=True, timeout=10).splitlines()
    require(f"i{image[-2]}" in mapped and "n" + str(executable) in mapped
            and installation() == (executable, image), "running app does not match installed image")
    return [pids[0], image]


def binding(sha, target, receipt, image):
    """The pending status commits to the installation and the exact success it precedes."""
    data = [sha, target, receipt, image]
    return hashlib.sha256(json.dumps(data, separators=(",", ":")).encode()).hexdigest()


def trusted(row, target, state, description):
    return (row.get("context") == CONTEXT and row.get("target_url") == target
            and row.get("state") == state and row.get("description") == description
            and type(row.get("id")) is int and row["id"] > 0
            and row.get("creator", {}).get("id") == 97578200
            and row["creator"].get("login") == "MongLong0214")


def pass_chain(work, run_id, attempt):
    """Walk posted reissues back to the live PASS. Never skip a newer non-PASS."""
    history = json.loads((work / "statuses.json").read_text(encoding="utf-8"))
    artifact = json.loads((work / "artifact.json").read_text(encoding="utf-8"))
    chain = []
    for row in history:
        if row["context"].casefold() != CONTEXT:
            continue
        if row["state"] != "success":
            require(chain and row["state"] == "pending", "no live PASS before this retry")
            return chain, row
        match = re.fullmatch(r"Native PASS a=([1-9][0-9]*) id=(\d+) d=([0-9a-f]{64})", row["description"])
        require(match and match[2] == str(artifact["id"]) and "sha256:" + match[3] == artifact["digest"],
                "native PASS artifact changed")
        prior = int(match[1])
        target = f"https://github.com/{REPO}/actions/runs/{run_id}/attempts/{prior}"
        require(prior < attempt and trusted(row, target, "success", row["description"])
                and (not chain or row["id"] < chain[-1][1]["id"]), "untrusted or unordered native PASS")
        chain.append((prior, row))
        attempt = prior
    raise ValueError("no trusted start for this success")


def check(work, sha, run_id, attempt, image, *, capacity_retry=False):
    def read(name):
        return json.loads((work / (name + ".json")).read_text(encoding="utf-8"))

    run, combined, artifact = (read(name) for name in ("run", "combined", "artifact"))
    require(run["id"] == run_id and run["run_attempt"] == attempt, "wrong run or attempt")
    completed = run["status"] == "completed"
    require(run["conclusion"] == ("success" if completed else None), "unsuccessful current attempt")
    chain, start = pass_chain(work, run_id, attempt + int(completed))
    prior, original = chain[-1]
    pages = read("jobs")
    receipts = dict(chain)
    if capacity_retry:
        require(not completed and prior == attempt - 1, "cancellation retry must follow the live attempt")
    required = {"test-build", "product-validation", "native-logic-e2e"}
    # Only a direct reissue or a silent gap before the first reissue can
    # recover a failed live attempt under the PASS policy.
    reissued = completed and len(chain) == 2 and chain[0][0] == attempt
    gap_retry = not completed and len(chain) == 1 and prior < attempt - 1
    recovery_jobs = {}
    current_start = timestamp(run["run_started_at"])
    last_end = None
    for number in range(prior, attempt + int(attempt in receipts)):
        previous = read(f"attempt-{number}")
        cancellation = (number not in receipts or capacity_retry
                        or (number == prior and (reissued or gap_retry) and previous["conclusion"] == "failure"))
        require(previous["id"] == run_id and previous["run_attempt"] == number
                and previous["event"] == "pull_request" and previous["repository"]["full_name"] == REPO
                and previous["path"] == ".github/workflows/ci.yml" and previous["head_sha"] == run["head_sha"]
                and previous["status"] == "completed"
                and previous["conclusion"] == ("failure" if cancellation else "success"),
                "unrelated or unsuccessful receipt attempt")
        began, ended = timestamp(previous["run_started_at"]), timestamp(previous["updated_at"])
        require(began < ended and (last_end is None or last_end <= began), "attempt window mismatch")
        require(began == current_start if number == attempt else ended <= current_start, "attempt window mismatch")
        last_end = ended
        if number == prior:
            live_start = began
        if number in receipts:
            require(began <= timestamp(receipts[number]["created_at"]) < ended, "PASS outside its attempt")
        if cancellation:
            # Every silent attempt needs its own complete capacity evidence.
            recovery_jobs = check_cancellations(pages, run_id, number, run["head_sha"])
        else:
            # A retry overrides the latest failed snapshot, including any new failure.
            jobs = recovery_jobs | attempt_jobs(pages, run_id, number, run["head_sha"])
            require(required <= jobs.keys() and all(jobs[name]["conclusion"] == "success" for name in required),
                    "native consumer or shards did not succeed")
            recovery_jobs = {}
    if completed and attempt not in receipts:
        # A carried receipt cannot override a failed job on the completed retry.
        current = attempt_jobs(pages, run_id, attempt, run["head_sha"])
        require(all(current[name]["conclusion"] == "success" for name in required & current.keys()),
                "failed native job on completed retry")
        if recovery_jobs:
            jobs = recovery_jobs | current
            require(all(jobs[name]["conclusion"] == "success" for name in required),
                    "missing successful recovery on completed retry")
    require(combined["sha"] == sha and combined["repository"]["full_name"] == REPO,
            "combined status does not identify this merge")
    statuses = [row for row in combined["statuses"] if row["context"].casefold() == CONTEXT]
    require(len(statuses) == 1, "missing or ambiguous latest native status")
    # The combined response carries the commit SHA, while the full status carries
    # the creator. Bind both reads to the same latest status, including its numeric ID.
    row = chain[0][1]
    require(row and type(row["id"]) is int and row["id"] > 0
            and all(row[k] == statuses[0][k] for k in ("id", "state", "description", "target_url", "created_at")),
            "native status changed or is missing from the full history")
    digest = artifact["digest"].split(":", 1)[1]
    target = f"https://github.com/{REPO}/actions/runs/{run_id}/attempts/{prior}"
    receipt = f"Native PASS a={prior} id={artifact['id']} d={digest}"
    require(trusted(original, target, "success", receipt), "prior native success does not bind this release artifact")
    pending = f"Native RUN a={prior} id={artifact['id']} i={binding(sha, target, receipt, image)}"
    require(trusted(start, target, "pending", pending) and start["id"] < original["id"],
            "no prior qualification on this installation")
    require(live_start <= timestamp(start["created_at"]) <= timestamp(original["created_at"]),
            "native start was outside the live attempt")
    logic = read("manifest")["logic"]
    require(image[:3] == ["com.apple.logic10", logic["version"], logic["build"]],
            "installed app differs from the qualified Logic release")


if __name__ == "__main__":
    try:
        if sys.argv[1] == "observe":
            pid, image = observed_image()
            print(pid + " " + binding(*sys.argv[2:5], image))
        elif sys.argv[1] == "ack":
            require(trusted(json.load(sys.stdin), sys.argv[2], "success", sys.argv[3]),
                    "unexpected status acknowledgement")
        elif sys.argv[1] == "carry":
            verify_carry(Path(sys.argv[2]), *map(int, sys.argv[3:6]), live=sys.argv[6:] == ["0"])
        elif sys.argv[1] == "attempts":
            chain, _ = pass_chain(Path(sys.argv[2]), int(sys.argv[3]), int(sys.argv[4]))
            print(*range(int(sys.argv[4]) - 1, chain[-1][0] - 1, -1))
        elif sys.argv[1] == "check":
            check(Path(sys.argv[2]), sys.argv[3], int(sys.argv[4]), int(sys.argv[5]), installation()[1],
                  capacity_retry=sys.argv[6:] != ["pass"])
            verify_resources(json.loads((Path(sys.argv[2]) / "manifest.json").read_text(encoding="utf-8")))
        else:
            sys.exit("Unknown proof operation")
    except (AttributeError, IndexError, KeyError, OSError, TypeError, ValueError, subprocess.SubprocessError,
            plistlib.InvalidFileException) as error:
        sys.exit(f"Native build proof unavailable: {error}")
