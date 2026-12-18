"""A class must not define the same method twice: the later definition silently replaces the first.

2026-12-18: a second `press(self, w, e)` shadowed `press(self, e, w=None)` in the Logic UI driver and
reversed every caller's arguments; four live song runs failed before it was found.
"""
import ast
from pathlib import Path
import unittest

ROOT = Path(__file__).resolve().parent


class TestNoDuplicateMethods(unittest.TestCase):
    def test_pipeline_classes_define_each_method_once(self):
        found = []
        for package in ("score_rebuild", "song_rebuild"):
            for path in sorted((ROOT / package).rglob("*.py")):
                tree = ast.parse(path.read_text(encoding="utf-8"), str(path))
                for node in ast.walk(tree):
                    if isinstance(node, ast.ClassDef):
                        seen = {}
                        for item in node.body:
                            if isinstance(item, (ast.FunctionDef, ast.AsyncFunctionDef)):
                                if item.name in seen and not any(
                                    isinstance(d, ast.Attribute) and d.attr in ("setter", "deleter")
                                    for d in item.decorator_list
                                ):
                                    found.append(f"{path.relative_to(ROOT)}:{item.lineno} {node.name}.{item.name} "
                                                 f"(first at line {seen[item.name]})")
                                seen.setdefault(item.name, item.lineno)
        self.assertEqual(found, [])


if __name__ == "__main__":
    unittest.main()
