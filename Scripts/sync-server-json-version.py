#!/usr/bin/env python3
"""Point `server.json` at one release: the version string AND the release URL, together.

WHY THIS IS A SCRIPT AND NOT FOUR LINES OF YAML
-----------------------------------------------
It was four lines of YAML, inside `publish-mcp.yml`:

    jq --arg version "$VERSION" '.version = $version' server.json > server.json.tmp

That rewrites `.version` and leaves `distribution.release` alone, so a publish of version N
advertises version N and links to release N-1. Nothing could see it: the rewrite happened on a
runner, against a file the workflow then published and threw away, so the wrong record existed
only in the registry. A refusal nobody can drive is a refusal nobody has watched, and this one had
never been watched at all.

Here it has `test_sync_server_json_version.py` beside it, and the both-fields case is the first one.

WHAT IT REFUSES
---------------
* a version that is not strict SemVer -- the registry publish holds `id-token: write`, so the
  version reaches this from a tag name, which is attacker-controllable in the general case. The
  workflow checks this too; this is the enforcement site rather than a second copy of the rule.
* a `server.json` with no `distribution.release` -- the shape changed, and writing only `.version`
  into it is exactly the defect above. Refuse rather than half-write.
* a `distribution.release` that is not a release-tag URL -- rewriting the tag inside a URL that
  points somewhere else would silently move the link.

Exit: 0 = both fields now name `version` - 1 = refused, and nothing was written
"""
import json
import os
import re
import sys

import release_notes

SEMVER = re.compile(r"^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)"
                    r"(-((0|[1-9][0-9]*|[0-9A-Za-z-]*[A-Za-z-][0-9A-Za-z-]*)"
                    r"(\.(0|[1-9][0-9]*|[0-9A-Za-z-]*[A-Za-z-][0-9A-Za-z-]*))*))?$")
PUBLISHER = "io.modelcontextprotocol.registry/publisher-provided"
SHA256 = re.compile(r"^[0-9a-f]{64}$")
MCPB_ASSET = "LogicProMCP.mcpb"
RELEASE_URL = re.compile(r"^https://github\.com/[^/]+/[^/]+/releases/tag/v.+$")


def mcpb_package(repository_url: str, version: str, sha256: str) -> dict:
    """The registry `packages` entry for the release's Claude Desktop bundle."""
    return {"registryType": "mcpb",
            "identifier": f"{repository_url}/releases/download/v{version}/{MCPB_ASSET}",
            "fileSha256": sha256,
            "transport": {"type": "stdio"}}


def sync(path: str, version: str, mcpb_sha256: str = None) -> list:
    """Rewrite `path` in place. Returns the problems; on any problem nothing is written.

    With `mcpb_sha256`, `packages` becomes exactly the release's `.mcpb` entry. Without it an existing
    `packages` is dropped rather than left naming another release's bytes."""
    version = version[1:] if version.startswith("v") else version
    if not SEMVER.match(version):
        return [f"{version!r} is not strict SemVer (MAJOR.MINOR.PATCH[-prerelease])"]
    if mcpb_sha256 is not None and not SHA256.match(mcpb_sha256):
        return [f"{mcpb_sha256!r} is not a lowercase sha256"]
    try:
        with open(path, encoding="utf-8") as handle:
            doc = json.load(handle)
    except (OSError, ValueError) as exc:
        return [f"{path} could not be read as JSON: {exc}"]

    distribution = (doc.get("_meta", {}).get(PUBLISHER, {}) or {}).get("distribution")
    if not isinstance(distribution, dict) or "release" not in distribution:
        return [f"{path} has no `_meta.{PUBLISHER}.distribution.release`. The shape changed; "
                f"writing only `.version` would publish a version that links to another release, "
                f"which is the defect this script exists to make impossible."]
    if not RELEASE_URL.match(str(distribution["release"])):
        return [f"`distribution.release` is {distribution['release']!r}, which is not a GitHub "
                f"release-tag URL. Refusing to substitute a tag into it."]

    try:
        counts = release_notes.surface_counts(release_notes.ROOT)
    except (OSError, ValueError) as error:
        return [f"Cannot read surface counts: {error}"]
    capabilities = doc["_meta"][PUBLISHER].setdefault("capabilities", {})
    if not isinstance(capabilities, dict):
        return ["Invalid capabilities"]
    capabilities.update({key: counts[key] for key in release_notes.REGISTRY_COUNTS})
    doc["version"] = version
    if mcpb_sha256 is not None:
        repository = str(doc.get("repository", {}).get("url", "")).rstrip("/")
        doc["packages"] = [mcpb_package(repository, version, mcpb_sha256)]
    else:
        doc.pop("packages", None)
    distribution["release"] = re.sub(r"/tag/v[^/]+$", f"/tag/v{version}", distribution["release"])
    with open(path, "w", encoding="utf-8") as handle:
        json.dump(doc, handle, ensure_ascii=False, indent=2)
        handle.write("\n")
    return []


def main(argv) -> int:
    argv = list(argv)
    mcpb_sha256 = None
    if "--mcpb-sha256" in argv:
        at = argv.index("--mcpb-sha256")
        if at + 1 >= len(argv):
            print("--mcpb-sha256 needs a value", file=sys.stderr)
            return 1
        mcpb_sha256 = argv[at + 1]
        del argv[at:at + 2]
    if len(argv) not in (2, 3):
        print(f"usage: {os.path.basename(argv[0])} <version> [server.json] [--mcpb-sha256 <hex>]", file=sys.stderr)
        return 1
    repo = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
    path = argv[2] if len(argv) == 3 else os.path.join(repo, "server.json")
    problems = sync(path, argv[1], mcpb_sha256)
    for problem in problems:
        print(f"sync-server-json-version: {problem}", file=sys.stderr)
    if problems:
        return 1
    with open(path, encoding="utf-8") as handle:
        doc = json.load(handle)
    release = doc["_meta"][PUBLISHER]["distribution"]["release"]
    print(f"server.json version {doc['version']} -> {release}")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
