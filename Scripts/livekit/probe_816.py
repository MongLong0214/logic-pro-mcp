#!/usr/bin/env python3
"""Use LPM_RELEASE_VERSION, LPM_TAG_OBJECT with the independently obtained annotated tag object ID."""
import hashlib
import importlib
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile

from probe_1586 import run

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
verifier = importlib.import_module("release-verify-candidate")


def measure(it, passed):
    version, oid = os.environ["LPM_RELEASE_VERSION"], os.environ["LPM_TAG_OBJECT"]
    if not verifier.VERSION.fullmatch(version) or not verifier.SHA.fullmatch(oid):
        raise ValueError("expected release version and independently pinned annotated tag object")
    # Never execute the retrieved files or the candidate under comparison.
    names = it.read_tracks()
    if not names or not all(names):
        raise RuntimeError("unreadable AX fixture")
    tag = it.out / "tag"
    tag.write_bytes(subprocess.check_output(["git", "--no-replace-objects", "cat-file", "tag", oid], timeout=15))
    urls = {}
    with tempfile.TemporaryDirectory(dir=it.out) as tmp:
        for name in [*verifier.PUBLIC_ASSETS, verifier.SUMMARY]:
            url = f"https://github.com/MongLong0214/logic-pro-mcp/releases/download/{version}/{name}"
            urls[name] = url
            subprocess.run(["curl", "-q", "-fsSL", "--proto", "=https", "--max-time", "48",
                            "-o", Path(tmp) / name, url], check=True, timeout=50)
        passed.add("anonymous-download")
        digest = hashlib.sha256(Path(it.binary).read_bytes()).hexdigest()
        if digest != verifier.sha256(Path(tmp) / "LogicProMCP") or it.read_tracks() != names:
            raise RuntimeError("public executable or AX fixture changed")
        passed.add("same-candidate")
        result = subprocess.run([sys.executable, verifier.__file__, "public", "--version", version,
                                 "--directory", tmp, "--tag-file", tag, "--tag-object", oid],
                                text=True, capture_output=True, timeout=45)
        if result.returncode:
            raise RuntimeError(result.stderr)
        receipt = json.loads(result.stdout)
        if not receipt.get("accepted_manifests") or receipt["executable_sha256"] != digest:
            raise RuntimeError("no native public proof for this candidate")
        (it.out / "receipt.json").write_text(json.dumps(dict(receipt, urls=urls), indent=2))
        command = result.args
        def reject(label):
            bad = subprocess.run(command, text=True, capture_output=True, timeout=20)
            if bad.returncode != 1 or "Traceback" in bad.stderr:
                raise RuntimeError(f"{label} returned {bad.returncode}: {bad.stderr}")
        proof = Path(tmp) / verifier.SUMMARY
        original = proof.read_bytes()
        proof.unlink()
        reject("missing summary")
        proof.write_bytes(original + b" ")
        reject("tampered summary")
        proof.write_bytes(original)
        archive = Path(tmp) / verifier.PUBLIC_ASSETS[1]
        saved = it.out / "original-archive"
        archive.rename(saved)
        archive.write_bytes(b"substitution")
        try:
            reject("substituted artifact")
        finally:
            saved.replace(archive)
        passed.add("reject-substitution")
        # Re-pin a controlled invalid-provenance copy so the semantic check must reject it.
        payload = json.loads(original)
        payload["projections"]["ko-KR"]["source_commit"] = "0"*40
        proof.write_text(json.dumps(payload))
        raw = tag.read_bytes().replace(hashlib.sha256(original).hexdigest().encode(),
                                       verifier.sha256(proof).encode())
        altered_tag = it.out / "invalid-tag"
        altered_tag.write_bytes(raw)
        command[-3] = altered_tag
        command[-1] = hashlib.sha1(f"tag {len(raw)}\0".encode() + raw).hexdigest()
        reject("invalid provenance")
        passed.add("native-public-evidence")


if __name__ == "__main__":
    raise SystemExit(run(["anonymous-download", "same-candidate", "reject-substitution", "native-public-evidence"], measure))
