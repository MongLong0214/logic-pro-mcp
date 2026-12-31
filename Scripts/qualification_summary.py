#!/usr/bin/env python3
"""Build or replay one completed native qualification against its original results."""
import argparse
import base64
import zlib
import shutil
import tempfile
import hashlib
import importlib
import json
import os
import plistlib
import re
import sys
from pathlib import Path

from livekit import recipe_runner

manifest = importlib.import_module("ci-test-shard-manifest")
ROOT = Path(__file__).resolve().parent.parent
NAME = "QUALIFICATION-SUMMARY.json"
SITE = "https://github.com/MongLong0214/logic-pro-mcp"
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


def release_keys(listed, locale=None):
    return [recipe_runner.row_key(r) for r in recipe_runner.read_table()["recipes"]
            if recipe_runner.released(r) and r["op"] not in listed
            and (locale is None or locale in recipe_runner.row_locales(r))]


def recipe_results(path, listed):
    # The runner exits without creating an output directory for an empty release selection.
    if not path.parent.exists() and not release_keys(listed):
        return None
    report = json.loads(path.read_text(), object_pairs_hook=unique)
    expected = release_keys(listed, report["locale"])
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
        for key in selected:
            match = re.fullmatch(r"([^\[\]]+)(?:\[[^,\[\]\s]+(?: [^,\[\]\s]+)*\])?", key)
            if not match:
                raise ValueError("invalid recipe key")
            delegated.add(match[1])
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


def check_claims(gate, claimed):
    if not isinstance(claimed, list) or not claimed or claimed != sorted(set(claimed)):
        raise ValueError("invalid claimed operations")
    for op in claimed:
        if not op or gate.get(op) != "exercised":
            raise ValueError(f"{op!r} lacks a positive native verdict")


ARCHIVES = ("LogicProMCP-macOS-universal.tar.gz", "LogicProMCP-macOS-arm64.tar.gz")
LOCALES = ("en-US", "ko-KR")


def require(condition, reason):
    if not condition:
        raise ValueError(reason)


def digest_string(value):
    return isinstance(value, str) and re.fullmatch("[a-f0-9]{64}", value) is not None


def release_number(version):
    # SemanticVersion in ReleaseQualificationAttestation.swift. Build metadata has no precedence.
    match = re.fullmatch(r"[vV]?(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)"
                         r"(?:-([0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*))?"
                         r"(?:\+[0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*)?", version)
    require(match, "invalid release number")
    pre = match[4]
    parts = []
    for item in pre.split(".") if pre else []:
        require(not (item.isdigit() and len(item) > 1 and item.startswith("0")), "invalid prerelease")
        parts.append((0, len(item), item) if item.isdigit() else (1, item))
    return (*map(int, match.groups()[:3]), pre is None, tuple(parts))


def registry_ops(root):
    registry = (root / "Sources/LogicProMCP/Server/OperationRegistry.swift").read_text().split("\n}", 1)[0]
    return set(re.findall(r'^    case \w+ = "([^"]+)"', registry, re.M))


def release_section(version, root):
    notes = (root / "CHANGELOG.md").read_text()
    sections = re.split(r"(?m)^## \[([^\]]+)\].*$", notes)
    matches = [body for name, body in zip(sections[1::2], sections[2::2]) if name == version.lstrip("v")]
    require(len(matches) == 1, "missing or duplicate release notes")
    return matches[0]


def named_operations(version, root=ROOT, operations=None):
    """The commands the notes name, and those they promise with `<!-- claims: a, b -->`."""
    operations = operations or registry_ops(root)
    named, promised = set(), set()
    for bullet in re.split(r"(?m)^\s*[-*+]\s+", release_section(version, root))[1:]:
        terms = re.findall(r"`([^`\n]+)`", bullet)
        terms.extend(re.findall(r"\b(?:logic_\w+[ .]\w+|\w+\.\w+)\b", bullet))
        for term in terms:
            name = re.sub(r"^logic_(\w+)[ .]", r"\1.", term)
            candidates = {op for op in operations if name == op or name == op.split(".", 1)[1]}
            if len(candidates) == 1:
                named |= candidates
            elif re.fullmatch(r"(?:logic_)?[a-z_]+[ .][a-z_0-9]+", term) and (
                    term.startswith("logic_") or term.split(".")[0] in {op.split(".")[0] for op in operations}):
                raise ValueError(f"unknown operation {term}")
        for names in re.findall(r"<!-- claims: (.*?) -->", bullet):
            explicit = {op.strip() for op in names.split(",")}
            require(explicit <= operations, f"unknown claim {explicit - operations}")
            promised |= explicit
    return named, promised


def declared_claims(version, root=ROOT):
    """What the notes claim: every command they promise, and every command they name that the gate judges itself.

    A line that says what changed is no claim for a command on the public not-qualified list (#1586 keeps those
    deferrals); `release_notes` names it as not covered. A command proved by a recipe has to pass that recipe anyway."""
    named, promised = named_operations(version, root)
    gaps = read_object(root / "docs/qualification/not-qualified-logic13.json")
    # A case row (`op[case]`, gate false) probes one situation and does not prove the command itself.
    recipes = {r["op"] for r in recipe_runner.read_table()["recipes"] if recipe_runner.released(r) and "case" not in r}
    return promised | (named - {e["operation"] for e in gaps["entries"]} - recipes)


def read_object(path):
    require(path.is_file() and not path.is_symlink(), f"invalid private evidence member {path.name}")
    return json.loads(path.read_bytes(), object_pairs_hook=unique)


def text_digest(text):
    return hashlib.sha256(text.encode()).hexdigest()


def swift_digest(value):
    # Foundation's pretty-printed sorted JSON for string-only records and waiver objects.
    raw = json.dumps(value, sort_keys=True, ensure_ascii=False, indent=2, separators=(",", " : "))
    if value == []:
        raw = "[\n\n]"
    return text_digest(raw)


def project_waivers(waivers):
    return [dict(operation=w["caseID"].removeprefix("in-process/"), owningIssue=w["owningIssue"],
                 capabilityHash=text_digest(w["affectedCapability"]), reasonCode=w["reasonCode"],
                 userImpactHash=text_digest(w["userImpact"]), affectsDefaultProfile=w["affectsDefaultProfile"],
                 expiryVersion=w["expiryVersion"]) for w in waivers]


def native_axis(directory, summary, version, artifacts):
    gate = read_object(directory / "gate.json")
    path = directory / "evidence.json"
    require(path.is_file() and not path.is_symlink(), "invalid private evidence member")
    raw = path.read_bytes()
    require(hashlib.sha256(raw).hexdigest() == gate["evidence_sha256"], "changed private evidence")
    private = json.loads(raw, object_pairs_hook=unique)
    comparison = private["comparison"]
    locale = gate["locale"]
    require(locale in LOCALES and comparison["axis"] == dict(
        variant="desktop", locale=locale, profile="core", cache="cold", fixture="empty")
        and comparison["binary_sha256"] == artifacts["LogicProMCP"]
        and comparison["schema"] == "qualification-atlas-comparison/v1"
        and not comparison["dropped"] and len({p["scope"] for p in comparison["pairs"]}) == 2
        and all(gate["logic_version"].startswith(p["current"]["logicVersion"] + " (")
                and all(doc["scope"] == p["scope"] and doc["capturedFrom"] == "ax"
                        and doc["locale"] in (locale, locale[:2]) and doc["root"]["children"]
                        for doc in (p["baseline"], p["current"]))
                for p in comparison["pairs"]), "wrong native atlas identity")
    require(gate["waivers_sha256"] == swift_digest(private["waivers"])
            and all(w["caseID"].startswith("in-process/") and w["releaseNoteVisible"] is True
                    and w["userImpact"].strip() for w in private["waivers"]), "changed private waivers")
    for op, digest in gate["cycles"].items():
        records = [r for r in private["records"] if r["operation_id"] == op]
        require(len(records) == 1 and swift_digest(records[0]) == digest, f"{op}: changed cycle")
    require(gate["verdicts"] == summary["gate"] and gate["claimed"] == summary["claimed"]
            and gate["release_version"] == version and gate["source_commit"] == summary["source_commit"]
            and gate["logic_version"] == summary["logic_version"] and gate["binary_sha256"] == artifacts["LogicProMCP"],
            "wrong native release binding")
    gate.pop("peer", None)
    return dict(gate, recipes=summary["recipes"], waivers=project_waivers(private["waivers"]),
                tests_passed=summary["tests_passed"], artifacts=artifacts)


def axis_digest(axis):
    return hashlib.sha256(encode(axis)).hexdigest()


def check_axis(axis, loc, summary):
    require(set(axis) == set("locale started completed release_version source_commit logic_version binary_sha256 "
                             "claimed verdicts recipes cycles tests_passed artifacts evidence_sha256 atlas_sha256 "
                             "waivers_sha256 waivers".split()), "unexpected native evidence fields")
    require(axis["locale"] == loc and all(axis[k] == summary[k] for k in (
        "release_version", "source_commit", "logic_version", "binary_sha256", "claimed", "tests_passed", "artifacts"))
        and set(axis["verdicts"]) == set(summary["gate"])
        and all(digest_string(axis[k]) for k in ("evidence_sha256", "atlas_sha256", "waivers_sha256"))
        and 0 < axis["started"] <= axis["completed"] < float("inf"), "wrong native qualification identity")
    check_claims(axis["verdicts"], summary["claimed"])
    require({"tracks.mute", "tracks.solo"} <= axis["cycles"].keys() <= set(summary["claimed"])
            and all(digest_string(d) for d in axis["cycles"].values()), "unverified write or restore")
    report = axis["recipes"]
    require(report is None or report["locale"] == loc, "wrong recipe locale")
    exercised, gaps = dispositions(axis["verdicts"], report, summary["binary_sha256"])
    for w in axis["waivers"]:
        op = w["operation"]
        require(set(w) == set("operation owningIssue capabilityHash reasonCode userImpactHash "
                              "affectsDefaultProfile expiryVersion".split())
                and op in gaps and gaps[op] != "waived" and w["reasonCode"] == "known-limitation"
                and w["capabilityHash"] == text_digest("operation:" + op)
                and re.fullmatch(r"#[1-9][0-9]*", w["owningIssue"]) and digest_string(w["userImpactHash"])
                and type(w["affectsDefaultProfile"]) is bool
                and release_number(w["expiryVersion"]) > release_number(summary["release_version"]),
                "invalid or expired waiver")
        gaps[op] = "waived"
    return set(exercised), gaps


def matrix(summary):
    axes = summary["projections"]
    require(set(axes) == set(LOCALES) and len({a["evidence_sha256"] for a in axes.values()}) == 2,
            "missing or reused native run")
    require(summary["accepted_manifests"] == {k: axis_digest(v) for k, v in axes.items()}, "changed native projection")
    exercised, exceptions = set(summary["gate"]), {}
    for loc, axis in axes.items():
        credited, exceptions[loc] = check_axis(axis, loc, summary)
        exercised &= credited
    require(any(a["verdicts"] == summary["gate"] and a["recipes"] == summary["recipes"]
                for a in axes.values()), "unbound native verdicts")
    return dict(exercised=sorted(exercised), not_qualified=sorted(summary["gate"].keys() - exercised),
                locale_exceptions=exceptions)


class PendingLocale(ValueError):
    pass


def release_notes(summary, root=ROOT):
    matrix(summary)
    body = release_section(summary["release_version"], root)
    body = re.sub(r"(?m)^(Verified on|Not verified): .*?$", "", body).strip().removesuffix("---").strip()
    require(body and re.fullmatch(r"[0-9.]+ \([0-9A-Za-z.]+\)", summary["logic_version"]), "invalid coverage")
    named, _ = named_operations(summary["release_version"], root, set(summary["gate"]))
    uncovered = ", ".join(f"`{op}`" for op in sorted(named & set(summary["not_qualified"])))
    tag = "v" + summary["release_version"].removeprefix("v")
    return (f"Verified on: Logic Pro {summary['logic_version']}, English and Korean on the qualification Mac.\n"
            "Not verified: other Logic Pro builds, languages and macOS configurations.\n"
            f"Result of the check: [{NAME}]({SITE}/releases/download/{tag}/{NAME}). "
            f"[Check the files yourself]({SITE}/blob/{tag}/README.md#verify-the-downloaded-release).\n"
            + (f"Named below but not covered by the automatic release check: {uncovered}.\n" if uncovered else "")
            + "\n" + body + "\n")


def attach_projections(summary, binary, results, *, save=False):
    directory = Path(binary).parent
    metadata = read_object(directory / "RELEASE-METADATA.json")
    version = metadata["version"]
    require(metadata["source_sha"] == summary["source_commit"], "wrong candidate source")
    files = {name: sha256(directory / name) for name in ("LogicProMCP", *ARCHIVES)}
    current = native_axis(results, summary, version, files)
    loc = current["locale"]
    other = next(k for k in LOCALES if k != loc)
    root = Path(os.environ["LPM_NATIVE_AXES"])
    result = dict(summary, schema=3, release_version=version, artifacts=files)
    check_axis(current, loc, result)
    peer = root / other
    if save:
        root.mkdir(mode=0o700, parents=True, exist_ok=True)
        # Keep the completed run local for the complementary locale. Never promote a partial run.
        key = axis_digest(current)
        with tempfile.TemporaryDirectory(dir=root) as tmp:
            target = Path(tmp) / "native"
            shutil.copytree(results, target)
            if not (root / key).exists():
                target.rename(root / key)
            if not peer.exists() and not peer.is_symlink():
                (root / loc).write_text(key)
                raise PendingLocale(other)
    require(peer.is_file() and not peer.is_symlink(), f"{loc} stored, need completed {other} run for same candidate")
    key = peer.read_text()
    require(digest_string(key), "invalid native run reference")
    prior = root / key
    previous = native_axis(prior, build(binary, summary["source_commit"], summary["logic_version"], prior),
                           version, files)
    require(axis_digest(previous) == key and read_object(results / "gate.json")["peer"] == dict(
        key=key, raw=previous["evidence_sha256"], gate=sha256(prior / "gate.json")),
            "changed or unreplayed prior native run")
    axes = {loc: current, other: previous}
    result.update(projections=axes, accepted_manifests={k: axis_digest(v) for k, v in axes.items()})
    result.update(matrix(result))
    validate(result, files["LogicProMCP"], summary["source_commit"], version, files)
    if save:
        with tempfile.TemporaryDirectory(dir=root) as tmp:
            pointer = Path(tmp) / "axis"
            pointer.write_text(axis_digest(current))
            pointer.replace(root / loc)
    return result


def validate(summary, digest, commit, version=None, files=None):
    if version and release_number(version)[:3] >= (3, 24, 0):
        require(summary["schema"] == 3, "native qualification required")
    if "claimed" in summary:
        check_claims(summary["gate"], summary["claimed"])
    tests = summary["tests_passed"]
    if (summary["schema"] not in (2, 3) or summary["source_commit"] != commit or summary["binary_sha256"] != digest
            or not summary["logic_version"] or summary["not_qualified_platform"] != "Logic Pro " + summary["logic_version"]
            or set(tests) != {"release", "debug", "host-tests"}
            or any(not isinstance(ids, list) or not ids or ids != sorted(set(ids))
                   or not all(isinstance(i, str) and i for i in ids) for ids in tests.values())):
        raise ValueError("invalid native run identity or tests")
    if summary["schema"] == 3:
        require(set(summary) == set("schema source_commit binary_sha256 logic_version tests_passed claimed gate "
                                    "recipes exercised not_qualified not_qualified_platform release_version "
                                    "projections artifacts accepted_manifests locale_exceptions".split()),
                "unexpected summary fields")
        require(version and summary["release_version"] == version and summary["artifacts"]["LogicProMCP"] == digest
                and re.fullmatch(r"[0-9.]+ \([0-9A-Za-z.]+\)", summary["logic_version"])
                and set(summary["artifacts"]) == {"LogicProMCP", *ARCHIVES}
                and all(digest_string(v) and (files is None or files[k] == v)
                        for k, v in summary["artifacts"].items()), "wrong native release artifacts")
        require(all(summary[k] == v for k, v in matrix(summary).items()), "incorrect locale dispositions")
        return summary["projections"]
    exercised, gaps = dispositions(summary["gate"], summary["recipes"], digest)
    require(summary["exercised"] == exercised and summary["not_qualified"] == sorted(gaps),
            "claims differ from observed operation results")
    return {}


def build(binary, commit, version, results, root=ROOT):
    digest = sha256(binary)
    if (results / "complete").read_text() != f"{digest} {commit}\n" or not re.fullmatch("[0-9a-f]{40}", commit):
        raise ValueError("unfinished run or wrong candidate")
    tests = observed_tests(results, root / "Tests/not-run-on-hosted.json")
    sweep = json.loads((results / "gate.json").read_text(), object_pairs_hook=unique)
    operations = registry_ops(root)
    gaps = json.loads((root / "docs/qualification/not-qualified-logic13.json").read_text())
    listed = {e["operation"]: e["reason"] for e in gaps["entries"]}
    extra = os.environ.get("LPM_CLAIMED_OPERATIONS")
    names = extra.split(",") if extra is not None else []
    if len(set(names)) != len(names):
        raise ValueError("duplicate claimed operation")
    claimed = sorted(set(names).union(row["operation"] for row in gaps["promised"]))
    if (Path(binary).parent / "RELEASE-METADATA.json").exists():
        version_tag = read_object(Path(binary).parent / "RELEASE-METADATA.json")["version"]
        claimed = sorted(set(claimed) | declared_claims(version_tag, root))
    require(sweep["claimed"] == claimed,
            "native sweep claims differ from release claims")
    gate = sweep["verdicts"]
    check_claims(gate, claimed)
    recipes = recipe_results(results / "recipes/results.json", listed)
    exercised, unqualified = dispositions(gate, recipes, digest)
    if (set(gate) != operations or unqualified != listed or len(listed) != len(gaps["entries"])
            or gaps["platform"] != f"Logic Pro {version}"):
        raise ValueError("observations disagree with the registry, qualification list or platform")
    return {
        "schema": 2, "source_commit": commit, "binary_sha256": digest, "logic_version": version,
        "tests_passed": tests, "claimed": claimed, "gate": gate, "recipes": recipes,
        "exercised": exercised, "not_qualified": sorted(unqualified),
        "not_qualified_platform": gaps["platform"],
    }


def encode(summary):
    return (json.dumps(summary, indent=2, sort_keys=True) + "\n").encode()


def pack(data, digest):
    require(hashlib.sha256(data).hexdigest() == digest, "changed qualification before publication")
    packed = base64.b64encode(zlib.compress(data, 9)).decode()
    require(len(packed) <= 48 * 1024, "native summary exceeds tag payload limit")
    return packed


def unpack(value):
    require(value and len(value) <= 48 * 1024, "missing accepted native summary")
    decoder = zlib.decompressobj()
    try:
        data = decoder.decompress(base64.b64decode(value, validate=True), 4 * 1024 * 1024)
    except zlib.error as error:
        raise ValueError("invalid accepted native summary") from error
    require(decoder.eof and not decoder.unused_data, "invalid accepted native summary")
    return data


def check_release(summary, version, root=ROOT):
    require(summary["schema"] == 3 and set(summary["gate"]) == registry_ops(root), "incomplete release census")
    gaps = read_object(root / "docs/qualification/not-qualified-logic13.json")
    expected = declared_claims(version, root) | {row["operation"] for row in gaps["promised"]}
    require(expected <= set(summary["claimed"]), "missing declared release claims")
    listed = {row["operation"]: row["reason"] for row in gaps["entries"]}
    require(summary["not_qualified_platform"] == gaps["platform"], "unqualified platform")
    inventory = root / "Tests/not-run-on-hosted.json"
    for lane, tests in summary["tests_passed"].items():
        host = lane == "host-tests"
        require(tests == manifest.listed_ids(inventory, "logic_host" if host else "live", None if host else lane),
                "wrong test inventory")
    for axis in summary["projections"].values():
        recipes = release_keys(listed, axis["locale"])
        require((axis["recipes"] or {}).get("selected", []) == recipes, "wrong recipe selection")
        require(dispositions(axis["verdicts"], axis["recipes"], summary["binary_sha256"])[1] == listed,
                "wrong native exceptions")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(dest="command", required=True)
    packer = sub.add_parser("pack")
    packer.add_argument("--summary", type=Path, required=True)
    packer.add_argument("--sha256", required=True)
    notes = sub.add_parser("notes")
    notes.add_argument("--summary", type=Path, required=True)
    sub.add_parser("claims").add_argument("--version", required=True)
    for command in ("build", "check"):
        p = sub.add_parser(command)
        p.add_argument("--binary", required=True)
        p.add_argument("--commit", required=True)
        p.add_argument("--results", required=True, type=Path)
        p.add_argument("--out" if command == "build" else "--summary", required=True, type=Path)
    args = parser.parse_args()
    try:
        if args.command == "notes":
            print(release_notes(read_object(args.summary)), end="")
            return
        if args.command == "pack":
            print(pack(args.summary.read_bytes(), args.sha256), end="")
            return
        if args.command == "claims":
            extra = os.environ.get("LPM_CLAIMED_OPERATIONS")
            names = extra.split(",") if extra is not None else []
            require(len(set(names)) == len(names) and set(names) <= registry_ops(ROOT), "invalid claims")
            print(",".join(sorted(set(names) | declared_claims(args.version) | {"tracks.mute", "tracks.solo"})))
            return
        summary = build(args.binary, args.commit, logic_version(), args.results)
        data = encode(attach_projections(summary, args.binary, args.results, save=args.command == "build"))
        if args.command == "build":
            with args.out.open("xb") as stream:
                stream.write(data)
        elif args.summary.is_symlink() or not args.summary.is_file() or args.summary.read_bytes() != data:
            raise ValueError("summary differs from the native run")
        else:
            print(hashlib.sha256(data).hexdigest())
    except PendingLocale as pending:
        print(pending)
        sys.exit(75)
    except (OSError, ValueError, TypeError, KeyError, AttributeError) as error:
        sys.exit(f"qualification summary refused: {error}")


if __name__ == "__main__":
    main()
