#!/usr/bin/env python3
"""`Scripts/build_mcpb.py`: the Claude Desktop bundle's manifest and layout."""
import importlib.util
import json
import os
import stat
import sys
import tempfile
import unittest
import zipfile
from pathlib import Path

HERE = Path(__file__).resolve().parent
_spec = importlib.util.spec_from_file_location("build_mcpb", HERE / "build_mcpb.py")
B = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(B)

TOOLS = [{"name": "logic_transport", "description": "Transport."}]


class BuildMcpbTests(unittest.TestCase):
    def build(self, version="v3.21.0", tools=TOOLS):
        root = Path(tempfile.mkdtemp())
        binary = root / "LogicProMCP"
        binary.write_bytes(b"binary-bytes")
        out = root / "LogicProMCP.mcpb"
        B.build(binary, version, out, tools=tools)
        return out

    def test_manifest_is_a_macos_binary_bundle_for_the_release_version(self):
        with zipfile.ZipFile(self.build()) as bundle:
            manifest = json.loads(bundle.read("manifest.json"))
        self.assertEqual(manifest["manifest_version"], "0.3")
        self.assertEqual(manifest["version"], "3.21.0")
        self.assertEqual(manifest["compatibility"], {"platforms": ["darwin"]})
        self.assertEqual(manifest["server"], {
            "type": "binary", "entry_point": "server/LogicProMCP",
            "mcp_config": {"command": "${__dirname}/server/LogicProMCP", "args": [], "env": {}}})
        self.assertEqual(manifest["tools"], TOOLS)
        for field in ("name", "description", "author"):
            self.assertTrue(manifest[field], field)
        # Claude Desktop names the install folder local.mcpb.<author>.<name>; doctor looks there.
        self.assertEqual(f"local.mcpb.{manifest['author']['name'].lower()}.{manifest['name']}",
                         "local.mcpb.monglong0214.logic-pro-mcp")

    def test_binary_is_executable_and_helpers_sit_beside_it(self):
        with zipfile.ZipFile(self.build()) as bundle:
            self.assertEqual(bundle.read("server/LogicProMCP"), b"binary-bytes")
            mode = bundle.getinfo("server/LogicProMCP").external_attr >> 16
            self.assertTrue(mode & stat.S_IXUSR)
            names = set(bundle.namelist())
        for helper in B.HELPERS:
            self.assertIn(f"server/{helper}", names)

    def test_helpers_match_the_release_tarball_members(self):
        members = os.popen(f"bash {HERE / 'release-package.sh'} --list-members").read().split()
        self.assertEqual(members, ["LogicProMCP"] + B.HELPERS)

    def test_the_same_inputs_give_the_same_bytes(self):
        self.assertEqual(self.build().read_bytes(), self.build().read_bytes())

    def test_no_tools_is_refused(self):
        with self.assertRaises(SystemExit):
            self.build(tools=[])


if __name__ == "__main__":
    unittest.main()
