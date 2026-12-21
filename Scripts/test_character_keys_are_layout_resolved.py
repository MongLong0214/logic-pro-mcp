#!/usr/bin/env python3
"""Prove `Scripts/check-character-keys-are-layout-resolved.py` passes this tree and fails the
pre-#1939 shapes: a raw ANSI digit constant and a keyboard event built outside the resolver."""
import subprocess
import sys
import tempfile
from pathlib import Path

GUARD = Path(__file__).resolve().parent / "check-character-keys-are-layout-resolved.py"
ROOT = GUARD.parent.parent


def run(root: Path) -> subprocess.CompletedProcess:
    return subprocess.run([sys.executable, str(GUARD), str(root)], capture_output=True, text=True)


def tree(files: dict[str, str]) -> Path:
    root = Path(tempfile.mkdtemp())
    for rel, text in files.items():
        (root / rel).parent.mkdir(parents=True, exist_ok=True)
        (root / rel).write_text(text, encoding="utf-8")
    return root


def main() -> None:
    assert run(ROOT).returncode == 0, run(ROOT).stdout

    old_tempo = tree({"Sources/LogicProMCP/Accessibility/AXMouseHelper.swift":
                      "let nine = CGKeyCode(kVK" + "_ANSI_9)\n"})
    result = run(old_tempo)
    assert result.returncode == 1 and "AXMouseHelper.swift:1" in result.stdout, result.stdout

    old_mute = tree({"Sources/LogicProMCP/Channels/Tracks.swift":
                     "let e = CGEvent(keyboard" + "EventSource: s, virtualKey: 46, keyDown: true)\n"})
    result = run(old_mute)
    assert result.returncode == 1 and "Tracks.swift:1" in result.stdout, result.stdout

    allowed = tree({
        "Sources/LogicProMCP/Channels/LayoutKeyResolver.swift": "let m = kVK" + "_ANSI_M\n",
        "Sources/LogicProMCP/Other.swift": "// kVK" + "_ANSI_M in a comment\nlet k = kVK_ANSI_Keypad0\n",
    })
    assert run(allowed).returncode == 0, run(allowed).stdout
    print("check-character-keys-are-layout-resolved: passes this tree, fails the old shapes")


if __name__ == "__main__":
    main()
