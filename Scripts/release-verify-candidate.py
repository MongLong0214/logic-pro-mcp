#!/usr/bin/env python3
"""Fail-closed verifier for release candidate identity and bytes."""

import argparse
import hashlib
import io
import json
import os
from pathlib import Path, PurePosixPath
import re
import stat
import struct
import sys
import tarfile
import zipfile
import zlib


WORKFLOW_PATH = ".github/workflows/release.yml"
PACKAGE_FILES = [
    "LogicProMCP",
    "LogicProMCP-macOS-universal.tar.gz",
    "LogicProMCP-macOS-arm64.tar.gz",
    "LogicProMCP.mcpb",
    "RELEASE-METADATA.json",
    "SHA256SUMS.txt",
    "release-artifacts.sha256",
]
PUBLIC_ASSETS = PACKAGE_FILES[:6]
INNER_FILES = [
    "LogicProMCP-macOS-universal.tar.gz",
    "LogicProMCP-macOS-arm64.tar.gz",
    "LogicProMCP",
    "LogicProMCP.mcpb",
]
MEMBER_LIMIT = 512 * 1024 * 1024
PACKAGE_LIMIT = 1024 * 1024 * 1024
SIGNING_MODES = {"adhoc", "self-signed"}
ARCHIVE_MEMBERS = [
    "LogicProMCP",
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
SHA = re.compile(r"[0-9a-f]{40}")
SHA256 = re.compile(r"[0-9a-f]{64}")
DIGEST = re.compile(r"sha256:[0-9a-f]{64}")
VERSION = re.compile(
    r"v(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)"
    r"(?:-((?:0|[1-9][0-9]*|[0-9A-Za-z-]*[A-Za-z-][0-9A-Za-z-]*)"
    r"(?:\.(?:0|[1-9][0-9]*|[0-9A-Za-z-]*[A-Za-z-][0-9A-Za-z-]*))*))?"
)


class VerificationError(Exception):
    pass


def require(condition, message):
    if not condition:
        raise VerificationError(message)


def strict_object(pairs):
    result = {}
    for key, value in pairs:
        if key in result:
            raise VerificationError(f"duplicate JSON key: {key}")
        result[key] = value
    return result


def read_json(path):
    try:
        return json.loads(Path(path).read_text(encoding="utf-8"), object_pairs_hook=strict_object)
    except (OSError, UnicodeError, json.JSONDecodeError) as error:
        raise VerificationError(f"invalid JSON {path}: {error}") from error


def positive_decimal(value, label):
    require(isinstance(value, int) and not isinstance(value, bool) and value > 0,
            f"{label} must be a positive integer")
    return value


def canonical_decimal(value, label):
    require(re.fullmatch(r"[1-9][0-9]*", value or "") is not None,
            f"{label} must be canonical positive decimal")
    return int(value)


def sha256(path):
    with Path(path).open("rb") as handle:
        return stream_sha256(handle)


def stream_sha256(handle):
    digest = hashlib.sha256()
    for block in iter(lambda: handle.read(1024 * 1024), b""):
        digest.update(block)
    return digest.hexdigest()


def regular_file(path, label):
    try:
        mode = os.lstat(path).st_mode
    except OSError as error:
        raise VerificationError(f"missing {label}: {path}") from error
    require(stat.S_ISREG(mode), f"{label} must be a regular file: {path}")


def flatten_pages(document, list_key, label):
    pages = document if isinstance(document, list) else [document]
    require(pages, f"{label} pagination returned no pages")
    values = []
    totals = set()
    for page in pages:
        require(isinstance(page, dict), f"{label} page must be an object")
        total = page.get("total_count")
        require(isinstance(total, int) and not isinstance(total, bool) and total >= 0,
                f"{label} total_count must be a nonnegative integer")
        totals.add(total)
        page_values = page.get(list_key)
        require(isinstance(page_values, list), f"{label} page has no {list_key} list")
        values.extend(page_values)
    require(len(totals) == 1, f"{label} pages disagree on total_count")
    require(totals == {len(values)}, f"{label} pagination is incomplete or duplicated")
    ids = set()
    for record in values:
        require(isinstance(record, dict), f"{label} entry must be an object")
        identity = positive_decimal(record.get("id"), f"{label} id")
        require(identity not in ids, f"duplicate {label} id across result pages")
        ids.add(identity)
    return values


def command_run(args):
    workflow = read_json(args.workflow_json)
    run = read_json(args.run_json)
    artifacts_document = read_json(args.artifacts_json)
    jobs_document = read_json(args.jobs_json)
    require(isinstance(workflow, dict), "workflow response must be an object")
    workflow_id = positive_decimal(workflow.get("id"), "workflow id")
    require(workflow.get("path") == WORKFLOW_PATH, "workflow path mismatch")
    require(isinstance(run, dict), "run response must be an object")
    require(positive_decimal(run.get("id"), "run id") == args.run_id, "run id mismatch")
    require(run.get("event") == "workflow_dispatch", "candidate run event mismatch")
    require(positive_decimal(run.get("workflow_id"), "run workflow id") == workflow_id, "candidate workflow id mismatch")
    require(run.get("path") == WORKFLOW_PATH, "candidate run workflow path mismatch")
    require(run.get("head_branch") == "main", "candidate branch is not main")
    require(run.get("head_sha") == args.source_sha, "candidate source SHA mismatch")
    require(run.get("status") == "completed", "candidate run is not completed")
    require(run.get("conclusion") == "success", "candidate run did not succeed")
    repository = run.get("repository")
    head_repository = run.get("head_repository")
    require(isinstance(repository, dict) and repository.get("full_name") == args.repository,
            "candidate repository mismatch")
    repository_id = positive_decimal(repository.get("id"), "repository id")
    require(isinstance(head_repository, dict)
            and positive_decimal(head_repository.get("id"), "head repository id") == repository_id,
            "candidate source repository mismatch")
    attempt = positive_decimal(run.get("run_attempt"), "run attempt")
    if args.expected_attempt is not None:
        require(attempt == args.expected_attempt, "candidate run attempt mismatch")

    name = f"release-candidate-{args.run_id}-{attempt}"
    artifacts = flatten_pages(artifacts_document, "artifacts", "artifact")
    exact_artifacts = [artifact for artifact in artifacts
                       if isinstance(artifact, dict) and artifact.get("name") == name]
    require(len(exact_artifacts) == 1, "candidate run must contain exactly one exact-name artifact")
    artifact = exact_artifacts[0]
    artifact_id = artifact["id"]
    origin = artifact.get("workflow_run")
    require(isinstance(origin, dict)
            and positive_decimal(origin.get("id"), "artifact run id") == args.run_id
            and positive_decimal(origin.get("repository_id"), "artifact repository id") == repository_id
            and positive_decimal(origin.get("head_repository_id"), "artifact source repository id") == repository_id
            and origin.get("head_branch") == run["head_branch"]
            and origin.get("head_sha") == args.source_sha, "candidate artifact origin mismatch")
    require(artifact.get("expired") is False, "candidate artifact is expired")
    require(positive_decimal(artifact.get("size_in_bytes"), "artifact size") > 0,
            "candidate artifact is empty")
    digest = artifact.get("digest")
    require(isinstance(digest, str) and DIGEST.fullmatch(digest) is not None,
            "candidate artifact digest is missing or malformed")
    jobs = flatten_pages(jobs_document, "jobs", "job")
    install = ("Verify and install exact candidate",)
    package = (
        "Bind dispatch to exact main candidate",
        "Verify pinned Apple corpus, citations and every declared locale",
        "Build release binary once",
        "Sign release binary",
        "Package release candidate",
        "Verify package and fixed outer inventory",
        "Upload immutable candidate",
    )
    required_jobs = {
        "candidate-package": ("macos-15-intel", package),
        "candidate-install-macos-15-intel": ("macos-15-intel", install),
        "candidate-install-macos-26": ("macos-26", install),
    }
    selected_jobs = [job for job in jobs if isinstance(job, dict) and job.get("name") in required_jobs]
    require(len(selected_jobs) == len(required_jobs) and
            {job.get("name") for job in selected_jobs} == required_jobs.keys(),
            "candidate run is missing or duplicates a required package/install job")
    for job in selected_jobs:
        require(positive_decimal(job.get("run_id"), "job run id") == args.run_id,
                f"candidate job run id mismatch: {job.get('name')}")
        require(job.get("head_sha") == args.source_sha,
                f"candidate job source SHA mismatch: {job.get('name')}")
        require(positive_decimal(job.get("run_attempt"), "job attempt") == attempt,
                f"candidate job attempt mismatch: {job.get('name')}")
        require(job.get("status") == "completed", f"candidate job is not completed: {job.get('name')}")
        require(job.get("conclusion") == "success", f"candidate job did not succeed: {job.get('name')}")
        # A successful job can still have skipped the verification step.
        runner, checks = required_jobs[job["name"]]
        require(job.get("labels") == [runner], f"candidate runner mismatch: {job['name']}")
        steps = job.get("steps")
        require(isinstance(steps, list) and all(isinstance(step, dict) for step in steps),
                f"candidate job has no valid steps: {job['name']}")
        # The runner numbers steps, including setup and cleanup. Allow gaps,
        # but the verified package must precede the upload of the candidate.
        previous = 0
        for check in checks:
            matches = [step for step in steps if step.get("name") == check]
            require(len(matches) == 1 and matches[0].get("status") == "completed"
                    and matches[0].get("conclusion") == "success",
                    f"candidate job requires one successful '{check}': {job['name']}")
            number = positive_decimal(matches[0].get("number"), f"step number for {check}")
            require(number > previous, f"candidate step out of order: {check}")
            previous = number
    print(json.dumps({
        "artifact_digest": digest,
        "artifact_id": artifact_id,
        "artifact_name": name,
        "run_attempt": attempt,
        "run_id": args.run_id,
        "source_sha": args.source_sha,
    }, sort_keys=True, separators=(",", ":")))


def parse_tag(text, version, peeled_sha):
    require(text.endswith("\n"), "tag message must end with a newline")
    lines = text.splitlines()
    require(lines and lines[0] == f"Release {version}", "tag release heading mismatch")
    fields = {
        "Native-qualified": SHA,
        "Candidate-run-id": None,
        "Candidate-run-attempt": None,
        "Candidate-artifact-id": None,
        "Candidate-artifact-digest": DIGEST,
        "Candidate-source": SHA,
        "Candidate-manifest-sha256": SHA256,
    }
    values = {}
    for line in lines[1:]:
        if not line:
            continue
        require(": " in line, f"malformed tag binding line: {line}")
        key, value = line.split(": ", 1)
        require(key in fields, f"unexpected tag binding: {key}")
        require(key not in values, f"duplicate tag binding: {key}")
        matcher = fields[key]
        if matcher is not None:
            require(matcher.fullmatch(value) is not None, f"malformed tag binding: {key}")
        values[key] = value
    require(set(values) == set(fields), "tag is missing one or more canonical bindings")
    run_id = canonical_decimal(values["Candidate-run-id"], "candidate run id")
    attempt = canonical_decimal(values["Candidate-run-attempt"], "candidate run attempt")
    artifact_id = canonical_decimal(values["Candidate-artifact-id"], "candidate artifact id")
    require(values["Native-qualified"] == peeled_sha, "native-qualified SHA is not tag target")
    require(values["Candidate-source"] == peeled_sha, "candidate source is not tag target")
    return {
        "artifact_digest": values["Candidate-artifact-digest"],
        "artifact_id": artifact_id,
        "manifest_sha256": values["Candidate-manifest-sha256"],
        "run_attempt": attempt,
        "run_id": run_id,
        "source_sha": peeled_sha,
        "version": version,
    }


def command_tag(args):
    require(args.object_type == "tag", "release tag must be annotated")
    require(SHA.fullmatch(args.peeled_sha or "") is not None, "peeled tag target is malformed")
    try:
        text = Path(args.message_file).read_text(encoding="utf-8")
    except (OSError, UnicodeError) as error:
        raise VerificationError(f"cannot read tag message: {error}") from error
    result = parse_tag(text, args.version, args.peeled_sha)
    expected = {
        "artifact_digest": args.expected_artifact_digest,
        "artifact_id": args.expected_artifact_id,
        "manifest_sha256": args.expected_manifest_sha256,
        "run_attempt": args.expected_run_attempt,
        "run_id": args.expected_run_id,
        "source_sha": args.expected_source_sha,
    }
    supplied = [value is not None for value in expected.values()]
    require(not any(supplied) or all(supplied),
            "expected tag binding arguments must be supplied together")
    if all(supplied):
        require(expected["run_id"] > 0 and expected["run_attempt"] > 0 and
                expected["artifact_id"] > 0, "expected tag ids must be positive")
        require(DIGEST.fullmatch(expected["artifact_digest"]) is not None,
                "expected artifact digest is malformed")
        require(SHA.fullmatch(expected["source_sha"]) is not None,
                "expected source SHA is malformed")
        require(SHA256.fullmatch(expected["manifest_sha256"]) is not None,
                "expected manifest digest is malformed")
        require(all(result[key] == value for key, value in expected.items()),
                "tag binding does not match the reverified candidate")
    print(json.dumps(result, sort_keys=True, separators=(",", ":")))


def snapshot(path, limit, *, executable=False):
    """Bind validation to the bytes read from this single regular file."""
    try:
        info = os.lstat(path)
        require(stat.S_ISREG(info.st_mode), f"{path.name} must be a regular file")
        require(info.st_size <= limit, f"{path.name} exceeds the package size limit")
        with path.open("rb") as stream:
            opened = os.fstat(stream.fileno())
            require(os.path.samestat(info, opened), f"replaced file: {path.name}")
            if executable:
                require(opened.st_mode & 0o111 and os.access(path, os.X_OK), "candidate executable is not executable")
            data = stream.read(info.st_size + 1)
            require(len(data) == info.st_size, f"size changed while reading {path.name}")
            return data
    except OSError as error:
        raise VerificationError(f"cannot read {path}: {error}") from error


def package_snapshot(root, names, *, require_executable=False):
    # The candidate ZIP verifier enforces these same limits before extraction.
    remaining = PACKAGE_LIMIT
    contents = {}
    for name in names:
        data = snapshot(root / name, min(remaining, MEMBER_LIMIT),
                        executable=require_executable and name == "LogicProMCP")
        contents[name] = data
        remaining -= len(data)
    return contents, {name: hashlib.sha256(data).hexdigest() for name, data in contents.items()}


def parse_manifest(path, expected_names):
    """The release pipeline also uses this parser for downloaded checksums."""
    return manifest_entries(snapshot(Path(path), MEMBER_LIMIT), expected_names)


def manifest_entries(raw, expected_names):
    lines = raw.split(b"\n")
    require(len(lines) == len(expected_names) + 1 and lines[-1] == b"",
            "wrong manifest inventory or missing final newline")
    entries = []
    for line in lines[:-1]:
        match = re.fullmatch(rb"([0-9a-f]{64})  ([A-Za-z0-9._-]+)", line)
        require(match is not None, "malformed manifest line")
        entries.append((match[2].decode("ascii"), match[1].decode("ascii")))
    names = [name for name, _ in entries]
    require(len(set(names)) == len(names), "manifest contains duplicate filenames")
    require(names == expected_names, "manifest filename inventory or order mismatch")
    return dict(entries)


def verify_archive(data, loose_binary):
    try:
        with tarfile.open(fileobj=io.BytesIO(data), mode="r:gz") as archive:
            members = archive.getmembers()
            names = [member.name for member in members]
            require(len(names) == len(set(names)), "archive contains duplicate members")
            require(names == ARCHIVE_MEMBERS, "archive member inventory or order mismatch")
            for member in members:
                pure = PurePosixPath(member.name)
                require(not pure.is_absolute() and ".." not in pure.parts,
                        f"unsafe archive member: {member.name}")
                require(member.isfile(), f"archive member is not a regular file: {member.name}")
            # The tar reader stops at the first zero block, before gzip checks
            # its trailer. Read the bounded end padding through compressed EOF.
            archive.fileobj.seek(archive.offset)
            padding_size = 0
            while chunk := archive.fileobj.read(64 * 1024):
                padding_size += len(chunk)
                require(archive.offset + padding_size <= PACKAGE_LIMIT and not chunk.strip(b"\0"),
                        "invalid release archive end padding")
            require(padding_size >= 2 * tarfile.BLOCKSIZE and padding_size % tarfile.BLOCKSIZE == 0,
                    "incomplete release archive end padding")
            executable = archive.getmember("LogicProMCP")
            require(executable.mode & stat.S_IXUSR, "archive executable is not executable by its owner")
            binary = archive.extractfile(executable)
            require(binary is not None, "archive has no LogicProMCP payload")
            require(binary.read(len(loose_binary) + 1) == loose_binary, "archive executable differs from candidate bytes")
            resources = {}
            for member in members[1:]:
                with archive.extractfile(member) as resource:
                    resources[member.name] = stream_sha256(resource)
            return resources
    except (OSError, EOFError, tarfile.TarError, zlib.error) as error:
        raise VerificationError(f"invalid release archive: {error}") from error


def verify_bundle(data, loose_binary, version, resources):
    """Verify the exact installation paths and launch configuration emitted by build_mcpb."""
    try:
        with zipfile.ZipFile(io.BytesIO(data)) as bundle:
            files = bundle.infolist()
            names = {item.filename for item in files}
            require(len(files) == len(names), "bundle contains duplicate members")
            require(all(item.orig_filename == item.filename and stat.S_ISREG(item.external_attr >> 16)
                        for item in files), "bundle must contain only regular files with exact names")
            require(all(item.file_size <= MEMBER_LIMIT for item in files)
                    and sum(item.file_size for item in files) <= PACKAGE_LIMIT,
                    "bundle exceeds the package size limit")
            manifest = json.loads(bundle.read("manifest.json").decode("utf-8"), object_pairs_hook=strict_object)
            require(isinstance(manifest, dict), "bundle manifest must be an object")
            require(manifest.get("manifest_version") == "0.3" and manifest.get("name") == "logic-pro-mcp",
                    "bundle manifest identity mismatch")
            require(manifest.get("version") == version.lstrip("v"), "bundle manifest version mismatch")
            expected = {"manifest.json", *("server/" + name for name in ARCHIVE_MEMBERS)}
            if "icon" in manifest:
                require(manifest["icon"] == "icon.png", "bundle icon path mismatch")
                expected.add("icon.png")
            require(names == expected, "bundle member inventory mismatch")
            entry = "server/LogicProMCP"
            config = {"command": "${__dirname}/" + entry, "args": [], "env": {}}
            require(manifest.get("server") == {"type": "binary", "entry_point": entry, "mcp_config": config},
                    "bundle launch configuration mismatch")
            info = bundle.getinfo(entry)
            require((info.external_attr >> 16) & 0o111 == 0o111, "bundle executable is not executable")
            require(info.file_size == len(loose_binary) and bundle.read(info) == loose_binary,
                    "bundle executable differs from candidate bytes")
            # Reading the central directory alone does not check a resource's CRC.
            for item in files:
                if item.filename not in ("manifest.json", entry):
                    with bundle.open(item) as resource:
                        digest = stream_sha256(resource)
                        if item.filename.startswith("server/"):
                            name = item.filename[len("server/"):]
                            require(digest == resources[name], f"bundle resource differs from archive: {name}")
    except (OSError, EOFError, KeyError, ValueError, RuntimeError, zipfile.BadZipFile, zlib.error) as error:
        raise VerificationError(f"invalid Claude Desktop bundle: {error}") from error


def verify_architectures(binary):
    """Check the two advertised Mach-O executable headers, without running the file."""
    # mach-o/fat.h stores the table in big endian. The two supported
    # mach_header_64 records are little endian, regardless of table order.
    require(len(binary) >= 8, "missing architecture table")
    magic, count = struct.unpack_from(">II", binary)
    require(magic in (0xcafebabe, 0xcafebabf) and count == 2, "expected two universal architectures")
    entry = struct.Struct(">5I" if magic == 0xcafebabe else ">IIQQII")
    table_end = 8 + count * entry.size
    require(table_end <= len(binary), "truncated architecture table")
    remaining = {(0x01000007, 3), (0x0100000c, 0)}  # x86_64 and arm64, generic subtypes
    spans = []
    for index in range(count):
        cpu, subtype, offset, size, align = entry.unpack_from(binary, 8 + index * entry.size)[:5]
        require((cpu, subtype) in remaining, "unexpected or duplicate architecture")
        remaining.remove((cpu, subtype))
        end = offset + size
        require(table_end <= offset and size >= 32 and end <= len(binary)
                and align < 32 and offset % (1 << align) == 0, "invalid architecture slice bounds")
        require(all(end <= start or offset >= stop for start, stop in spans), "overlapping architecture slices")
        spans.append((offset, end))
        signature, kind, variant, filetype, commands, length = struct.unpack_from("<6I", binary, offset)
        require(signature == 0xfeedfacf and (kind, variant) == (cpu, subtype) and filetype == 2,
                "architecture does not match a 64-bit executable header")
        require(commands > 0 and commands * 8 <= length <= size - 32, "invalid architecture load command bounds")
        # mach-o/loader.h: cmdsize includes the header and padding. In a
        # 64-bit slice each command occupies a multiple of eight bytes.
        cursor = offset + 32
        table_limit = cursor + length
        for _ in range(commands):
            require(cursor + 8 <= table_limit, "truncated architecture load command")
            command_size = struct.unpack_from("<I", binary, cursor + 4)[0]
            require(command_size >= 8 and command_size % 8 == 0 and cursor + command_size <= table_limit,
                    "invalid architecture load command size")
            cursor += command_size
        require(cursor == table_limit, "architecture load command table size mismatch")


def verify_payloads(files, digests, version, source_sha, *, legacy=False):
    try:
        metadata = json.loads(files["RELEASE-METADATA.json"].decode("utf-8"), object_pairs_hook=strict_object)
    except (UnicodeError, json.JSONDecodeError) as error:
        raise VerificationError(f"invalid release metadata: {error}") from error
    require(isinstance(metadata, dict), "release metadata must be an object")
    require(set(metadata) == {"version", "source_sha", "signing", "architectures"},
            "release metadata keys mismatch")
    require(metadata["version"] == version, "release metadata version mismatch")
    require(metadata["source_sha"] == source_sha, "release metadata source SHA mismatch")
    modes = {"unsigned"} if legacy else SIGNING_MODES
    require(isinstance(metadata["signing"], str) and metadata["signing"] in modes,
            "release metadata signing mode mismatch")
    architectures = metadata["architectures"]
    require(isinstance(architectures, list) and len(architectures) == 2 and
            all(isinstance(arch, str) for arch in architectures) and
            set(architectures) == {"arm64", "x86_64"}, "release architectures mismatch")
    inner = manifest_entries(files["SHA256SUMS.txt"], INNER_FILES[:-1] if legacy else INNER_FILES)
    for name, digest in inner.items():
        require(digests[name] == digest, f"inner manifest hash mismatch: {name}")
    loose_binary = files["LogicProMCP"]
    # Both archives and the bundle ship the same source files. Compare
    # uncompressed bytes independently of container metadata and compression.
    resources = verify_archive(files[INNER_FILES[0]], loose_binary)
    other = verify_archive(files[INNER_FILES[1]], loose_binary)
    for name, digest in resources.items():
        require(other[name] == digest, f"release archives disagree on resource: {name}")
    if not legacy:
        verify_bundle(files["LogicProMCP.mcpb"], loose_binary, version, resources)
    verify_architectures(loose_binary)


def command_public(args):
    """The pinned tag commits to the outer manifest, which is not a public asset."""
    require(SHA.fullmatch(args.tag_object), "expected a full annotated tag object ID")
    require(VERSION.fullmatch(args.version), "expected version is not strict SemVer")
    try:
        raw = snapshot(Path(args.tag_file), MEMBER_LIMIT)
        # The caller pins an independent Git object ID, including its type and byte length.
        oid = hashlib.sha1(f"tag {len(raw)}\0".encode() + raw).hexdigest()
        require(oid == args.tag_object, "annotated tag object ID mismatch")
        header, separator, message = raw.decode("utf-8").partition("\n\n")
    except (OSError, UnicodeError) as error:
        raise VerificationError(f"cannot read annotated tag: {error}") from error
    match = re.fullmatch(
        rf"object ([0-9a-f]{{40}})\ntype commit\ntag {re.escape(args.version)}\ntagger [^\r\n]+",
        header)
    require(separator and match, "annotated tag target or version mismatch")
    binding = parse_tag(message, args.version, match.group(1))

    root = Path(args.directory)
    require(root.is_dir() and not root.is_symlink(), "public download directory is invalid")
    names = {entry.name for entry in root.iterdir()}
    # Older releases predate the desktop bundle. Dropping it from a modern release
    # still changes the reconstructed manifest and cannot satisfy the pinned tag.
    legacy = "LogicProMCP.mcpb" not in names
    assets = [name for name in PUBLIC_ASSETS if not (legacy and name == "LogicProMCP.mcpb")]
    require(names == set(assets), "public download inventory mismatch")
    files, digests = package_snapshot(root, assets)
    manifest = "".join(f"{digests[name]}  {name}\n" for name in assets)
    require(hashlib.sha256(manifest.encode()).hexdigest() == binding["manifest_sha256"],
            "public downloads differ from the pinned tag manifest")
    verify_payloads(files, digests, args.version, binding["source_sha"], legacy=legacy)
    print(json.dumps({
        "tag_object": oid,
        "version": args.version,
        "source_sha": binding["source_sha"],
        "manifest_sha256": binding["manifest_sha256"],
        "executable_sha256": digests["LogicProMCP"],
        "assets": assets,
    }, sort_keys=True, separators=(",", ":")))


def command_package(args):
    root = Path(args.directory)
    require(root.is_dir() and not root.is_symlink(), "candidate package directory is invalid")
    actual_names = sorted(entry.name for entry in root.iterdir())
    require(actual_names == sorted(PACKAGE_FILES), "candidate package outer inventory mismatch")
    require(VERSION.fullmatch(args.version or "") is not None, "expected version is not strict SemVer")
    require(SHA.fullmatch(args.source_sha or "") is not None, "expected source SHA is malformed")
    files, digests = package_snapshot(root, PACKAGE_FILES, require_executable=True)
    outer = manifest_entries(files["release-artifacts.sha256"], PUBLIC_ASSETS)
    for name, digest in outer.items():
        require(digests[name] == digest, f"outer manifest hash mismatch: {name}")
    manifest_digest = digests["release-artifacts.sha256"]
    if args.expected_manifest_sha:
        require(SHA256.fullmatch(args.expected_manifest_sha) is not None,
                "expected manifest digest is malformed")
        require(manifest_digest == args.expected_manifest_sha, "outer manifest digest mismatch")
    verify_payloads(files, digests, args.version, args.source_sha)
    print(json.dumps({
        "manifest_sha256": manifest_digest,
        "source_sha": args.source_sha,
        "version": args.version,
    }, sort_keys=True, separators=(",", ":")))


def command_assets(args):
    expected = Path(args.expected_directory)
    actual = Path(args.actual_directory)
    require(expected.is_dir() and not expected.is_symlink(), "expected assets directory is invalid")
    require(sorted(entry.name for entry in expected.iterdir()) == sorted(PUBLIC_ASSETS),
            "expected assets inventory mismatch")
    for name in PUBLIC_ASSETS:
        regular_file(expected / name, f"expected asset {name}")
    require(actual.is_dir() and not actual.is_symlink(), "actual assets directory is invalid")
    actual_names = sorted(entry.name for entry in actual.iterdir())
    if args.allow_missing_actual:
        require(set(actual_names).issubset(PUBLIC_ASSETS), "actual assets inventory mismatch")
    else:
        require(actual_names == sorted(PUBLIC_ASSETS), "actual assets inventory mismatch")
    for name in actual_names:
        regular_file(actual / name, f"actual asset {name}")
        require(sha256(expected / name) == sha256(actual / name),
                f"published asset differs from candidate: {name}")
    print(json.dumps({"assets": actual_names}, separators=(",", ":")))


def command_extract(args):
    archive_path = Path(args.zip)
    destination = Path(args.directory)
    require(DIGEST.fullmatch(args.expected_digest or "") is not None,
            "expected artifact digest is malformed")
    data = snapshot(archive_path, PACKAGE_LIMIT)
    require("sha256:" + hashlib.sha256(data).hexdigest() == args.expected_digest,
            "downloaded artifact ZIP digest mismatch")
    require(not destination.exists(), "artifact extraction destination already exists")
    try:
        with zipfile.ZipFile(io.BytesIO(data)) as archive:
            entries = archive.infolist()
            names = [entry.filename for entry in entries]
            require(len(names) == len(set(names)), "artifact ZIP contains duplicate members")
            require(sorted(names) == sorted(PACKAGE_FILES), "artifact ZIP inventory mismatch")
            total_size = 0
            for entry in entries:
                pure = PurePosixPath(entry.filename)
                require(not pure.is_absolute() and ".." not in pure.parts and len(pure.parts) == 1,
                        f"unsafe artifact ZIP member: {entry.filename}")
                unix_mode = entry.external_attr >> 16
                require(not stat.S_ISLNK(unix_mode), f"artifact ZIP member is a link: {entry.filename}")
                require(not entry.is_dir(), f"artifact ZIP member is not a file: {entry.filename}")
                total_size += entry.file_size
                require(entry.file_size <= MEMBER_LIMIT,
                        f"artifact ZIP member is unreasonably large: {entry.filename}")
            require(total_size <= PACKAGE_LIMIT, "artifact ZIP expands beyond the size limit")
            destination.mkdir(mode=0o700, parents=True)
            for entry in entries:
                target = destination / entry.filename
                with archive.open(entry) as source, target.open("xb") as output:
                    while True:
                        block = source.read(1024 * 1024)
                        if not block:
                            break
                        output.write(block)
    except (OSError, RuntimeError, zipfile.BadZipFile, zlib.error) as error:
        raise VerificationError(f"invalid artifact ZIP: {error}") from error
    print(json.dumps({"files": PACKAGE_FILES}, separators=(",", ":")))


def parser():
    root = argparse.ArgumentParser()
    commands = root.add_subparsers(dest="command", required=True)
    run = commands.add_parser("run")
    run.add_argument("--workflow-json", required=True)
    run.add_argument("--run-json", required=True)
    run.add_argument("--artifacts-json", required=True)
    run.add_argument("--jobs-json", required=True)
    run.add_argument("--repository", required=True)
    run.add_argument("--source-sha", required=True, type=lambda value: value if SHA.fullmatch(value) else root.error("invalid source SHA"))
    run.add_argument("--run-id", required=True, type=int)
    run.add_argument("--expected-attempt", type=int)
    run.set_defaults(handler=command_run)
    tag = commands.add_parser("tag")
    tag.add_argument("--message-file", required=True)
    tag.add_argument("--version", required=True, type=lambda value: value if VERSION.fullmatch(value) else root.error("invalid version"))
    tag.add_argument("--object-type", required=True)
    tag.add_argument("--peeled-sha", required=True)
    tag.add_argument("--expected-run-id", type=int)
    tag.add_argument("--expected-run-attempt", type=int)
    tag.add_argument("--expected-artifact-id", type=int)
    tag.add_argument("--expected-artifact-digest")
    tag.add_argument("--expected-source-sha")
    tag.add_argument("--expected-manifest-sha256")
    tag.set_defaults(handler=command_tag)
    package = commands.add_parser("package")
    package.add_argument("--directory", required=True)
    package.add_argument("--version", required=True)
    package.add_argument("--source-sha", required=True)
    package.add_argument("--expected-manifest-sha")
    package.set_defaults(handler=command_package)
    public = commands.add_parser(
        "public", help="verify downloaded bytes against an independently trusted annotated tag",
        description="Check release file integrity only. This does not verify a native test run or a signature.")
    public.add_argument("--directory", required=True, help="directory containing only the downloaded assets")
    public.add_argument("--version", required=True)
    public.add_argument("--tag-object", required=True, help="independently pinned Git tag object ID")
    public.add_argument("--tag-file", required=True, help="raw output of git --no-replace-objects cat-file tag <ID>")
    public.set_defaults(handler=command_public)
    assets = commands.add_parser("assets")
    assets.add_argument("--expected-directory", required=True)
    assets.add_argument("--actual-directory", required=True)
    assets.add_argument("--allow-missing-actual", action="store_true")
    assets.set_defaults(handler=command_assets)
    extract = commands.add_parser("extract")
    extract.add_argument("--zip", required=True)
    extract.add_argument("--directory", required=True)
    extract.add_argument("--expected-digest", required=True)
    extract.set_defaults(handler=command_extract)
    return root


def main():
    try:
        args = parser().parse_args()
        require(args.command != "run" or args.run_id > 0, "run id must be positive")
        require(args.command != "run" or args.expected_attempt is None or args.expected_attempt > 0,
                "expected attempt must be positive")
        args.handler(args)
    except (OSError, VerificationError) as error:
        print(f"release candidate verification failed: {error}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
