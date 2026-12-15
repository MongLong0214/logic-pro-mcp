"""Non-passing handoff between a trusted batch driver and the source CI run."""

from dataclasses import dataclass
import re
from pathlib import Path
import runpy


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
        def latest():
            # A retry may supersede an old result, but a stale admission
            # must never cover a later attempt or replay an obsolete marker.
            prefix = self.target.rsplit("/", 1)[0] + "/"
            for row in history(self.candidate):
                if row["context"].casefold() != "logic-native-e2e":
                    continue
                target = row.get("target_url") or ""
                if withdraw or target == self.target:
                    return row
                if target.startswith(prefix):
                    number = target[len(prefix):]
                    if not re.fullmatch("[1-9][0-9]*", number) or int(number) >= self.attempt:
                        return row
            return None

        def matches(row, status):
            actor = (row or {}).get("creator") or {}
            return (actor.get("login") == "MongLong0214" and actor.get("id") == 97578200
                    and all(row.get(k) == v for k, v in status.items()))

        def still_current():
            return current_attempt is None or current_attempt(self.source) == (self.run, self.attempt)

        wanted = self.status(withdraw)
        if withdraw and current_attempt is None:
            return False
        # A rerun can start while history is being fetched. Check after the
        # read, before accepting an existing marker or publishing a change.
        prior = latest()
        if not still_current():
            return False
        if matches(prior, wanted):
            return True
        if not (prior is None and not withdraw or matches(prior, self.status(not withdraw))):
            return False
        try:
            publish(self.candidate, wanted)
        except Exception:
            # A lost response can follow an accepted write. Reconcile once
            # using the same trusted readback without sending another status.
            if matches(latest(), wanted):
                return still_current()
            raise
        if not matches(latest(), wanted):
            raise RuntimeError("could not confirm native handoff on the source attempt")
        return still_current()

    def only_deferred(self, jobs):
        """A failed-only retry on withdrawal must have no other failing or unfinished work."""
        # Use the same protected workflow and matrix parser as the native
        # proof. A partial jobs response can hide an unrelated test failure.
        scripts = Path(__file__).resolve().parent
        try:
            proof = runpy.run_path(str(scripts / "ci_native_proof.py"))
            workflow = (scripts.parent / ".github/workflows/ci.yml").read_text(encoding="utf-8")
            shards = proof["protected_shards"](workflow)
        except (OSError, ValueError):
            return False
        if set(jobs) != proof["PRODUCERS"] | set(proof["CONSUMERS"]) | shards:
            return False

        native = jobs["native-logic-e2e"]
        build = jobs["build"]
        qualification = "Require successful exact-artifact native Logic qualification"
        validation = "Product validation must pass"

        def verdicts(job):
            # Keep the ordered verdicts and every unexpected outcome. A cancelled
            # or unfinished step cannot stand in for the expected failure.
            return [(s["name"], s["conclusion"]) for s in job.get("steps", [])
                    if s["name"] in (qualification, validation) or s["name"].startswith("Record native ")
                    or s["conclusion"] not in ("success", "skipped")]

        # A failed-only rerun can carry successful producers. The failure
        # and the recorded handoff must both belong to this exact attempt.
        for job in jobs.values():
            attempt = job.get("run_attempt")
            if (type(job.get("run_id")) is not int or job["run_id"] != self.run
                    or type(attempt) is not int or not 1 <= attempt <= self.attempt):
                return False
        return (source_candidate(jobs) == self.candidate
                and all(job.get("run_attempt") == self.attempt for job in (native, build))
                and {k for k, v in jobs.items() if v["conclusion"] != "success"} == {"native-logic-e2e", "build"}
                and native["conclusion"] == build["conclusion"] == "failure"
                and verdicts(native) == [(qualification, "failure"),
                                         (f"Record native #{self.source} {self.outcome}", "success")]
                and verdicts(build) == [(validation, "failure")])
