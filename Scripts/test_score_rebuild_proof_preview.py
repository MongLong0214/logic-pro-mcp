import hashlib
import tempfile
import unittest
from pathlib import Path
from types import SimpleNamespace

from Scripts.score_rebuild import proof


class PackageProofPreview(unittest.TestCase):
    """The original-package proof ignores only Logic's save preview, which Save As moves to the new package."""

    def build(self, root):
        pkg = Path(root).resolve() / "Song.logicx"
        alt = pkg / "Alternatives" / "000"
        alt.mkdir(parents=True)
        (alt / "ProjectData").write_bytes(b"project")
        (alt / "MetaData.plist").write_bytes(b"meta")
        (alt / "PreviewMovie.mp4").write_bytes(b"\x00\x00\x00\x18ftypmp42preview")
        sample = pkg / "Media" / "Samples" / "Bass" / "Bass Key 040 Vel 127 Take 01.wav"
        sample.parent.mkdir(parents=True)
        sample.write_bytes(b"RIFF\x00\x00\x00\x00WAVEdata")
        score = SimpleNamespace(lines=[SimpleNamespace(region="bass", name="Bass")])
        hashes = {"bass": {sample.name: hashlib.sha256(sample.read_bytes()).hexdigest()}}
        return pkg, score, hashes

    def test_vanished_preview_is_the_same_project(self):
        with tempfile.TemporaryDirectory() as d:
            pkg, score, hashes = self.build(d)
            before = proof.package(pkg, score, hashes)
            (pkg / "Alternatives" / "000" / "PreviewMovie.mp4").unlink()
            self.assertEqual(proof.package(pkg, score, hashes), before)

    def test_changed_project_data_is_refused(self):
        with tempfile.TemporaryDirectory() as d:
            pkg, score, hashes = self.build(d)
            before = proof.package(pkg, score, hashes)
            (pkg / "Alternatives" / "000" / "ProjectData").write_bytes(b"project, edited")
            self.assertNotEqual(proof.package(pkg, score, hashes), before)

    def test_other_changed_file_is_refused(self):
        with tempfile.TemporaryDirectory() as d:
            pkg, score, hashes = self.build(d)
            before = proof.package(pkg, score, hashes)
            (pkg / "Alternatives" / "000" / "MetaData.plist").write_bytes(b"meta, edited")
            self.assertNotEqual(proof.package(pkg, score, hashes), before)
            (pkg / "Alternatives" / "000" / "MetaData.plist").write_bytes(b"meta")
            (pkg / "Alternatives" / "000" / "Extra.plist").write_bytes(b"new")
            self.assertNotEqual(proof.package(pkg, score, hashes), before)


if __name__ == "__main__":
    unittest.main()
