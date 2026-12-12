"""The contract checker must inspect imports using their package identity."""
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest


class PackageImports(unittest.TestCase):
    def test_relative_import_binds_the_local_package_module(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp) / "Scripts"
            package = root / "demo"
            package.mkdir(parents=True)
            checker = root / "check-python-contracts.py"
            shutil.copyfile(Path(__file__).with_name(checker.name), checker)
            (root / "__init__.py").touch()
            (package / "__init__.py").touch()
            (package / "model.py").write_text("RATE = 44100\n")
            (package / "generate.py").write_text("from .model import RATE\ndef tone(): return RATE\n")
            consumer = package / "preview.py"
            consumer.write_text("from .generate import tone\n")

            def run():
                return subprocess.run([sys.executable, "-B", str(checker)], cwd=tmp,
                                      capture_output=True, text=True, timeout=30)

            good = run()
            self.assertEqual(good.returncode, 0, good.stdout + good.stderr)
            consumer.write_text("from .generate import missing\n")
            bad = run()
            self.assertNotEqual(bad.returncode, 0)
            self.assertIn("missing", bad.stdout)
            self.assertIn("no such name", bad.stdout)

    def test_same_named_script_cannot_mask_namespace_for_later_consumers(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp) / "Scripts"
            package = root / "checks"
            package.mkdir(parents=True)
            checker = root / "check-python-contracts.py"
            shutil.copyfile(Path(__file__).with_name(checker.name), checker)
            (package / "checks.py").write_text("def verify(): return True\n")
            (package / "runner.py").write_text("def run(): return True\n")
            (root / "a.py").write_text("import checks\nchecks.verify()\n")
            (root / "b.py").write_text("import consumer\nconsumer.run()\n")
            (root / "consumer.py").write_text("from checks.runner import run\n")
            result = subprocess.run([sys.executable, "-B", str(checker)], cwd=tmp,
                                    capture_output=True, text=True, timeout=30)
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)


if __name__ == "__main__":
    unittest.main()
