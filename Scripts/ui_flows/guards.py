"""Checks that keep code and registry from drifting apart. Each returns a list of findings."""
from __future__ import annotations

import ast
import re
from pathlib import Path

from .registry import REPO, Registry, normalize

CHANNELS = REPO / "Sources" / "LogicProMCP" / "Channels"
PIPELINE = REPO / "Scripts" / "score_rebuild"

_CJK = re.compile(r"[가-힣぀-ヿ一-鿿]")
_AX_NAME = re.compile(r"AX[A-Z][A-Za-z]+")
#: C function names of the AX API, spelled as strings by ctypes callers.
_AX_FUNCTION = re.compile(r"AXUIElement|AXValue(Create|GetValue)|AXIsProcessTrusted")
_SWIFT_LITERAL = re.compile(r'"((?:[^"\\\n]|\\.)*)"')
#: Pipeline helper -> (which positional argument is an AX name without its prefix, vocabulary list).
_HELPER_ARGUMENT = {"find": (1, "roles"), "get": (1, "roles"), "v": (1, "attributes"),
                    "el": (1, "attributes"), "kids": (1, "attributes")}
_DRIVES_UI = re.compile(r"\.(press|click|menu|popup)\(")


def _vocabulary(registry: Registry) -> dict[str, set[str]]:
    return {name: set(values) for name, values in registry.doc["ax_vocabulary"].items()}


def _judge(registry: Registry, text: str, where: str, known: set[str], vocabulary: dict) -> list[str]:
    if _CJK.search(text):
        return [] if normalize(text) in known else [f"{where}: label {text!r} is in neither ui-labels.json nor the registry"]
    if _AX_NAME.fullmatch(text) and not _AX_FUNCTION.match(text):
        if not any(text in names for names in vocabulary.values()):
            return [f"{where}: AX name {text!r} is not in the registry's ax_vocabulary"]
    return []


def pipeline_ui_files(directory: Path = PIPELINE) -> list[Path]:
    """The pipeline modules that drive Logic: the ones that press, click or open menus."""
    return [p for p in sorted(directory.glob("*.py")) if _DRIVES_UI.search(p.read_text(encoding="utf-8"))]


def python_literals(registry: Registry, files: list[Path]) -> list[str]:
    known, vocabulary = registry.known_label_texts(), _vocabulary(registry)
    findings = []
    for path in files:
        tree = ast.parse(path.read_text(encoding="utf-8"))
        docstrings = {id(node.body[0].value) for node in ast.walk(tree)
                      if isinstance(node, (ast.Module, ast.ClassDef, ast.FunctionDef))
                      and node.body and isinstance(node.body[0], ast.Expr)
                      and isinstance(node.body[0].value, ast.Constant)}
        for node in ast.walk(tree):
            if isinstance(node, ast.Constant) and isinstance(node.value, str) and id(node) not in docstrings:
                findings += _judge(registry, node.value, f"{path.name}:{node.lineno}", known, vocabulary)
            if isinstance(node, ast.Call) and isinstance(node.func, ast.Attribute) \
                    and node.func.attr in _HELPER_ARGUMENT:
                position, group = _HELPER_ARGUMENT[node.func.attr]
                if len(node.args) > position and isinstance(node.args[position], ast.Constant) \
                        and isinstance(node.args[position].value, str) \
                        and re.fullmatch(r"[A-Z][A-Za-z]+", node.args[position].value):
                    name = "AX" + node.args[position].value
                    if name not in vocabulary[group]:
                        findings.append(f"{path.name}:{node.lineno}: {name} is not in ax_vocabulary.{group}")
    return findings


def swift_literals(registry: Registry, files: list[Path]) -> list[str]:
    known, vocabulary = registry.known_label_texts(), _vocabulary(registry)
    findings = []
    for path in files:
        for number, line in enumerate(path.read_text(encoding="utf-8").splitlines(), 1):
            if line.lstrip().startswith("//"):
                continue
            for text in _SWIFT_LITERAL.findall(line.split(" // ")[0]):
                findings += _judge(registry, text, f"{path.name}:{number}", known, vocabulary)
    return findings


def duplicate_methods(files: list[Path]) -> list[str]:
    """Two defs of one name in one scope: the second silently replaces the first."""
    findings = []
    for path in files:
        tree = ast.parse(path.read_text(encoding="utf-8"))
        for scope in [tree, *[n for n in ast.walk(tree) if isinstance(n, ast.ClassDef)]]:
            seen: dict[str, int] = {}
            for node in scope.body:
                if isinstance(node, (ast.FunctionDef, ast.AsyncFunctionDef)) and not node.decorator_list:
                    if node.name in seen:
                        owner = getattr(scope, "name", "module")
                        findings.append(f"{path.name}:{node.lineno}: {owner}.{node.name} already defined "
                                        f"on line {seen[node.name]}")
                    seen[node.name] = node.lineno
    return findings
