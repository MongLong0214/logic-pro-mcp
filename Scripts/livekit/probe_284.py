#!/usr/bin/env python3
"""Replay the same package acceptance used before publication, once per observed locale."""
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

from probe_1586 import measure as toggle, run

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import qualification_summary as q


def measure(it, passed):
    package = Path(it.binary).parent
    version, commit = os.environ["LPM_RELEASE_VERSION"], os.environ["LPM_SOURCE_COMMIT"]
    path = Path(os.environ["LPM_SUMMARY"])
    digest = os.environ["LPM_SUMMARY_SHA256"]
    data = path.read_bytes()
    accepted = q.pack(data, digest)
    summary = json.loads(data, object_pairs_hook=q.unique)
    loc = it.locale()
    q.require(loc in q.LOCALES and q.logic_version() == summary["logic_version"], f"unexpected host {loc}")
    with tempfile.TemporaryDirectory(dir=it.out) as tmp:
        staged = Path(tmp) / "candidate"
        staged.mkdir()
        verifier = __import__("release-verify-candidate")
        for name in verifier.PACKAGE_FILES:
            shutil.copy2(package / name, staged / name)
        cmd = [sys.executable, verifier.__file__, "package", "--directory", staged, "--version", version,
               "--source-sha", commit, "--expected-manifest-sha", q.sha256(package / "release-artifacts.sha256"),
               "--accepted-summary-sha", digest]

        def verify(value, expected):
            result = subprocess.run(cmd, env=dict(os.environ, NATIVE_SUMMARY=value),
                                    text=True, capture_output=True, timeout=35)
            if result.returncode != expected or "Traceback" in result.stderr:
                raise RuntimeError(f"package returned {result.returncode}: {result.stderr}")

        verify(accepted, 0)
        verify("", 1)
        cmd[-1] = "0"*64
        verify(accepted, 1)
        cmd[-1] = digest
        (staged / q.ARCHIVES[0]).write_bytes(b"substitution")
        verify(accepted, 1)
        passed.add("same-candidate-matrix")
        passed.add("reject-substitution")
    root = Path(os.environ.get("LPM_NATIVE_AXES", q.ROOT / ".build/qualification-summary" / commit / q.sha256(it.binary)))
    for locale, key in summary["accepted_manifests"].items():
        directory = root / key
        observed = q.build(it.binary, commit, q.logic_version(), directory)
        axis = q.native_axis(directory, observed, version, summary["artifacts"])
        q.require(q.axis_digest(axis) == key and axis["locale"] == locale, "private evidence differs")
        passed.add("atlas-" + locale)
    it.note(locale=loc, source=commit, version=version, candidate=q.sha256(it.binary))
    toggle(it, passed)


if __name__ == "__main__":
    raise SystemExit(run(["same-candidate-matrix", "reject-substitution", "atlas-en-US", "atlas-ko-KR",
                          "fresh-tracks", "tracks.mute", "restore", "following-read"], measure))
