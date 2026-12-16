"""Run the colour recheck with synthetic sweep output and no host access."""
import os
from pathlib import Path
import subprocess
import tempfile
import unittest


SCRIPT = Path(__file__).with_name("reverify-colour-has-no-observable.sh")


class ColourRecheck(unittest.TestCase):
    def run_sweep(self, **changes):
        counts = {"elements visited": 1304, "project track headers": 19,
                  "child lists unreadable": 0,
                  "subtrees truncated": 0, "attribute reads failed": 0, "values mentioning colour": 0,
                  "additional colour candidates": 0, "collection colour candidates": 0,
                  "palette window labels": 0, "attributes of CGColor type": 0}
        counts.update(changes)
        report = "".join(f"{key} {value}\n" for key, value in counts.items() if value is not None)
        with tempfile.TemporaryDirectory() as directory:
            compiler = Path(directory) / "swiftc"
            compiler.write_text("""#!/bin/bash
set -eu
while [ "$1" != -o ]; do shift; done
cat > "$2" <<'EOF'
#!/bin/bash
echo "$REPORT"
EOF
chmod +x "$2"
""")
            compiler.chmod(0o755)
            return subprocess.run(["bash", str(SCRIPT)], capture_output=True, text=True,
                                  env=dict(os.environ, PATH=directory + os.pathsep + os.environ["PATH"],
                                           REPORT=report))

    def test_recorded_closed_and_open_palette(self):
        for hits in (0, 2):
            result = self.run_sweep(**{"values mentioning colour": hits, "palette window labels": hits})
            self.assertEqual(result.returncode, 0, result.stdout)
            self.assertIn("REVERIFY PASS", result.stdout)

    def test_incomplete_or_unexplained_sweep_cannot_confirm_absence(self):
        for changes in ({"project track headers": 0}, {"project track headers": "00"},
                        {"project track headers": None},
                        {"child lists unreadable": 1}, {"attribute reads failed": 1},
                        {"additional colour candidates": 1}, {"additional colour candidates": None},
                        {"subtrees truncated": 1}, {"subtrees truncated": None},
                        {"values mentioning colour": 1},
                        {"values mentioning colour": 3, "palette window labels": 2},
                        {"child lists unreadable": None}, {"values mentioning colour": None},
                        {"values mentioning colour": 4, "palette window labels": 4},
                        {"elements visited": "1304\nelements visited 1304"},
                        {"elements visited": "unknown"}, {"elements visited": 12}):
            with self.subTest(changes=changes):
                result = self.run_sweep(**changes)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn("REVERIFY INCONCLUSIVE", result.stdout)

    def test_palette_exemption_does_not_cover_nested_colour_values(self):
        for count in (None, 1):
            with self.subTest(count=count):
                result = self.run_sweep(**{"palette window labels": 2, "values mentioning colour": 2,
                                          "collection colour candidates": count})
                self.assertNotEqual(result.returncode, 0)
                self.assertIn("REVERIFY INCONCLUSIVE", result.stdout)

    def test_colour_type_still_disproves_absence(self):
        result = self.run_sweep(**{"attributes of CGColor type": 1})
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("REVERIFY FAIL", result.stdout)


if __name__ == "__main__":
    unittest.main()
