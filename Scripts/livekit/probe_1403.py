#!/usr/bin/env python3
"""Read hosted CI evidence for a dropped source and a merged batch. Never publish or merge."""
import argparse
import base64
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import time
import tempfile

from recipe_runner import Live

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from ci_native_proof import REPO, attempt_jobs, pass_chain, require, trusted
from native_deferral import NativeDeferral, source_candidate


def members(record):
    rows = record["members"]
    require(rows and all(type(m["n"]) is int and m["n"] > 0 and re.fullmatch("[a-f0-9]{40}", m["head"])
                         for m in rows) and len({m["n"] for m in rows}) == len(rows)
            and len({m["head"] for m in rows}) == len(rows), "ambiguous batch membership")
    return {m["n"]: m["head"] for m in rows}


def check_drop(old, new, handoff, head):
    before, after = members(old), members(new)
    require(old["pr"] == handoff.integration and old["expected"][2] == handoff.merge
            and old["handoffs"][str(handoff.source)] == vars(handoff)
            and before.get(handoff.source) == head, "original admission does not bind this source head")
    require(handoff.source not in after and head not in after.values()
            and set(after.items()) < set(before.items()), "source retained or unrelated replacement batch")


def check_continuation(old, new, exhausted):
    for state in (old, new, exhausted):
        require(state["stage"] == "done" and "approval_offset" not in state,
                f"batch #{state['pr']} unfinished or requested CTO approval")
        for field in ("human_dependent_transitions", "human_intervention_requests"):
            require(type(state.get(field)) is int and state[field] == 0,
                    f"batch #{state['pr']} {field}={state.get(field)!r}")
    groups = [members(group) for group in old["todo"]]
    require(old.get("failure") and not old.get("merged") and new.get("merged")
            and not new.get("failure") and members(new) in groups, "missing recovery from failed batch")
    require(exhausted.get("failure") and not exhausted.get("merged") and len(members(exhausted)) == 1
            and members(exhausted) in groups and members(exhausted) != members(new)
            and exhausted["members"][0] in exhausted["failed"], "no terminal red singleton")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--binary", required=True)
    parser.add_argument("--out", type=Path, required=True)
    parser.add_argument("--source-run", type=int, required=True)
    parser.add_argument("--attempt", type=int, required=True)
    parser.add_argument("--integration-run", type=int, required=True)
    parser.add_argument("--merge", required=True, help="Integration merge ref after dropping the source")
    for case in ("admitted", "recovered", "exhausted"):
        parser.add_argument("--" + case, type=Path, required=True, help="Archived batch-state JSON")
    args = parser.parse_args()
    def journal(path):
        state = json.loads(path.read_bytes())
        print(json.dumps([path.name, state]), file=live.record, flush=True)
        return state
    # Use the live recorder only. The fixture here is a private snapshot of
    # hosted runs. Starting a local server cannot establish a CI outcome.
    live = None
    deadline = time.monotonic() + 540

    def read(path):
        result = subprocess.run(["gh", "api", f"repos/{REPO}/{path}"], stdin=subprocess.DEVNULL,
                                env={**os.environ, "GH_PROMPT_DISABLED": "1"}, capture_output=True,
                                timeout=min(30, deadline - time.monotonic()), check=True)
        data = json.loads(result.stdout)
        print(json.dumps([path, data]), file=live.record, flush=True)
        return data

    def run_info(run):
        info = read(f"actions/runs/{run}")
        pr, = info["pull_requests"]
        require(info["event"] == "pull_request" and info["path"] == ".github/workflows/ci.yml"
                and info["head_repository"]["full_name"] == REPO and info["id"] == run,
                "unexpected CI run")
        return info, pr["number"]

    def jobs(run, attempt, head):
        page = read(f"actions/runs/{run}/attempts/{attempt}/jobs?per_page=100")
        return attempt_jobs([page], run, attempt, head)

    def receipt(info, sha):
        run, attempt = info["id"], info["run_attempt"]
        current = jobs(run, attempt, info["head_sha"])
        require(info["conclusion"] == "success" and all(current[n]["conclusion"] == "success"
                for n in ("native-logic-e2e", "build")), "current native/build not successful")
        target = f"https://github.com/{REPO}/actions/runs/{run}/attempts/{attempt}"
        history = read(f"commits/{sha}/statuses?per_page=100")
        row = next((r for r in history if r["context"] == "logic-native-e2e"), None)
        require(row and row["target_url"] == target, "latest native status is missing or stale")
        artifact = re.fullmatch(rf"Native PASS a={attempt} id=([1-9][0-9]*) d=([0-9a-f]{{64}})", row["description"])
        require(artifact and trusted(row, target, "success", row["description"]), "missing trusted PASS")
        item = read(f"actions/artifacts/{artifact[1]}")
        require(item["workflow_run"]["id"] == run and item["digest"] == "sha256:" + artifact[2]
                and item["expired"] is False and re.fullmatch(rf"release-runtime-{run}-[1-9][0-9]*", item["name"]),
                "artifact mismatch")
        # Reuse the same installation, pending status and carry-chain checks as
        # ci-native-qualify --verify-pass. The runner never publishes a status.
        with tempfile.TemporaryDirectory(dir=args.out) as directory:
            work = Path(directory)
            def save(name, value):
                (work / (name + ".json")).write_text(json.dumps(value))
            save("run", info)
            save("artifact", item)
            save("statuses", history)
            save("combined", read(f"commits/{sha}/status?per_page=100"))
            manifest = read(f"contents/docs/canon/MANIFEST.json?ref={sha}")
            (work / "manifest.json").write_bytes(base64.b64decode(manifest["content"]))
            chain, _ = pass_chain(work, run, attempt + 1)
            save("jobs", [read(f"actions/runs/{run}/jobs?filter=all&per_page=100")])
            for number in range(chain[-1][0], attempt + 1):
                save(f"attempt-{number}", read(f"actions/runs/{run}/attempts/{number}"))
            proof = Path(__file__).resolve().parents[1] / "ci_native_proof.py"
            result = subprocess.run([sys.executable, "-I", str(proof), "check", directory, sha,
                                     str(run), str(attempt), "pass"], stdin=subprocess.DEVNULL,
                                    text=True, capture_output=True, timeout=min(90, deadline - time.monotonic()))
            require(result.returncode == 0, result.stderr.strip() or "native proof failed")

    points = ["source-deferred", "withdrawal", "individual-requalification", "integration-receipt", "merged-tree",
              "unattended-recovery-and-exhaustion"]
    passed = 0
    try:
        args.out.mkdir(parents=True)
        live = Live(args.binary, args.out, False)
        source, number = run_info(args.source_run)
        old = jobs(args.source_run, args.attempt, source["head_sha"])
        candidate = source_candidate(old)
        require(candidate, "missing source candidate")
        history = read(f"commits/{candidate}/statuses?per_page=100")
        prefix = f"https://github.com/{REPO}/actions/runs/{args.source_run}/attempts/{args.attempt}"
        rows = [r for r in history if r["target_url"] == prefix and r["context"] == "logic-native-e2e"]
        marker = next(r for r in rows if r["state"] == "error")
        match = re.fullmatch(rf"Native #{number} deferred to integration #([1-9][0-9]*) at ([a-f0-9]{{40}})",
                             marker["description"])
        require(match and trusted(marker, prefix, "error", marker["description"]), "untrusted deferral")
        handoff = NativeDeferral(number, candidate, args.source_run, args.attempt, int(match[1]), match[2])
        require(handoff.only_deferred(old), "not a deferred-only failure")
        passed += 1
        admitted, recovered = journal(args.admitted), journal(args.recovered)
        check_drop(admitted, recovered, handoff, source["head_sha"])
        old_merge = read(f"git/commits/{handoff.merge}")
        require([p["sha"] for p in old_merge["parents"]] == [admitted["base"], admitted["head"]],
                "wrong original integration parents")
        require(NativeDeferral.withdrawn(number, args.source_run, args.attempt, old, rows), "no withdrawal")
        passed += 1
        require(source["run_attempt"] > args.attempt, "no new source attempt")
        receipt(source, candidate)
        passed += 1
        batch, integration = run_info(args.integration_run)
        require(integration == recovered["pr"] and batch["head_branch"].startswith("batch/")
                and recovered["ref"] == batch["head_branch"] and recovered["head"] == batch["head_sha"]
                and recovered["expected"] == [batch["id"], batch["run_attempt"], args.merge], "wrong batch")
        require(re.fullmatch("[0-9a-f]{40}", args.merge) and args.merge != handoff.merge, "unchanged batch")
        qualified = read(f"git/commits/{args.merge}")
        require([p["sha"] for p in qualified["parents"]] == [recovered["base"], batch["head_sha"]],
                "wrong integration parents")
        for state, included in ((admitted, True), (recovered, False)):
            comparison = read(f"compare/{source['head_sha']}...{state['head']}")
            require(comparison["status"] in (("ahead", "identical") if included else ("behind", "diverged")),
                    "source ancestry contradicts batch membership")
        receipt(batch, args.merge)
        passed += 1
        pr = read(f"pulls/{integration}")
        require(pr["merged"] and recovered["merged"] == pr["merge_commit_sha"] and pr["base"]["ref"] == "main", "batch not merged to main")
        merged = read("git/commits/" + pr["merge_commit_sha"])
        require(merged["tree"]["sha"] == qualified["tree"]["sha"] and
                [p["sha"] for p in merged["parents"]] == [p["sha"] for p in qualified["parents"]],
                "different merge tree or parents")
        passed += 1
        exhausted = journal(args.exhausted)
        check_continuation(admitted, recovered, exhausted)
        for failed in (admitted, exhausted):
            closed = read(f"pulls/{failed['pr']}")
            require(closed["state"] == "closed" and closed["merged"] is False
                    and closed["head"]["sha"] == failed["head"], "failed integration not retired")
            rid, attempt, sha = failed["expected"]
            ended = read(f"actions/runs/{rid}/attempts/{attempt}")
            require(ended["conclusion"] == "failure" and ended["head_sha"] == failed["head"]
                    and [p["sha"] for p in read(f"git/commits/{sha}")["parents"]]
                    == [failed["base"], failed["head"]], "unconfirmed failed attempt")
        passed += 1
    except Exception as exc:
        reason = " ".join(str(exc).split()) or type(exc).__name__
    finally:
        if live:
            live.record.close()
    for index, point in enumerate(points):
        print(f"PASS {point}" if index < passed else f"FAIL {point} {reason if index == passed else 'prerequisite failed'}")
    print(f"RESULT {passed}/{len(points)}")
    return int(passed != len(points))


if __name__ == "__main__":
    sys.exit(main())
