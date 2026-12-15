#!/usr/bin/env python3
import copy
import gzip
import hashlib
import importlib.util
import io
import json
from pathlib import Path
import shutil
import struct
import subprocess
import sys
import tarfile
import tempfile
import unittest
from unittest import mock
import zipfile

REPO = Path(__file__).resolve().parents[1]
VERIFIER = REPO / "Scripts" / "release-verify-candidate.py"
SOURCE = "a" * 40
VERSION = "v3.19.0"
RUN_ID = 12345
ATTEMPT = 2
ARTIFACT_ID = 9001
ARTIFACT_DIGEST = "sha256:" + "d" * 64


def universal_fixture(wide=False, reverse=False):
    """Only the universal and executable headers are under test. No runnable code."""
    data = bytearray(256)
    struct.pack_into(">II", data, 0, 0xcafebabf if wide else 0xcafebabe, 2)
    rows = [(0x01000007, 3, 128), (0x0100000c, 0, 192)]
    for index, (cpu, subtype, offset) in enumerate(rows[::-1] if reverse else rows):
        if wide:
            struct.pack_into(">IIQQII", data, 8 + index * 32, cpu, subtype, offset, 64, 6, 0)
        else:
            struct.pack_into(">5I", data, 8 + index * 20, cpu, subtype, offset, 64, 6)
        struct.pack_into("<8I", data, offset, 0xfeedfacf, cpu, subtype, 2, 1, 24, 0, 0)
        struct.pack_into("<II", data, offset + 32, 0x80000028, 24)
    return bytes(data)


CANDIDATE = universal_fixture()


def sha256(path):
    return hashlib.sha256(Path(path).read_bytes()).hexdigest()


def load_verifier():
    spec = importlib.util.spec_from_file_location("release_verifier", VERIFIER)
    verifier = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(verifier)
    return verifier


class CandidateVerifierTests(unittest.TestCase):
    def setUp(self):
        self.temp = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, self.temp)

    def write_json(self, name, value):
        path = self.temp / name
        path.write_text(json.dumps(value), encoding="utf-8")
        return path

    def invoke(self, *arguments):
        return subprocess.run(
            [sys.executable, str(VERIFIER), *map(str, arguments)],
            cwd=REPO, text=True, capture_output=True, check=False,
        )

    def valid_run(self):
        workflow = {"id": 77, "path": ".github/workflows/release.yml"}
        run = {
            "id": RUN_ID, "event": "workflow_dispatch", "workflow_id": 77,
            "path": ".github/workflows/release.yml", "head_branch": "main",
            "head_sha": SOURCE, "status": "completed", "conclusion": "success",
            "run_attempt": ATTEMPT,
            "repository": {"id": 700, "full_name": "MongLong0214/logic-pro-mcp"},
            "head_repository": {"id": 700},
        }
        artifacts = {"total_count": 1, "artifacts": [{
            "id": ARTIFACT_ID, "name": f"release-candidate-{RUN_ID}-{ATTEMPT}",
            "expired": False, "size_in_bytes": 4096, "digest": ARTIFACT_DIGEST,
            "workflow_run": {"id": RUN_ID, "head_sha": SOURCE, "head_branch": "main",
                             "repository_id": 700, "head_repository_id": 700},
        }]}
        jobs = {"total_count": 3, "jobs": [
            {"id": 1, "run_id": RUN_ID, "run_attempt": ATTEMPT, "head_sha": SOURCE,
             "name": "candidate-package", "status": "completed", "conclusion": "success"},
            {"id": 2, "run_id": RUN_ID, "run_attempt": ATTEMPT, "head_sha": SOURCE,
             "name": "candidate-install-macos-15-intel", "status": "completed", "conclusion": "success"},
            {"id": 3, "run_id": RUN_ID, "run_attempt": ATTEMPT, "head_sha": SOURCE,
             "name": "candidate-install-macos-26", "status": "completed", "conclusion": "success"},
        ]}
        for job, runner, steps in zip(jobs["jobs"],
                ["macos-15-intel", "macos-15-intel", "macos-26"], [
                    ["Bind dispatch to exact main candidate",
                     "Verify pinned Apple corpus, citations and every declared locale",
                     "Build release binary once", "Sign release binary", "Package release candidate",
                     "Verify package and fixed outer inventory", "Upload immutable candidate"],
                    ["Verify and install exact candidate"],
                    ["Verify and install exact candidate"],
                ]):
            job["labels"] = [runner]
            job["steps"] = [{"name": step, "number": number, "status": "completed", "conclusion": "success"}
                            for number, step in enumerate(steps, start=1)]
        return workflow, run, artifacts, jobs

    def run_args(self, workflow, run, artifacts, jobs):
        return [
            "run", "--workflow-json", self.write_json("workflow.json", workflow),
            "--run-json", self.write_json("run.json", run),
            "--artifacts-json", self.write_json("artifacts.json", artifacts),
            "--jobs-json", self.write_json("jobs.json", jobs),
            "--repository", "MongLong0214/logic-pro-mcp", "--source-sha", SOURCE,
            "--run-id", str(RUN_ID), "--expected-attempt", str(ATTEMPT),
        ]

    def test_run_contract_rejects_identity_state_attempt_and_artifact_ambiguity(self):
        workflow, run, artifacts, jobs = self.valid_run()
        self.assertEqual(self.invoke(*self.run_args(workflow, run, artifacts, jobs)).returncode, 0)
        with_similar = {"total_count": 2, "artifacts": artifacts["artifacts"] + [{
            **artifacts["artifacts"][0], "id": 9002,
            "name": f"release-candidate-{RUN_ID}-{ATTEMPT}-similar",
        }]}
        self.assertEqual(self.invoke(*self.run_args(workflow, run, with_similar, jobs)).returncode, 0)

        cases = []
        for field, value in [
            ("event", "push"), ("workflow_id", 99), ("path", ".github/workflows/other.yml"),
            ("head_branch", "feature"), ("head_sha", "b" * 40), ("status", "in_progress"),
            ("conclusion", "failure"), ("run_attempt", 3),
        ]:
            changed = copy.deepcopy(run)
            changed[field] = value
            cases.append((workflow, changed, artifacts, jobs))
        changed = copy.deepcopy(run)
        changed["repository"]["full_name"] = "other/repo"
        cases.append((workflow, changed, artifacts, jobs))
        changed_workflow = {"id": 77, "path": ".github/workflows/other.yml"}
        cases.append((changed_workflow, run, artifacts, jobs))
        for candidate_artifacts in [
            {"total_count": 0, "artifacts": []},
            {"total_count": 2, "artifacts": artifacts["artifacts"] * 2},
            [{"total_count": 2, "artifacts": artifacts["artifacts"]}],
            {"total_count": 1, "artifacts": [{**artifacts["artifacts"][0], "expired": True}]},
            {"total_count": 1, "artifacts": [{**artifacts["artifacts"][0], "size_in_bytes": 0}]},
            {"total_count": 1, "artifacts": [{**artifacts["artifacts"][0], "name": "wrong"}]},
            {"total_count": 1, "artifacts": [{**artifacts["artifacts"][0], "id": 0}]},
            {"total_count": 1, "artifacts": [{**artifacts["artifacts"][0], "digest": "sha256:bad"}]},
        ]:
            cases.append((workflow, run, candidate_artifacts, jobs))
        for job_change in ["missing", "skipped", "in_progress", "run", "head", "attempt",
                           "duplicate", "truncated"]:
            changed_jobs = copy.deepcopy(jobs)
            if job_change == "missing":
                changed_jobs["jobs"].pop(); changed_jobs["total_count"] = 2
            elif job_change == "skipped": changed_jobs["jobs"][1]["conclusion"] = "skipped"
            elif job_change == "in_progress": changed_jobs["jobs"][1]["status"] = "in_progress"
            elif job_change == "run": changed_jobs["jobs"][1]["run_id"] = RUN_ID - 1
            elif job_change == "head": changed_jobs["jobs"][1]["head_sha"] = "e" * 40
            elif job_change == "attempt": changed_jobs["jobs"][1]["run_attempt"] = ATTEMPT - 1
            elif job_change == "duplicate":
                changed_jobs["jobs"].append(copy.deepcopy(changed_jobs["jobs"][1])); changed_jobs["total_count"] = 4
            else: changed_jobs["total_count"] = 4
            cases.append((workflow, run, artifacts, changed_jobs))
        for index, values in enumerate(cases):
            with self.subTest(index=index):
                result = self.invoke(*self.run_args(*values))
                self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)

    def test_successful_jobs_must_have_performed_the_required_checks(self):
        for index in range(3):
            for fault in ("wrong_runner", "missing", "skipped", "duplicate", "unfinished"):
                with self.subTest(index=index, fault=fault):
                    workflow, run, artifacts, jobs = self.valid_run()
                    job = jobs["jobs"][index]
                    if fault == "wrong_runner":
                        job["labels"] = ["macos-15-intel" if index == 2 else "macos-26"]
                    elif fault == "missing":
                        del job["steps"]
                    elif fault == "skipped":
                        job["steps"][0]["conclusion"] = "skipped"
                    elif fault == "duplicate":
                        job["steps"].append(job["steps"][0])
                    else:
                        job["steps"][-1]["status"] = "in_progress"
                    result = self.invoke(*self.run_args(workflow, run, artifacts, jobs))
                    self.assertNotEqual(result.returncode, 0)

    def test_package_requires_successful_steps_in_workflow_order(self):
        for step in self.valid_run()[3]["jobs"][0]["steps"]:
            with self.subTest(skipped=step["name"]):
                workflow, run, artifacts, jobs = self.valid_run()
                jobs["jobs"][0]["steps"][step["number"] - 1]["conclusion"] = "skipped"
                self.assertNotEqual(self.invoke(*self.run_args(workflow, run, artifacts, jobs)).returncode, 0)

        for fault in ("duplicate_number", "reversed", "missing_number", "boolean_number"):
            with self.subTest(fault=fault):
                workflow, run, artifacts, jobs = self.valid_run()
                steps = jobs["jobs"][0]["steps"]
                verify, upload = steps[-2:]
                if fault == "duplicate_number":
                    upload["number"] = verify["number"]
                elif fault == "reversed":
                    upload["number"], verify["number"] = verify["number"], upload["number"]
                elif fault == "missing_number":
                    del upload["number"]
                else:
                    steps[0]["number"] = True
                self.assertNotEqual(self.invoke(*self.run_args(workflow, run, artifacts, jobs)).returncode, 0)

    def test_run_binds_artifact_origin_and_distinct_attempt_jobs(self):
        workflow, run, artifacts, jobs = self.valid_run()

        def check(candidate, records, expected):
            result = self.invoke(*self.run_args(workflow, run, candidate, records))
            self.assertEqual(result.returncode, expected, result.stdout + result.stderr)

        pages = [{"total_count": 3, "jobs": jobs["jobs"][:1]},
                 {"total_count": 3, "jobs": jobs["jobs"][1:]}]
        check(artifacts, pages, 0)
        for field, value in (("id", RUN_ID + 1), ("head_sha", "b" * 40), ("head_branch", "other"),
                             ("repository_id", 701), ("head_repository_id", 702)):
            with self.subTest(origin=field):
                changed = copy.deepcopy(artifacts)
                changed["artifacts"][0]["workflow_run"][field] = value
                check(changed, pages, 1)
        for fault in ("missing_origin", "shared_artifact_id", "shared_job_id", "missing_attempt"):
            with self.subTest(fault=fault):
                changed = copy.deepcopy(artifacts)
                records = copy.deepcopy(pages)
                if fault == "missing_origin":
                    del changed["artifacts"][0]["workflow_run"]
                elif fault == "shared_artifact_id":
                    changed["total_count"] = 2
                    changed["artifacts"].append({**changed["artifacts"][0], "name": "another"})
                elif fault == "shared_job_id":
                    records[1]["jobs"][0]["id"] = records[0]["jobs"][0]["id"]
                else:
                    del records[1]["jobs"][0]["run_attempt"]
                check(changed, records, 1)

    def valid_tag_text(self, manifest="b" * 64):
        return "\n\n".join([
            f"Release {VERSION}", f"Native-qualified: {SOURCE}",
            f"Candidate-run-id: {RUN_ID}", f"Candidate-run-attempt: {ATTEMPT}",
            f"Candidate-artifact-id: {ARTIFACT_ID}",
            f"Candidate-artifact-digest: {ARTIFACT_DIGEST}",
            f"Candidate-source: {SOURCE}", f"Candidate-manifest-sha256: {manifest}",
        ]) + "\n"

    def test_tag_contract_rejects_lightweight_wrong_target_missing_duplicate_and_malformed(self):
        message = self.temp / "tag.txt"
        valid_text = self.valid_tag_text()
        message.write_text(valid_text, encoding="utf-8")
        valid = ["tag", "--message-file", message, "--version", VERSION,
                 "--object-type", "tag", "--peeled-sha", SOURCE,
                 "--expected-run-id", str(RUN_ID),
                 "--expected-run-attempt", str(ATTEMPT),
                 "--expected-artifact-id", str(ARTIFACT_ID),
                 "--expected-artifact-digest", ARTIFACT_DIGEST,
                 "--expected-source-sha", SOURCE,
                 "--expected-manifest-sha256", "b" * 64]
        self.assertEqual(self.invoke(*valid).returncode, 0)
        cases = [
            ("object", "commit"), ("peeled", "c" * 40),
            ("text", valid_text.replace(f"Candidate-run-id: {RUN_ID}\n", "")),
            ("text", valid_text + f"\nCandidate-run-id: {RUN_ID}\n"),
            ("text", valid_text.replace(f"Candidate-run-attempt: {ATTEMPT}",
                                        "Candidate-run-attempt: 02")),
            ("text", valid_text.replace(f"Candidate-artifact-id: {ARTIFACT_ID}",
                                        "Candidate-artifact-id: 09001")),
            ("text", valid_text.replace(ARTIFACT_DIGEST, "sha256:bad")),
            ("text", valid_text.replace(f"Candidate-source: {SOURCE}",
                                        f" Candidate-source: {SOURCE}")),
        ]
        for index, (kind, value) in enumerate(cases):
            with self.subTest(index=index):
                args = list(valid)
                if kind == "object": args[args.index("--object-type") + 1] = value
                elif kind == "peeled": args[args.index("--peeled-sha") + 1] = value
                else: message.write_text(value, encoding="utf-8")
                self.assertNotEqual(self.invoke(*args).returncode, 0)
                message.write_text(valid_text, encoding="utf-8")
        for option, wrong in [
            ("--expected-run-id", str(RUN_ID + 1)),
            ("--expected-run-attempt", str(ATTEMPT + 1)),
            ("--expected-artifact-id", str(ARTIFACT_ID + 1)),
            ("--expected-artifact-digest", "sha256:" + "e" * 64),
            ("--expected-source-sha", "e" * 40),
            ("--expected-manifest-sha256", "e" * 64),
        ]:
            with self.subTest(option=option):
                args = list(valid)
                args[args.index(option) + 1] = wrong
                self.assertNotEqual(self.invoke(*args).returncode, 0)

    def members(self):
        output = subprocess.check_output(
            ["bash", "Scripts/release-package.sh", "--list-members"], cwd=REPO, text=True)
        return output.splitlines()

    def write_archive(self, path, binary=CANDIDATE, unsafe=False, absolute=False,
                      link=False, duplicate=False, mode=0o755, resources=None):
        with tarfile.open(path, "w:gz") as archive:
            for member in self.members():
                name = member
                if unsafe and member == "docs/SETUP.md": name = "../escape"
                if absolute and member == "docs/SETUP.md": name = "/absolute"
                info = tarfile.TarInfo(name)
                if link and member == "docs/SETUP.md":
                    info.type = tarfile.SYMTYPE
                    info.linkname = "LogicProMCP"
                    archive.addfile(info)
                    continue
                data = binary if member == "LogicProMCP" else (resources or {}).get(member, f"fixture:{member}".encode())
                info.size = len(data)
                info.mode = mode if member == "LogicProMCP" else 0o644
                archive.addfile(info, io.BytesIO(data))
                if duplicate and member == "LogicProMCP":
                    duplicate_info = tarfile.TarInfo(member)
                    duplicate_info.size = len(data)
                    duplicate_info.mode = 0o755
                    archive.addfile(duplicate_info, io.BytesIO(data))

    def write_bundle(self, path, binary=CANDIDATE, version=VERSION, mode=0o755, change=None):
        server = {"type": "binary", "entry_point": "server/LogicProMCP",
                  "mcp_config": {"command": "${__dirname}/server/LogicProMCP", "args": [], "env": {}}}
        if change == "command":
            server["mcp_config"]["command"] = "${__dirname}/server/other"
        if change == "args":
            server["mcp_config"]["args"] = ["--version"]
        if change == "env":
            server["mcp_config"]["env"] = {"MODE": "other"}
        if change == "type":
            server["type"] = "other"
        with zipfile.ZipFile(path, "w") as bundle:
            def add(name, data, permissions=0o100644):
                info = zipfile.ZipInfo(name)
                info.external_attr = permissions << 16
                bundle.writestr(info, data)
            add("manifest.json", json.dumps({"manifest_version": "0.3", "name": "logic-pro-mcp",
                                             "version": version.lstrip("v"), "server": server}))
            add("server/LogicProMCP", binary, (0o120000 if change == "link" else 0o100000) | mode)
            for name in self.members()[1:]:
                changed = change == "resource" and name == "Scripts/logic_bounce.py"
                add("server/" + name, b"changed" if changed else f"fixture:{name}".encode())
            if change == "alias":
                add("server/./LogicProMCP", b"other-binary", 0o100755)
            if change == "case":
                add("server/logicpromcp", b"other-binary", 0o100755)

    def make_package(self, binary=CANDIDATE):
        root = self.temp / "package"
        if root.exists(): shutil.rmtree(root)
        root.mkdir()
        (root / "LogicProMCP").write_bytes(binary)
        (root / "LogicProMCP").chmod(0o755)
        for name in ["LogicProMCP-macOS-universal.tar.gz", "LogicProMCP-macOS-arm64.tar.gz"]:
            self.write_archive(root / name, binary=binary)
        self.write_bundle(root / "LogicProMCP.mcpb", binary=binary)
        (root / "RELEASE-METADATA.json").write_text(json.dumps({
            "version": VERSION, "source_sha": SOURCE, "signing": "adhoc",
            "architectures": ["arm64", "x86_64"],
        }, separators=(",", ":")), encoding="utf-8")
        self.refresh(root)
        return root

    def refresh(self, root):
        inner = ["LogicProMCP-macOS-universal.tar.gz", "LogicProMCP-macOS-arm64.tar.gz", "LogicProMCP",
                 "LogicProMCP.mcpb"]
        (root / "SHA256SUMS.txt").write_text(
            "".join(f"{sha256(root / name)}  {name}\n" for name in inner), encoding="utf-8")
        self.refresh_outer(root)

    def refresh_outer(self, root):
        outer = ["LogicProMCP", "LogicProMCP-macOS-universal.tar.gz",
                 "LogicProMCP-macOS-arm64.tar.gz", "LogicProMCP.mcpb", "RELEASE-METADATA.json", "SHA256SUMS.txt"]
        (root / "release-artifacts.sha256").write_text(
            "".join(f"{sha256(root / name)}  {name}\n" for name in outer), encoding="utf-8")

    def public_args(self, root):
        manifest = root / "release-artifacts.sha256"
        raw = (f"object {SOURCE}\ntype commit\ntag {VERSION}\n"
               "tagger Release <release@example.org> 1700000000 +0000\n\n"
               + self.valid_tag_text(sha256(manifest))).encode()
        manifest.unlink()
        tag = self.temp / "raw-tag"
        tag.write_bytes(raw)
        oid = subprocess.check_output(["git", "hash-object", "-t", "tag", "--stdin"],
                                      input=raw).decode().strip()
        return ["public", "--directory", root, "--version", VERSION, "--tag-file", tag, "--tag-object", oid]

    def assert_rejected(self, args, reason=None):
        result = self.invoke(*args)
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertEqual(result.stdout, "")
        self.assertNotIn("Traceback", result.stderr)
        if reason:
            self.assertIn(reason, result.stderr)

    def assert_both_reject(self, root, reason=None):
        outer = root / "release-artifacts.sha256"
        with self.subTest(command="package"):
            self.assert_rejected(self.package_args(root, sha256(outer)), reason)
        with self.subTest(command="public"):
            self.assert_rejected(self.public_args(root), reason)

    def test_archive_end_markers_may_span_two_records(self):
        verifier = load_verifier()
        archive = self.temp / "aligned.tar.gz"
        for blocks in range(1, tarfile.RECORDSIZE // tarfile.BLOCKSIZE + 1):
            with self.subTest(blocks=blocks):
                binary = b"x" * (blocks * tarfile.BLOCKSIZE)
                self.write_archive(archive, binary=binary)
                verifier.verify_archive(archive.read_bytes(), binary)

    def test_pinned_archives_require_complete_streams_and_readable_resources(self):
        for arch in ("universal", "arm64"):
            for damage in ("truncated", "crc", "trailing"):
                with self.subTest(arch=arch, damage=damage):
                    root = self.make_package()
                    archive = root / f"LogicProMCP-macOS-{arch}.tar.gz"
                    data = bytearray(archive.read_bytes())
                    if damage == "truncated":
                        del data[-8:]
                    elif damage == "crc":
                        data[-8] ^= 1
                    else:
                        data.extend(gzip.compress(b"unexpected payload"))
                    archive.write_bytes(data)
                    self.refresh(root)
                    self.assert_both_reject(root, "archive")

        root = self.make_package()
        bundle = root / "LogicProMCP.mcpb"
        # The fixture stores resources uncompressed. Change one payload byte
        # without updating the member CRC, then pin the resulting download.
        data = bundle.read_bytes()
        self.assertIn(b"fixture", data)
        bundle.write_bytes(data.replace(b"fixture", b"fixturE", 1))
        self.refresh(root)
        self.assert_both_reject(root, "bundle")

    def test_archive_binary_must_be_executable_by_the_extracting_owner(self):
        for arch in ("universal", "arm64"):
            for mode in (0o644, 0o655):
                with self.subTest(arch=arch, mode=mode):
                    root = self.make_package()
                    self.write_archive(root / f"LogicProMCP-macOS-{arch}.tar.gz", mode=mode)
                    self.refresh(root)
                    self.assert_both_reject(root, "archive executable is not executable")

    def test_architecture_claims_require_matching_executable_slices(self):
        # Every copy, checksum and tag agrees. Only the architecture evidence differs.
        for case, offset, value in (
            ("wrong container", 0, 0), ("wrong count", 4, 1),
            ("unsupported cpu", 28, 7), ("overlap", 20, 80),
            ("outside file", 36, 256), ("misaligned", 44, 7),
            ("inside table", 16, 0), ("short header", 40, 31),
            ("wrong magic", 192, 0), ("wrong cpu", 196, 0x01000007),
            ("wrong subtype", 200, 2), ("library", 204, 6),
            ("missing commands", 208, 0), ("commands beyond slice", 212, 40),
        ):
            with self.subTest(case=case):
                data = bytearray(CANDIDATE)
                struct.pack_into(">I" if offset < 128 else "<I", data, offset, value)
                self.assert_both_reject(self.make_package(bytes(data)), "architecture")
        duplicate = bytearray(CANDIDATE)
        duplicate[28:36] = duplicate[8:16]
        duplicate[192:] = duplicate[128:192]
        for data in (CANDIDATE[:12], CANDIDATE[128:192], CANDIDATE[:-1], bytes(duplicate)):
            with self.subTest(length=len(data)):
                self.assert_both_reject(self.make_package(data), "architecture")

    def test_load_commands_must_fill_the_declared_table_in_each_slice(self):
        # Two 16-byte version commands, with no executable code.
        valid = bytearray(CANDIDATE)
        for start in (128, 192):
            struct.pack_into("<II", valid, start + 16, 2, 32)
            struct.pack_into("<8I", valid, start + 32, 0x24, 16, 0, 0, 0x2a, 16, 0, 0)
        load_verifier().verify_architectures(valid)
        for start in (128, 192):
            for case, field, value in (
                ("empty first command", 36, 0), ("misaligned first command", 36, 12),
                ("missing second header", 36, 32), ("second exceeds table", 52, 24),
                ("trailing bytes", 52, 8), ("too few commands", 16, 1),
            ):
                with self.subTest(slice_offset=start, case=case):
                    data = valid.copy()
                    struct.pack_into("<I", data, start + field, value)
                    if case == "misaligned first command":
                        # Keep the total at 32 so only alignment rules this out.
                        struct.pack_into("<II", data, start + 44, 0x2a, 20)
                    self.assert_both_reject(self.make_package(bytes(data)), "architecture")

    def test_universal_table_order_and_offset_width_do_not_change_architectures(self):
        for wide in (True, False):
            root = self.make_package(universal_fixture(wide=wide, reverse=True))
            result = self.invoke(*self.package_args(root, sha256(root / "release-artifacts.sha256")))
            self.assertEqual(result.returncode, 0, result.stderr)
            result = self.invoke(*self.public_args(root))
            self.assertEqual(result.returncode, 0, result.stderr)

    def test_pinned_packages_require_matching_helper_bytes(self):
        for package in ("universal", "arm64", "bundle"):
            with self.subTest(package=package):
                root = self.make_package()
                if package == "bundle":
                    self.write_bundle(root / "LogicProMCP.mcpb", change="resource")
                else:
                    self.write_archive(root / f"LogicProMCP-macOS-{package}.tar.gz",
                                       resources={"Scripts/logic_bounce.py": b"changed"})
                self.refresh(root)
                self.assert_both_reject(root, "Scripts/logic_bounce.py")

    def test_bundle_from_the_release_builder_passes_both_checks(self):
        import build_mcpb

        root = self.make_package()
        resources = {name: (REPO / name).read_bytes() for name in self.members()[1:]}
        for archive in root.glob("*.tar.gz"):
            self.write_archive(archive, resources=resources)
        build_mcpb.build(root / "LogicProMCP", VERSION, root / "LogicProMCP.mcpb",
                         tools=[{"name": "fixture", "description": "fixture"}])
        self.refresh(root)
        result = self.invoke(*self.package_args(root, sha256(root / "release-artifacts.sha256")))
        self.assertEqual(result.returncode, 0, result.stderr)
        result = self.invoke(*self.public_args(root))
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_pinned_bundle_checks_the_installed_executable_and_launch_command(self):
        for change in ("alias", "case", "link", "command", "args", "env", "type"):
            with self.subTest(change=change):
                root = self.make_package()
                self.write_bundle(root / "LogicProMCP.mcpb", change=change)
                self.refresh(root)
                self.assert_both_reject(root, "bundle")

    def test_same_size_replacement_between_lstat_and_open_is_rejected(self):
        verifier = load_verifier()
        path = self.temp / "asset"
        other = self.temp / "other"
        path.write_bytes(b"original")
        other.write_bytes(b"switched")
        open_file = Path.open

        def switch_before_open(file, *args, **kwargs):
            if file == path:
                other.replace(path)
            return open_file(file, *args, **kwargs)

        with mock.patch.object(Path, "open", switch_before_open):
            with self.assertRaisesRegex(verifier.VerificationError, "replaced file: asset"):
                verifier.snapshot(path, 8)
        self.assertEqual(path.read_bytes(), b"switched")

    def test_size_change_on_the_same_open_file_is_rejected(self):
        verifier = load_verifier()
        path = self.temp / "asset"
        open_file = Path.open

        for size in (7, 9):
            with self.subTest(size=size):
                path.write_bytes(b"original")

                def resize_after_open(file, *args, **kwargs):
                    handle = open_file(file, *args, **kwargs)
                    if file == path:
                        with open_file(path, "r+b") as writer:
                            writer.truncate(size)
                    return handle

                with mock.patch.object(Path, "open", resize_after_open):
                    with self.assertRaisesRegex(verifier.VerificationError, "size changed while reading asset"):
                        verifier.snapshot(path, 8)
                self.assertEqual(path.stat().st_size, size)

    def test_archive_comparison_uses_the_executable_that_was_hashed(self):
        verifier = load_verifier()
        snapshot = verifier.package_snapshot
        for public in (False, True):
            with self.subTest(public=public):
                root = self.make_package()
                executable = root / "LogicProMCP"
                original = executable.read_bytes()
                # Pin a loose executable that differs from both archived copies.
                executable.write_bytes(b"different-binary")
                self.refresh(root)
                outer = root / "release-artifacts.sha256"
                args = self.public_args(root) if public else self.package_args(root, sha256(outer))
                parsed = verifier.parser().parse_args(list(map(str, args)))

                def restore_after_hash(*args, **kwargs):
                    result = snapshot(*args, **kwargs)
                    executable.write_bytes(original)
                    return result

                with mock.patch.object(verifier, "package_snapshot", side_effect=restore_after_hash):
                    with self.assertRaisesRegex(verifier.VerificationError, "archive executable differs"):
                        parsed.handler(parsed)
                self.assertEqual(executable.read_bytes(), original)

    def test_metadata_validated_is_the_metadata_that_was_hashed(self):
        verifier = load_verifier()
        for public in (False, True):
            with self.subTest(public=public):
                root = self.make_package()
                metadata = root / "RELEASE-METADATA.json"
                original = metadata.read_bytes()
                metadata.write_bytes(original.replace(SOURCE.encode(), b"e" * 40))
                self.refresh(root)
                outer = root / "release-artifacts.sha256"
                args = self.public_args(root) if public else self.package_args(root, sha256(outer))
                parsed = verifier.parser().parse_args(list(map(str, args)))
                check = verifier.verify_payloads

                def replace_after_hash(*args, **kwargs):
                    metadata.write_bytes(original)
                    return check(*args, **kwargs)

                with mock.patch.object(verifier, "verify_payloads", side_effect=replace_after_hash) as replaced:
                    with self.assertRaisesRegex(verifier.VerificationError, "metadata source SHA mismatch"):
                        parsed.handler(parsed)
                    replaced.assert_called_once()

    def test_candidate_outer_manifest_cannot_change_between_parse_and_digest(self):
        verifier = load_verifier()
        root = self.make_package()
        path = root / "release-artifacts.sha256"
        replacement = self.temp / "other"
        replacement.write_bytes(b"invalid manifest\n")
        expected = sha256(replacement)
        parsed = verifier.parser().parse_args(list(map(str, self.package_args(root, expected))))
        open_file = Path.open

        def change_after_open(file, *args, **kwargs):
            handle = open_file(file, *args, **kwargs)
            if file == path and replacement.exists():
                replacement.replace(path)
            return handle

        with mock.patch.object(Path, "open", change_after_open):
            with self.assertRaises(verifier.VerificationError):
                parsed.handler(parsed)
        self.assertFalse(replacement.exists())

    def test_pinned_checksum_records_require_lf_delimiters(self):
        for separator in (b"\x1e", b"\r\n"):
            with self.subTest(separator=separator):
                root = self.make_package()
                inner = root / "SHA256SUMS.txt"
                inner.write_bytes(inner.read_bytes().replace(b"\n", separator))
                self.refresh_outer(root)
                self.assert_both_reject(root)

    def test_outer_checksums_must_be_lf_terminated_even_with_a_matching_pin(self):
        for separator in (b"\r\n", b"\x1e", b""):
            with self.subTest(separator=separator):
                root = self.make_package()
                outer = root / "release-artifacts.sha256"
                outer.write_bytes(outer.read_bytes()[:-1] + separator)
                self.assert_rejected(self.package_args(root, sha256(outer)), "manifest")

    def test_pinned_inner_checksum_must_describe_its_asset(self):
        root = self.make_package()
        inner = root / "SHA256SUMS.txt"
        inner.write_bytes(b"0" * 64 + inner.read_bytes()[64:])
        self.refresh_outer(root)
        self.assert_both_reject(root, "inner manifest hash mismatch")

    def test_complete_modern_download_rejects_unsigned_metadata(self):
        root = self.make_package()
        meta = root / "RELEASE-METADATA.json"
        meta.write_text(meta.read_text().replace("adhoc", "unsigned"))
        self.refresh(root)
        self.assert_both_reject(root, "signing mode mismatch")

    def test_public_downloads_use_an_independent_tag_pin(self):
        root = self.make_package()
        args = self.public_args(root)
        (root / "LogicProMCP").chmod(0o644)  # HTTP downloads have no executable bit.
        result = self.invoke(*args)
        self.assertEqual(result.returncode, 0, result.stderr)
        report = json.loads(result.stdout)
        self.assertEqual(report["tag_object"], args[-1])
        self.assertEqual(report["executable_sha256"], sha256(root / "LogicProMCP"))
        self.assertEqual(report["source_sha"], SOURCE)
        self.assertEqual(len(report["assets"]), 6)
        self.assertFalse((root / "release-artifacts.sha256").exists())
        for index, value in [(-1, SOURCE), (-1, args[-1][:12]), (4, "v3.19.1")]:
            with self.subTest(index=index, value=value):
                changed = list(args)
                changed[index] = value
                self.assertNotEqual(self.invoke(*changed).returncode, 0)
        tag = self.temp / "raw-tag"
        tag.write_bytes(tag.read_bytes().replace(b"tagger Release", b"tagger Other"))
        self.assert_rejected(args, "object ID mismatch")

    def test_public_substitution_with_matching_local_checksums_fails(self):
        root = self.make_package()
        args = self.public_args(root)
        replacement = b"another-build"
        (root / "LogicProMCP").write_bytes(replacement)
        for archive in root.glob("*.tar.gz"):
            self.write_archive(archive, binary=replacement)
        self.write_bundle(root / "LogicProMCP.mcpb", binary=replacement)
        self.refresh(root)
        (root / "release-artifacts.sha256").unlink()
        self.assert_rejected(args, "differ from the pinned tag manifest")

    def test_public_inventory_and_each_payload_are_checked_even_for_a_pinned_manifest(self):
        for case in ("extra", "missing", "drop-bundle", "symlink", "archive", "bundle", "source"):
            with self.subTest(case=case):
                root = self.make_package()
                if case == "archive":
                    self.write_archive(root / "LogicProMCP-macOS-arm64.tar.gz", binary=b"other")
                if case == "bundle":
                    self.write_bundle(root / "LogicProMCP.mcpb", binary=b"other")
                if case == "source":
                    meta = root / "RELEASE-METADATA.json"
                    meta.write_text(meta.read_text().replace(SOURCE, "d" * 40))
                self.refresh(root)
                args = self.public_args(root)
                if case == "extra":
                    (root / "other").touch()
                if case == "missing":
                    (root / "SHA256SUMS.txt").unlink()
                if case == "drop-bundle":
                    (root / "LogicProMCP.mcpb").unlink()
                if case == "symlink":
                    binary = root / "LogicProMCP"
                    moved = binary.rename(self.temp / "other-binary")
                    binary.symlink_to(moved)
                result = self.invoke(*args)
                self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
                self.assertNotIn("Traceback", result.stderr)

    def test_pre_bundle_public_downloads_do_not_weaken_current_candidate_checks(self):
        root = self.make_package()
        (root / "LogicProMCP.mcpb").unlink()
        meta = root / "RELEASE-METADATA.json"
        meta.write_text(meta.read_text().replace("adhoc", "unsigned"))
        inner = root / "SHA256SUMS.txt"
        inner.write_text("".join(inner.read_text().splitlines(keepends=True)[:-1]))
        outer = root / "release-artifacts.sha256"
        names = ["LogicProMCP", "LogicProMCP-macOS-universal.tar.gz", "LogicProMCP-macOS-arm64.tar.gz",
                 "RELEASE-METADATA.json", "SHA256SUMS.txt"]
        outer.write_text("".join(f"{sha256(root / name)}  {name}\n" for name in names))
        self.assert_rejected(self.package_args(root, sha256(outer)), "inventory mismatch")
        result = self.invoke(*self.public_args(root))
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(json.loads(result.stdout)["assets"], names)

    def package_args(self, root, expected):
        return ["package", "--directory", root, "--version", VERSION, "--source-sha", SOURCE,
                "--expected-manifest-sha", expected]

    def test_package_rejects_metadata_manifest_payload_unsafe_and_link_substitution(self):
        root = self.make_package()
        expected = sha256(root / "release-artifacts.sha256")
        self.assertEqual(self.invoke(*self.package_args(root, expected)).returncode, 0)
        for case in ["missing", "outer", "outer-extra", "manifest-duplicate", "manifest-hash",
                     "duplicate", "version", "source", "architectures", "substitute",
                     "arm-substitute", "unsafe", "absolute", "link", "archive-duplicate",
                     "signing", "bundle-substitute", "bundle-version", "bundle-not-executable"]:
            with self.subTest(case=case):
                root = self.make_package()
                expected = sha256(root / "release-artifacts.sha256")
                if case == "missing":
                    (root / "release-artifacts.sha256").unlink()
                elif case == "outer":
                    (root / "release-artifacts.sha256").write_text("malformed\n")
                elif case == "outer-extra":
                    (root / "unexpected.txt").write_text("extra", encoding="utf-8")
                elif case == "manifest-duplicate":
                    manifest = root / "release-artifacts.sha256"
                    manifest.write_text(manifest.read_text() + manifest.read_text().splitlines()[0] + "\n")
                    expected = sha256(manifest)
                elif case == "manifest-hash":
                    manifest = root / "release-artifacts.sha256"
                    manifest.write_text("z" * 64 + manifest.read_text()[64:])
                    expected = sha256(manifest)
                elif case == "duplicate":
                    (root / "RELEASE-METADATA.json").write_text(
                        '{"version":"v3.19.0","source_sha":"' + SOURCE
                        + '","source_sha":"' + SOURCE + '","signing":"adhoc",'
                          '"architectures":["arm64","x86_64"]}', encoding="utf-8")
                    self.refresh(root); expected = sha256(root / "release-artifacts.sha256")
                elif case.startswith("bundle-"):
                    self.write_bundle(root / "LogicProMCP.mcpb",
                                      binary=b"substitute" if case == "bundle-substitute" else CANDIDATE,
                                      version="v3.18.0" if case == "bundle-version" else VERSION,
                                      mode=0o644 if case == "bundle-not-executable" else 0o755)
                    self.refresh(root); expected = sha256(root / "release-artifacts.sha256")
                elif case in {"version", "source", "architectures", "signing"}:
                    metadata = json.loads((root / "RELEASE-METADATA.json").read_text())
                    if case == "signing": metadata["signing"] = "developer-id"
                    if case == "version": metadata["version"] = "v3.18.0"
                    if case == "source": metadata["source_sha"] = "c" * 40
                    if case == "architectures": metadata["architectures"] = ["arm64"]
                    (root / "RELEASE-METADATA.json").write_text(json.dumps(metadata), encoding="utf-8")
                    self.refresh(root); expected = sha256(root / "release-artifacts.sha256")
                else:
                    archive = root / ("LogicProMCP-macOS-arm64.tar.gz" if case == "arm-substitute"
                                      else "LogicProMCP-macOS-universal.tar.gz")
                    self.write_archive(archive, binary=b"substitute" if case == "substitute" else CANDIDATE,
                                       unsafe=case == "unsafe", absolute=case == "absolute",
                                       link=case == "link", duplicate=case == "archive-duplicate")
                    if case == "arm-substitute":
                        self.write_archive(archive, binary=b"arm-substitute")
                    self.refresh(root); expected = sha256(root / "release-artifacts.sha256")
                result = self.invoke(*self.package_args(root, expected))
                self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)

    def test_public_assets_require_the_exact_six_names_and_candidate_bytes(self):
        candidate = self.make_package()
        expected = self.temp / "expected"
        actual = self.temp / "actual"
        expected.mkdir(); actual.mkdir()
        assets = ["LogicProMCP", "LogicProMCP-macOS-universal.tar.gz",
                  "LogicProMCP-macOS-arm64.tar.gz", "LogicProMCP.mcpb", "RELEASE-METADATA.json", "SHA256SUMS.txt"]
        for name in assets:
            shutil.copy2(candidate / name, expected / name)
            shutil.copy2(candidate / name, actual / name)
        args = ["assets", "--expected-directory", expected, "--actual-directory", actual]
        self.assertEqual(self.invoke(*args).returncode, 0)
        for case in ["missing", "extra", "mismatch"]:
            shutil.rmtree(actual); actual.mkdir()
            for name in assets: shutil.copy2(candidate / name, actual / name)
            if case == "missing": (actual / assets[0]).unlink()
            if case == "extra": (actual / "unexpected").write_text("extra")
            if case == "mismatch": (actual / assets[0]).write_bytes(b"different")
            with self.subTest(case=case):
                self.assertNotEqual(self.invoke(*args).returncode, 0)

    def test_public_asset_comparison_checks_each_opened_file_and_resume_limits(self):
        verifier = load_verifier()
        expected, actual = self.temp / "expected", self.temp / "actual"
        expected.mkdir()
        actual.mkdir()
        for name in verifier.PUBLIC_ASSETS:
            (expected / name).write_bytes(b"original")
            (actual / name).write_bytes(b"original")
        args = verifier.parser().parse_args(["assets", "--expected-directory", str(expected),
                                             "--actual-directory", str(actual)])
        open_file = Path.open
        for partial in (False, True):
            args.allow_missing_actual = partial
            if partial:
                (actual / "SHA256SUMS.txt").unlink()
            for directory in (expected, actual):
                with self.subTest(partial=partial, directory=directory.name):
                    path = directory / "LogicProMCP"
                    path.write_bytes(b"mismatch")
                    replacement = self.temp / "replacement"
                    replacement.write_bytes(b"original")

                    def change_before_open(file, *pos, **kw):
                        if file == path:
                            replacement.replace(file)
                        return open_file(file, *pos, **kw)

                    with mock.patch.object(Path, "open", change_before_open):
                        with self.assertRaisesRegex(verifier.VerificationError, "replaced file"):
                            args.handler(args)
            with mock.patch("builtins.print"):
                args.handler(args)
        # Even assets awaiting upload must fit the candidate limits.
        for limit, maximum in [("MEMBER_LIMIT", 8), ("PACKAGE_LIMIT", 48)]:
            with self.subTest(limit=limit), mock.patch.object(verifier, limit, maximum):
                (expected / "SHA256SUMS.txt").write_bytes(b"oversized")
                with self.assertRaisesRegex(verifier.VerificationError, "size limit"):
                    args.handler(args)

    def test_artifact_zip_digest_inventory_and_safe_extraction(self):
        package = self.make_package()
        archive = self.temp / "artifact.zip"
        with zipfile.ZipFile(archive, "w") as output:
            for name in ["LogicProMCP", "LogicProMCP-macOS-universal.tar.gz",
                         "LogicProMCP-macOS-arm64.tar.gz", "LogicProMCP.mcpb", "RELEASE-METADATA.json",
                         "SHA256SUMS.txt", "release-artifacts.sha256"]:
                output.write(package / name, name)
        destination = self.temp / "extracted"
        args = ["extract", "--zip", archive, "--directory", destination,
                "--expected-digest", "sha256:" + sha256(archive)]
        self.assertEqual(self.invoke(*args).returncode, 0)
        self.assertEqual(sorted(path.name for path in destination.iterdir()),
                         sorted(path.name for path in package.iterdir()))
        for case in ["digest", "extra", "absolute", "traversal", "duplicate", "symlink"]:
            bad = self.temp / f"{case}.zip"
            with zipfile.ZipFile(bad, "w") as output:
                for name in ["LogicProMCP", "LogicProMCP-macOS-universal.tar.gz",
                             "LogicProMCP-macOS-arm64.tar.gz", "LogicProMCP.mcpb", "RELEASE-METADATA.json",
                             "SHA256SUMS.txt", "release-artifacts.sha256"]:
                    output.write(package / name, name)
                if case == "extra": output.writestr("unexpected", b"extra")
                if case == "absolute": output.writestr("/absolute", b"bad")
                if case == "traversal": output.writestr("../escape", b"bad")
                if case == "duplicate": output.writestr("LogicProMCP", b"duplicate")
                if case == "symlink":
                    entry = zipfile.ZipInfo("link")
                    entry.create_system = 3
                    entry.external_attr = (0o120777 << 16)
                    output.writestr(entry, "LogicProMCP")
            destination = self.temp / f"extract-{case}"
            digest = "sha256:" + ("0" * 64 if case == "digest" else sha256(bad))
            result = self.invoke("extract", "--zip", bad, "--directory", destination,
                                 "--expected-digest", digest)
            with self.subTest(case=case):
                self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)


if __name__ == "__main__":
    unittest.main()
