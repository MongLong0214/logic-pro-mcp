"""Non-passing handoff between a trusted batch driver and the source CI run."""

from dataclasses import dataclass
import fcntl
import json
import os
from pathlib import Path
import pwd
import re
import subprocess


def source_candidate(jobs):
    """Only opted-in source runs advertise their checked-out merge, even if main moved."""
    scope = jobs.get("change-scope", {})
    if scope.get("conclusion") != "success":
        return None
    names = [s["name"] for s in scope["steps"] if s["name"].startswith("Native candidate ")
             and s["conclusion"] == "success"]
    match = len(names) == 1 and re.fullmatch(r"Native candidate ([0-9a-f]{40})", names[0])
    return match[1] if match else None


@dataclass(frozen=True)
class NativeDeferral:
    source: int
    candidate: str
    run: int
    attempt: int
    integration: int
    merge: str

    def __post_init__(self):
        if (self.source == self.integration or self.candidate == self.merge
                or not all(type(n) is int and n > 0 for n in (self.source, self.integration, self.run, self.attempt))
                or not all(re.fullmatch("[0-9a-f]{40}", s) for s in (self.candidate, self.merge))):
            raise ValueError("expected distinct source and integration candidates")

    @property
    def target(self):
        return f"https://github.com/MongLong0214/logic-pro-mcp/actions/runs/{self.run}/attempts/{self.attempt}"

    @property
    def outcome(self):
        return f"deferred to integration #{self.integration} at {self.merge}"

    def status(self, withdraw):
        text = f"Individual native required for #{self.source}" if withdraw else f"Native #{self.source} {self.outcome}"
        return {"state": "pending" if withdraw else "error", "description": text,
                "context": "logic-native-e2e", "target_url": self.target}

    def update(self, history, publish, *, withdraw=False, current_attempt=None):
        """The caller verifies integration membership and serializes writers. Never replace a real result."""
        # train_batch.defer_sources validates the selected member again inside
        # post(). Its admission call supplies no separate attempt callback.
        if current_attempt is None and not withdraw:
            def active(source):
                raw = subprocess.check_output(
                    ["gh", "api", f"repos/MongLong0214/logic-pro-mcp/actions/runs/{self.run}"],
                    stdin=subprocess.DEVNULL, timeout=30, env={**os.environ, "GH_PROMPT_DISABLED": "1"})
                run = json.loads(raw)
                if (run.get("event") == "pull_request" and run.get("path") == ".github/workflows/ci.yml"
                        and run.get("status") in ("queued", "in_progress")
                        and [p["number"] for p in run["pull_requests"]] == [source]):
                    return run["id"], run["run_attempt"]

            directory = Path(pwd.getpwuid(os.getuid()).pw_dir) / ".cache/logic-pro-mcp/native"
            directory.mkdir(mode=0o700, parents=True, exist_ok=True)
            with (directory / f"{self.candidate}.lock").open("a") as lock:
                fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
                return self.update(history, publish, current_attempt=active)

        def earlier_attempt(row):
            prefix = self.target.rsplit("/", 1)[0] + "/"
            url = row.get("target_url") or ""
            return (url.startswith(prefix) and re.fullmatch("[1-9][0-9]*", url[len(prefix):])
                    and int(url[len(prefix):]) < self.attempt)

        def latest():
            # A withdrawal must still own the *whole* commit context. Pending
            # would otherwise hide a newer attempt's success or failure.
            return next((row for row in history(self.candidate)
                         if row["context"].casefold() == "logic-native-e2e"
                         and (withdraw or not earlier_attempt(row))), None)

        def matches(row, status):
            actor = (row or {}).get("creator") or {}
            return (actor.get("login") == "MongLong0214" and actor.get("id") == 97578200
                    and all(row.get(k) == v for k, v in status.items()))

        wanted = self.status(withdraw)
        if not current_attempt or current_attempt(self.source) != (self.run, self.attempt):
            return False
        prior = latest()
        if matches(prior, wanted):
            return True
        if not (prior is None and not withdraw or matches(prior, self.status(not withdraw))):
            return False
        publish(self.candidate, wanted)
        if not matches(latest(), wanted):
            raise RuntimeError("could not confirm native handoff on the source attempt")
        return True

    @classmethod
    def withdrawn(cls, source, run, attempt, jobs, history):
        """Recognize only the trusted withdrawal immediately following this handoff."""
        from ci_native_proof import CONTEXT, trusted
        candidate = source_candidate(jobs)
        rows = [r for r in history if r["context"].casefold() == CONTEXT]
        if not candidate or len(rows) < 2:
            return False
        pending, marker = rows[:2]
        match = re.fullmatch(r"Native #([1-9][0-9]*) deferred to integration #([1-9][0-9]*) at ([a-f0-9]{40})",
                             marker.get("description") or "")
        if not match or match[1] != str(source) or match[2] == match[1] or match[3] == candidate:
            return False
        handoff = cls(source, candidate, run, attempt, int(match[2]), match[3])
        return (trusted(pending, handoff.target, "pending", handoff.status(True)["description"])
                and trusted(marker, handoff.target, "error", handoff.status(False)["description"])
                and pending["id"] > marker["id"] and handoff.only_deferred(jobs))

    def only_deferred(self, jobs):
        """A failed-only retry on withdrawal must have no other failing or unfinished work."""
        native = jobs.get("native-logic-e2e", {})
        build = jobs.get("build", {})
        def failures(job):
            return [s["name"] for s in job.get("steps", []) if s["conclusion"] not in ("success", "skipped")]
        # A failed-only rerun can carry successful producers. The failure
        # and the recorded handoff must both belong to this exact attempt.
        return (source_candidate(jobs) == self.candidate
                and all(job.get("run_id") == self.run and job.get("run_attempt") == self.attempt
                        for job in (native, build))
                and all(jobs.get(name, {}).get("conclusion") == "success"
                        for name in ("canon-locales", "linux-listing", "release-build", "product-validation"))
                and {k for k, v in jobs.items() if v["conclusion"] != "success"} == {"native-logic-e2e", "build"}
                and native["conclusion"] == build["conclusion"] == "failure"
                and failures(native) == ["Require successful exact-artifact native Logic qualification"]
                and failures(build) == ["Product validation must pass"]
                and any(s["name"] == f"Record native #{self.source} {self.outcome}" and s["conclusion"] == "success"
                        for s in native["steps"]))
