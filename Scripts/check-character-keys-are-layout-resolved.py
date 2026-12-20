#!/usr/bin/env python3
"""Refuse a character key code posted without the current keyboard layout (#1939).

A virtual key code names a key position. `kVK_ANSI_M` types `m` on a U.S. layout and `,` on French
AZERTY, where the track mute fallback opened Go to Position; the ANSI digit keys typed `ç` and `è`
into the tempo field. `LayoutKeyResolver` is the one place a character key becomes a key code and
the one place a keyboard event is built, so outside
`Sources/LogicProMCP/Channels/LayoutKeyResolver.swift`:

- no `kVK_ANSI_` letter, digit or punctuation constant (keypad constants are layout-independent);
- no `CGEvent(keyboardEventSource:` construction.

Comments are skipped. Exit 0 when clean, 1 with the offending sites otherwise.
"""
import re
import sys
from pathlib import Path

RESOLVER = "Sources/LogicProMCP/Channels/LayoutKeyResolver.swift"
ANSI = re.compile(r"\bkVK_ANSI_(?!Keypad)[A-Za-z0-9]+\b")
EVENT = re.compile(r"CGEvent\(\s*keyboardEventSource\s*:")


def code_of(line: str) -> str:
    """The line without its `//` comment."""
    stripped = line.lstrip()
    if stripped.startswith(("//", "*", "/*")):
        return ""
    return line.split("//", 1)[0]


def violations(root: Path) -> list[str]:
    found = []
    for path in sorted((root / "Sources").rglob("*.swift")):
        rel = path.relative_to(root).as_posix()
        if rel == RESOLVER:
            continue
        for number, line in enumerate(path.read_text(encoding="utf-8").splitlines(), 1):
            code = code_of(line)
            for pattern, why in ((ANSI, "character key constant"), (EVENT, "keyboard event built")):
                if pattern.search(code):
                    found.append(f"{rel}:{number}: {why} outside LayoutKeyResolver: {line.strip()}")
    return found


def main() -> int:
    root = Path(sys.argv[1]) if len(sys.argv) > 1 else Path(__file__).resolve().parent.parent
    found = violations(root)
    for item in found:
        print(item)
    if found:
        print(f"{len(found)} site(s) post a character key without the current keyboard layout; "
              f"route them through {RESOLVER}.")
        return 1
    print("character keys: every keyboard event goes through LayoutKeyResolver")
    return 0


if __name__ == "__main__":
    sys.exit(main())
