#!/usr/bin/env python3
"""Build or replay one completed native qualification against its original results."""
import argparse
import hashlib
import importlib
import json
import plistlib
import re
import sys
from pathlib import Path

from livekit import recipe_runner

manifest = importlib.import_module("ci-test-shard-manifest")
ROOT = Path(__file__).resolve().parent.parent
NAME = "QUALIFICATION-SUMMARY.json"
LOGIC_PLIST = "/Applications/Logic Pro.app/Contents/Info.plist"


def sha256(path):
    return hashlib.sha256(Path(path).read_bytes()).hexdigest()


def logic_version(plist=LOGIC_PLIST):
    info = plistlib.loads(Path(plist).read_bytes())
    return f"{info['CFBundleShortVersionString']} ({info['CFBundleVersion']})"


def unique(pairs):
    result = dict(pairs)
    if len(result) != len(pairs):
        raise ValueError("duplicate result key")
    return result


def observed_tests(directory, inventory):
    lanes = {}
    for lane in ("release", "debug", "host-tests"):
        host = lane == "host-tests"
        expected = manifest.listed_ids(inventory, "logic_host" if host else "live", None if host else lane)
        index = manifest._expected_xunit_index(set(expected))
        passed = []
        for run in (directory / lane).iterdir():
            cases = manifest._xunit_cases(run)
            if len(cases) != (len(expected) if host else 1):
                raise ValueError(f"unexpected test count in {run}")
            for cls, name, failed, skipped in cases:
                if failed or skipped:
                    raise ValueError(f"unpassed test {cls}/{name}")
                passed.append(index[cls, name])
        if not passed or sorted(passed) != expected:
            raise ValueError(f"incomplete or repeated {lane} results")
        lanes[lane] = sorted(passed)
    return lanes


def recipe_results(path, listed):
    expected = [r["op"] for r in recipe_runner.read_table()["recipes"]
                if recipe_runner.released(r) and r["op"] not in listed]
    # The runner exits without creating an output directory for an empty release selection.
    if not expected and not path.parent.exists():
        return None
    report = json.loads(path.read_text(), object_pairs_hook=unique)
    if not expected or report["selected"] != expected:
        raise ValueError("wrong release recipe selection")
    return report


def dispositions(gate, report, digest):
    """Replay the public observations without depending on the consumer's checkout version."""
    delegated = set()
    if report is not None:
        selected = report["selected"]
        if (not isinstance(selected, list) or not selected or len(set(selected)) != len(selected)
                or set(report) != {"sha256", "locale", "complete", "selected", "results"}
                or report["sha256"] != digest or report["complete"] is not True
                or report["locale"] not in recipe_runner.LOCALES
                or report["results"] != dict.fromkeys(selected, "pass")):
            raise ValueError("incomplete, failed or mismatched release recipes")
        delegated = set(selected)
    if not delegated <= gate.keys():
        raise ValueError("recipe without gate observation")
    exercised, unqualified = [], {}
    for op, verdict in gate.items():
        if (not isinstance(verdict, str) or not verdict
                or verdict in ("failed", "missing_result", "value_check_failed", "not run")):
            raise ValueError(f"invalid gate result for {op}")
        if op in delegated or verdict == "exercised":
            exercised.append(op)
        else:
            unqualified[op] = verdict
    if not exercised:
        raise ValueError("no exercised operations")
    return sorted(exercised), unqualified


def validate(summary, digest, commit):
    tests = summary["tests_passed"]
    if (summary["schema"] != 2 or summary["source_commit"] != commit or summary["binary_sha256"] != digest
            or not summary["logic_version"] or summary["not_qualified_platform"] != "Logic Pro " + summary["logic_version"]
            or set(tests) != {"release", "debug", "host-tests"}
            or any(not isinstance(ids, list) or not ids or ids != sorted(set(ids))
                   or not all(isinstance(i, str) and i for i in ids) for ids in tests.values())):
        raise ValueError("invalid native run identity or tests")
    exercised, gaps = dispositions(summary["gate"], summary["recipes"], digest)
    if summary["exercised"] != exercised or summary["not_qualified"] != sorted(gaps):
        raise ValueError("claims differ from observed operation results")


def build(binary, commit, version, results, root=ROOT):
    digest = sha256(binary)
    if (results / "complete").read_text() != f"{digest} {commit}\n" or not re.fullmatch("[0-9a-f]{40}", commit):
        raise ValueError("unfinished run or wrong candidate")
    tests = observed_tests(results, root / "Tests/not-run-on-hosted.json")
    gate = json.loads((results / "gate.json").read_text(), object_pairs_hook=unique)
    registry = (root / "Sources/LogicProMCP/Server/OperationRegistry.swift").read_text().split("\n}", 1)[0]
    operations = set(re.findall(r'^    case \w+ = "([^"]+)"', registry, re.M))
    gaps = json.loads((root / "docs/qualification/not-qualified-logic13.json").read_text())
    listed = {e["operation"]: e["reason"] for e in gaps["entries"]}
    recipes = recipe_results(results / "recipes/results.json", listed)
    exercised, unqualified = dispositions(gate, recipes, digest)
    if (set(gate) != operations or unqualified != listed or len(listed) != len(gaps["entries"])
            or gaps["platform"] != f"Logic Pro {version}"):
        raise ValueError("observations disagree with the registry, qualification list or platform")
    return {
        "schema": 2, "source_commit": commit, "binary_sha256": digest, "logic_version": version,
        "tests_passed": tests, "gate": gate, "recipes": recipes,
        "exercised": exercised, "not_qualified": sorted(unqualified),
        "not_qualified_platform": gaps["platform"],
    }


def encode(summary):
    return (json.dumps(summary, indent=2, sort_keys=True) + "\n").encode()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(dest="command", required=True)
    for command in ("build", "check"):
        p = sub.add_parser(command)
        p.add_argument("--binary", required=True)
        p.add_argument("--commit", required=True)
        p.add_argument("--results", required=True, type=Path)
        p.add_argument("--out" if command == "build" else "--summary", required=True, type=Path)
    args = parser.parse_args()
    try:
        data = encode(build(args.binary, args.commit, logic_version(), args.results))
        if args.command == "build":
            with args.out.open("xb") as stream:
                stream.write(data)
        elif args.summary.is_symlink() or not args.summary.is_file() or args.summary.read_bytes() != data:
            raise ValueError("summary differs from the native run")
        else:
            print(hashlib.sha256(data).hexdigest())
    except (OSError, ValueError, TypeError, KeyError, AttributeError) as error:
        sys.exit(f"qualification summary refused: {error}")


if __name__ == "__main__":
    main()
