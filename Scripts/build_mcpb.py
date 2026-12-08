#!/usr/bin/env python3
"""Build `LogicProMCP.mcpb`, the one-click Claude Desktop bundle (MCP Bundle format, manifest 0.3).

The bundle is a zip: `manifest.json` at the root, the release binary at `server/LogicProMCP`, and the
same helper scripts the release tarball ships, under `server/` so the binary finds them beside itself.
The tool list is read from the binary (`tools/list` over stdio), so the manifest cannot drift from it.

    python3 Scripts/build_mcpb.py --binary LogicProMCP --version v3.21.0 --out LogicProMCP.mcpb
"""
import argparse
import json
import os
import subprocess
import sys
import zipfile
from pathlib import Path

REPO = Path(__file__).resolve().parent.parent
BUNDLE_NAME = "LogicProMCP.mcpb"
# Same members as the release tarball (`Scripts/release-package.sh --list-members`), minus the binary.
HELPERS = [
    "docs/SETUP.md",
    "Scripts/install-keycmds.sh",
    "Scripts/uninstall-keycmds.sh",
    "Scripts/keycmd-preset.plist",
    "Scripts/LogicProMCP-Scripter.js",
    "Scripts/logic_bounce.py",
    "Scripts/logic_bounce_ui.py",
    "Scripts/logic_ui_jxa.py",
    "Scripts/logic_input_source.py",
    "Scripts/logic_variants.py",
    "Scripts/logic_ui_labels.py",
]
ICON = "docs/media/logic-pro-mcp-icon.png"
# A fixed timestamp keeps the zip bytes a function of the inputs alone.
ZIP_TIME = (2020, 1, 1, 0, 0, 0)


def list_tools(binary):
    """Ask the binary for its tools over stdio. Returns [{name, description}] in the server's order."""
    requests = [
        {"jsonrpc": "2.0", "id": 1, "method": "initialize",
         "params": {"protocolVersion": "2025-06-18", "capabilities": {},
                    "clientInfo": {"name": "build-mcpb", "version": "1"}}},
        {"jsonrpc": "2.0", "method": "notifications/initialized"},
        {"jsonrpc": "2.0", "id": 2, "method": "tools/list"},
    ]
    stdin = "".join(json.dumps(r) + "\n" for r in requests)
    proc = subprocess.Popen([str(binary)], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                            stderr=subprocess.DEVNULL, text=True)
    proc.stdin.write(stdin)
    proc.stdin.flush()
    try:
        for line in proc.stdout:
            try:
                message = json.loads(line)
            except ValueError:
                continue
            if message.get("id") == 2:
                tools = message["result"]["tools"]
                return [{"name": t["name"], "description": first_sentence(t.get("description", ""))} for t in tools]
    finally:
        proc.stdin.close()
        proc.kill()
        proc.wait()
    raise SystemExit("build_mcpb: the binary never answered tools/list")


def first_sentence(text):
    line = text.strip().split("\n", 1)[0]
    cut = line.find(". ")
    return (line[:cut + 1] if cut > 0 else line)[:200]


def manifest(version, tools):
    version = version[1:] if version.startswith("v") else version
    return {
        "manifest_version": "0.3",
        "name": "logic-pro-mcp",
        "display_name": "Logic Pro MCP",
        "version": version,
        "description": "Control Logic Pro from Claude: transport, tracks, mixer, MIDI, plugins and project readback.",
        "long_description": (
            "Native macOS MCP server for Logic Pro. On first use, run "
            "`LogicProMCP --request-permissions` from the bundle's server folder, or allow the macOS prompts, "
            "so that Accessibility and Automation are granted to the LogicProMCP binary itself: Claude Desktop "
            "starts it as its own privacy principal, so grants held by Claude do not apply."
        ),
        "author": {"name": "MongLong0214", "url": "https://github.com/MongLong0214"},
        "repository": {"type": "git", "url": "https://github.com/MongLong0214/logic-pro-mcp"},
        "homepage": "https://logicpromcp.com",
        "documentation": "https://github.com/MongLong0214/logic-pro-mcp/blob/main/docs/SETUP.md#claude-desktop",
        "support": "https://github.com/MongLong0214/logic-pro-mcp/issues",
        "license": "MIT",
        "keywords": ["logic-pro", "daw", "music-production", "midi", "macos"],
        "server": {
            "type": "binary",
            "entry_point": "server/LogicProMCP",
            "mcp_config": {"command": "${__dirname}/server/LogicProMCP", "args": [], "env": {}},
        },
        "tools": tools,
        "compatibility": {"platforms": ["darwin"]},
        **({"icon": "icon.png"} if (REPO / ICON).is_file() else {}),
    }


def add(archive, arcname, data, mode):
    info = zipfile.ZipInfo(arcname, ZIP_TIME)
    info.compress_type = zipfile.ZIP_DEFLATED
    info.external_attr = (0o100000 | mode) << 16
    archive.writestr(info, data)


def build(binary, version, out, tools=None):
    binary = Path(binary)
    tools = list_tools(binary) if tools is None else tools
    if not tools:
        raise SystemExit("build_mcpb: the binary reported no tools")
    doc = manifest(version, tools)
    with zipfile.ZipFile(out, "w") as archive:
        add(archive, "manifest.json", json.dumps(doc, indent=2) + "\n", 0o644)
        if "icon" in doc:
            add(archive, "icon.png", (REPO / ICON).read_bytes(), 0o644)
        add(archive, "server/LogicProMCP", binary.read_bytes(), 0o755)
        for member in HELPERS:
            path = REPO / member
            add(archive, f"server/{member}", path.read_bytes(), 0o755 if member.endswith(".sh") else 0o644)
    return doc


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__.split("\n", 1)[0])
    parser.add_argument("--binary", required=True)
    parser.add_argument("--version", required=True)
    parser.add_argument("--out", default=BUNDLE_NAME)
    args = parser.parse_args(argv)
    doc = build(args.binary, args.version, args.out)
    print(f"{args.out}: {doc['name']} {doc['version']}, {len(doc['tools'])} tools", file=sys.stderr)
    return 0


if __name__ == "__main__":
    sys.exit(main())
