#!/usr/bin/env python3
"""The qualification summary of one native run, as one JSON file for the release (#816, #284).

build  writes it after Scripts/release-qualify.sh passed every live and host test.
check  refuses it unless it belongs to the binary and commit being released.
It proves what was exercised on which binary; it is not a signature and has no independent signer.
"""
import argparse, hashlib, json, plistlib, subprocess, sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
NAME = "QUALIFICATION-SUMMARY.json"
LOGIC_PLIST = "/Applications/Logic Pro.app/Contents/Info.plist"


def sha256(path):
    return hashlib.sha256(Path(path).read_bytes()).hexdigest()


def logic_version(plist=LOGIC_PLIST):
    info = plistlib.loads(Path(plist).read_bytes())
    return f"{info['CFBundleShortVersionString']} ({info['CFBundleVersion']})"


def build(binary, commit, version, root=ROOT, not_run=None, not_qualified=None):
    ran = json.loads(Path(not_run or root / "Tests/not-run-on-hosted.json").read_text())["tests"]
    gaps = json.loads(Path(not_qualified or root / "docs/qualification/not-qualified-logic13.json").read_text())
    return {
        "schema": 1,
        "source_commit": commit,
        "binary_sha256": sha256(binary),
        "logic_version": version,
        "exercised": sorted(t["id"] for t in ran if t["class"] in ("live", "logic_host")),
        "not_qualified": sorted(e["operation"] for e in gaps["entries"]),
        "not_qualified_platform": gaps["platform"],
    }


def check(summary, binary, commit):
    """Return the reasons the summary does not belong to this release; empty means it does."""
    problems = []
    if summary.get("binary_sha256") != sha256(binary):
        problems.append("binary_sha256 is not the released binary")
    if summary.get("source_commit") != commit:
        problems.append("source_commit is not the released commit")
    for key in ("logic_version", "exercised", "not_qualified"):
        if not summary.get(key):
            problems.append(f"{key} is empty")
    return problems


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(dest="command", required=True)
    b = sub.add_parser("build")
    b.add_argument("--binary", required=True)
    b.add_argument("--commit", required=True)
    b.add_argument("--out", required=True)
    c = sub.add_parser("check")
    c.add_argument("--summary", required=True)
    c.add_argument("--binary", required=True)
    c.add_argument("--commit", required=True)
    args = parser.parse_args(argv)
    if args.command == "build":
        text = json.dumps(build(args.binary, args.commit, logic_version()), indent=2, sort_keys=True) + "\n"
        Path(args.out).write_text(text)
        return 0
    problems = check(json.loads(Path(args.summary).read_text()), args.binary, args.commit)
    for problem in problems:
        print(f"qualification summary refused: {problem}", file=sys.stderr)
    return 1 if problems else 0


if __name__ == "__main__":
    sys.exit(main())
