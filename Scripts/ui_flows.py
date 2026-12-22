"""docs/ui-flows.json: how the Python pipeline finds the Logic controls it drives (#1921 seed)."""
import json
from functools import lru_cache
from pathlib import Path


@lru_cache(maxsize=None)
def flows():
    return json.loads((Path(__file__).resolve().parent.parent / "docs" / "ui-flows.json").read_text())["controls"]


def find(control):
    return flows()[control]["find"]


def menu(control):
    return tuple(find(control)["menu"])
