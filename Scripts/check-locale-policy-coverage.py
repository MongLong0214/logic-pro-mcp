#!/usr/bin/env python3
"""Fails when `AXLocalePolicy.allLabelSets` does not list every `LabelSet` declared beside it.

WHY THIS EXISTS
---------------
`allLabelSets` answers "does the product recognise this string at all", and `AXSnapshot` uses it as
an ALLOWLIST: a value that is not a recognised label is recorded as a shape (`len:13 latin+space`)
rather than verbatim, so a track name, a plugin name or a project filename cannot reach a fixture.

That makes the list a second copy of the declarations, and a second copy drifts. This is the thing
that fails when it does.

WHICH DIRECTION MATTERS
-----------------------
An omission OVER-redacts — a label the product knows is written as a shape. That is safe, and it is
why a hand-maintained list is tolerable here at all. It is still wrong: the fixture then cannot be
matched against the selector that uses that label, which is what fixtures are for.

An entry naming a set that no longer exists does not compile, so it needs no check.

Exit: 0 = every declaration is listed · 1 = something is missing
"""
import json
from pathlib import Path
import os
import re
import sys
import unicodedata

REPO = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
SOURCE = os.path.join(REPO, "Sources", "LogicProMCP", "Accessibility", "AXLocalePolicy.swift")


# A title shared by two commands cannot select a control on its own.
# Korean menu inventory, including homonyms whose English meanings differ.
_AMBIGUOUS = {
    "controlSurfaceSettingsMenuItem",
    "controlSurfaceSetupMenuItem",
    "deleteTrackMenuItem",
    "goToMenuItem",
    "mixerScrollToOutputsMenuItem",
    "moveMenuItem",
    "navigateMenuBar",
    "noInputMenuLabel",
    "pluginWindowControlsViewMenuItem",
    "pluginWindowEditorViewMenuItem",
    "sliderPanHint",
    "sliderVolumeHint",
    "sortTracksByCreationDateMenuItem",
    "sortTracksByInstrumentNameMenuItem",
    "sortTracksByMIDIChannelMenuItem",
    "sortTracksByOutputChannelMenuItem",
    "trackMenuBar",
    "viewMenuBar",
}
_MENU = r"AXLocalePolicy\s*\.\s*(?:\w+(?:MenuItem|MenuLabel|MenuBar|MenuButton)|" + "|".join(sorted(_AMBIGUOUS)) + ")"
_MENU_TITLES = sorted(name for name in _AMBIGUOUS if name.endswith(("MenuItem", "MenuBar", "MenuLabel")))
_DIRECT = re.compile(
    rf"\blabelPath\s*:\s*\[\s*{_MENU}\s*,?\s*\]"
    rf"|\bAXLocalePolicy\s*\.\s*(?:{'|'.join(sorted(_AMBIGUOUS))})"
    r"\s*\.\s*(?:matches|containsNormalized|containsExact)\s*\("
    rf"|\bAXLocalePolicy\s*\.\s*(?:{'|'.join(_MENU_TITLES)})"
    r"\s*\.\s*(?:containsAny|labels\s*\.\s*(?:contains|(?:first|last)(?:Index)?|filter))\s*[({]"
)
_LOOKUP = re.compile(r"\b(?:findDescendant|findMenuItem|menuItem(?:Read)?)\s*\(")
_SCOPE = re.compile(
    r'(?:^|,)\s*(?:under|role|inMenuBar|parentPath)\s*:\s*'
    r'(?!\s|nil\b|false\b|(?:Optional\s*(?:<[^>]+>)?\s*)?\.\s*none\b|""|\[|\()')
# Only count components of an intact path. A following filter or compactMap
# can discard the parent even when the original array contains two labels.
_MEMBER = r"(?!nil\b|none\b)\w+(?:\s*\.\s*(?!none\b)\w+)*"
_PATH = re.compile(
    rf"(?:^|,)\s*labelPath\s*:\s*\[\s*{_MEMBER}(?:\s*,\s*{_MEMBER})+\s*,?\s*\]\s*(?:,|$)")
_PARENT = rf'(?:{_MEMBER}|"_")'  # inspect() masks nonempty string literals.
_PARENT_PATH = re.compile(
    rf"(?:^|,)\s*parentPath\s*:\s*\[\s*{_PARENT}(?:\s*,\s*{_PARENT})*\s*,?\s*\]\s*(?:,|$)")
_MENU_REF = re.compile(rf"\b{_MENU}\b")


def lookup_arguments(code, start):
    """Hide nested arguments so their role cannot qualify the outer lookup."""
    depth = 0
    nested = start
    result = []
    for index in range(start, len(code)):
        char = code[index]
        if char == ')' and not depth:
            break
        if not depth:
            result.append(char)
        if char == '(':
            if not depth:
                nested = index + 1
            depth += 1
        elif char == ')':
            depth -= 1
            if not depth:
                # A wrapper can hide the label, but cannot supply the outer call's role.
                result.extend(m.group() for m in _MENU_REF.finditer(code, nested, index))
                result.append(')')
    return ''.join(result)


def normalized(value):
    return unicodedata.normalize("NFC", value).replace("\u00a0", " ").strip()


# A backslash only escapes a character when followed by the opening
# delimiter's hash count. Ordinary quotes cannot consume the next line.
_TOKEN = re.compile(
    r'//[^\n]*|/\*[\s\S]*?\*/|(?P<hashes>#*)(?:(?P<multi>""")|")'
    r'(?P<value>(?:\\(?P=hashes)[\s\S]|\\(?!(?P=hashes))|'
    r'(?(multi)(?!"""(?P=hashes))[^\\]|(?!"(?P=hashes))[^\\\n]))*)'
    r'(?(multi)"""|")(?P=hashes)')


def literal_value(value, hashes):
    if '\\' not in value:
        return value
    # Consume escaped backslashes in the same pass so a literal \u stays literal.
    escape = re.compile(r'\\' + hashes + r'(?:u\{([0-9a-fA-F]{1,8})\}|\\|[ \t]*\r?\n)')

    def decode(match):
        if match[1]:
            return chr(int(match[1], 16))
        return '' if match[0].endswith('\n') else '\\'

    return escape.sub(decode, value)


# Short and lowercase words like "pan" are also protocol keys. Check them
# where a control is looked up without treating a JSON dictionary as UI.
_UI_CONTEXT = re.compile(
    r"(?:\b(?:\w*title|axlabel|identifier|axhelp|axdescription)\s*(?::|==|!=|=)"
    r"|\b(?:menuItem|findButton|findMenuItem|findDescendant)\s*\([^)]*)\s*$", re.I)


def source_problems(source, labels):
    problems = []

    def inspect(token):
        value = token.group("value")
        padding = "\n" * token.group().count("\n")
        if value is None:
            return " " + padding
        try:
            value = literal_value(value, token["hashes"])
        except ValueError:
            number = source.count("\n", 0, token.start()) + 1
            problems.append(f"{number}: invalid Unicode escape")
            return '""' + padding
        localized = "\u00a0" in value or any(c.isalpha() and not c.isascii() for c in value)
        value = normalized(value)
        duplicate = value in labels and (
            (len(value) > 3 and (" " in value or not value.islower()))
            or _UI_CONTEXT.search(source[max(0, token.start() - 256):token.start()]))
        if localized or duplicate:
            number = source.count("\n", 0, token.start()) + 1
            problems.append(f"{number}: UI literal {value!r} belongs in AXLocalePolicy")
        return ('"_"' if value else '""') + padding

    code = _TOKEN.sub(inspect, source)
    for match in _DIRECT.finditer(code):
        number = code.count("\n", 0, match.start()) + 1
        problems.append(f"{number}: menu lookup needs an owning path or AX role: {match.group()}")
    for match in _LOOKUP.finditer(code):
        args = lookup_arguments(code, match.end())
        if not _MENU_REF.search(args) or _SCOPE.search(args):
            continue
        if _PATH.search(args) or _PARENT_PATH.search(args):
            continue
        number = code.count("\n", 0, match.start()) + 1
        problems.append(f"{number}: menu lookup needs an owning path or AX role: {match.group()}{args})")
    return problems


def check_sources():
    root = Path(REPO) / "Sources"
    with open(Path(REPO) / "docs/locale/ui-labels.json", encoding="utf-8") as handle:
        labels = {normalized(s) for label in json.load(handle)["labels"].values()
                  for s in (label["canonical"], *label["variants"])}
    policy = root / "LogicProMCP/Accessibility"
    problems = []
    for path in sorted(root.rglob("*.swift")):
        if path in (policy / "AXLocalePolicy.swift", policy / "AXLocaleValues.swift"):
            continue
        source = path.read_text(encoding="utf-8")
        for failure in source_problems(source, labels):
            problems.append(f"{path.relative_to(REPO)}:{failure}")
    return problems


def main() -> int:
    failures = check_sources()
    if failures:
        print("\n".join(failures), file=sys.stderr)
        return 1
    with open(SOURCE, encoding="utf-8") as handle:
        text = handle.read()

    declared = re.findall(r"^\s+static let ([A-Za-z0-9_]+) = LabelSet\(", text, re.M)
    block = re.search(r"static let allLabelSets: \[LabelSet\] = \[(.*?)\n    \]", text, re.S)
    if not declared:
        print("CANNOT DETERMINE: no `= LabelSet(` declarations found — the file shape changed, and "
              "an empty expectation would pass against anything.")
        return 1
    if not block:
        print("CANNOT DETERMINE: `allLabelSets` not found in the expected shape.")
        return 1

    listed = set(re.findall(r"\.?([A-Za-z0-9_]+),", block.group(1)))
    missing = sorted(set(declared) - listed)
    if missing:
        print(f"AXLocalePolicy.allLabelSets is missing {len(missing)} of {len(declared)} label sets:")
        for name in missing:
            print(f"  {name}")
        print("\nAn omission over-redacts an AX snapshot: the label is written as a shape instead "
              "of verbatim, and the fixture stops being matchable against the selector using it.")
        return 1

    print(f"AXLocalePolicy.allLabelSets lists all {len(declared)} declared label sets")
    return 0


if __name__ == "__main__":
    sys.exit(main())
