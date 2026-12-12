"""Check whether the immediately preceding attempt lost only unassigned macOS jobs.

The caller has already checked the active run, its ordered parents and the release artifact.
This code runs from protected main and reads only data. Any uncertainty requires fresh qualification.
"""
import json
import plistlib
import sys
from datetime import datetime
from pathlib import Path

REPO = "MongLong0214/logic-pro-mcp"
CONTEXT = "logic-native-e2e"
CONSUMERS = {"product-validation": "Require complete product producers",
             "native-logic-e2e": "Require successful exact-artifact native Logic qualification",
             "build": "Product validation must pass"}
PRODUCERS = {"change-scope", "release-build", "test-build", "linux-listing", "canon-locales"}


def require(condition, reason):
    if not condition:
        raise ValueError(reason)


def timestamp(text):
    value = datetime.fromisoformat(text.replace("Z", "+00:00"))
    require(value.tzinfo is not None, "missing time zone")
    return value


def unassigned(job):
    return (job["conclusion"] == "cancelled" and job["labels"] == ["macos-15"]
            and type(job["runner_id"]) is int and job["runner_id"] == 0
            and job["runner_name"] == "" and job["steps"] == [])


def check_cancellations(pages, run_id, attempt, head):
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
    shards = set(jobs) - PRODUCERS - set(CONSUMERS)
    require(shards in ({f"test-shards ({i})" for i in range(n)} for n in (2, 4)),
            "incomplete or unexpected test matrix")
    require(all(jobs[name]["conclusion"] == "success" for name in PRODUCERS), "producer did not succeed")
    require(all(jobs[name]["conclusion"] == "success" or unassigned(jobs[name]) for name in shards),
            "a shard ran and did not pass")
    cancelled = any(unassigned(jobs[name]) for name in shards)
    require(cancelled or unassigned(jobs["product-validation"]), "no unassigned cancellation")
    # These steps check predecessor results before coverage or native validation can begin.
    for name, step in CONSUMERS.items():
        job = jobs[name]
        if name == "product-validation" and unassigned(job):
            continue
        failures = [s["name"] for s in job["steps"] if s["conclusion"] not in ("success", "skipped")]
        require(job["conclusion"] == "failure" and failures == [step], f"unexpected failure in {name}")


def check(work, sha, run_id, attempt, installed):
    def read(name):
        return json.loads((work / (name + ".json")).read_text(encoding="utf-8"))

    prior = attempt - 1
    run, previous, combined, artifact = (read(name) for name in ("run", "previous", "combined", "artifact"))
    require(prior >= 1 and previous["id"] == run_id == run["id"] and previous["run_attempt"] == prior
            and run["run_attempt"] == attempt and previous["event"] == "pull_request"
            and previous["repository"]["full_name"] == REPO and previous["path"] == ".github/workflows/ci.yml"
            and previous["head_sha"] == run["head_sha"] and previous["status"] == "completed"
            and previous["conclusion"] == "failure", "unrelated prior attempt")
    require(combined["sha"] == sha and combined["repository"]["full_name"] == REPO,
            "combined status does not identify this merge")
    statuses = [row for row in combined["statuses"] if row["context"].casefold() == CONTEXT]
    require(len(statuses) == 1, "missing or ambiguous latest native status")
    # The combined response carries the commit SHA, while the full status carries
    # the creator. Bind both reads to the same latest status, including its numeric ID.
    row = next((s for s in read("statuses") if s["context"].casefold() == CONTEXT), None)
    require(row and type(row["id"]) is int and row["id"] > 0
            and all(row[k] == statuses[0][k] for k in ("id", "state", "description", "target_url", "created_at")),
            "native status changed or is missing from the full history")
    digest = artifact["digest"].split(":", 1)[1]
    require(row["context"] == CONTEXT and row["state"] == "success" and row["creator"]["id"] == 97578200
            and row["creator"]["login"] == "MongLong0214"
            and row["target_url"] == f"https://github.com/{REPO}/actions/runs/{run_id}/attempts/{prior}"
            and row["description"] == f"Native PASS a={prior} id={artifact['id']} d={digest}",
            "prior native success does not bind this release artifact")
    require(timestamp(previous["run_started_at"]) <= timestamp(row["created_at"]) < timestamp(previous["updated_at"])
            <= timestamp(run["run_started_at"]), "native success was outside the prior attempt")
    check_cancellations(read("jobs"), run_id, prior, run["head_sha"])
    logic = read("manifest")["logic"]
    require(installed["CFBundleIdentifier"] == "com.apple.logic10"
            and installed["CFBundleShortVersionString"] == logic["version"]
            and str(installed["CFBundleVersion"]) == logic["build"], "installed Logic changed")


if __name__ == "__main__":
    try:
        with open("/Applications/Logic Pro.app/Contents/Info.plist", "rb") as handle:
            check(Path(sys.argv[1]), sys.argv[2], int(sys.argv[3]), int(sys.argv[4]), plistlib.load(handle))
    except (AttributeError, IndexError, KeyError, OSError, TypeError, ValueError, plistlib.InvalidFileException) as error:
        sys.exit(f"Fresh native qualification required: {error}")
