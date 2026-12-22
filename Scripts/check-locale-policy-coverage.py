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
# Union of the ambiguous menu labels in the ten language inventories.
_AMBIGUOUS = {
    "bounceMenuItem",
    "controlSurfaceInstallMenuItem",
    "controlSurfaceNewMenuButton",
    "controlSurfaceSettingsMenuItem",
    "controlSurfaceSetupMenuItem",
    "createMarkerMenuItem",
    "deleteTrackMenuItem",
    "editMenuBar",
    "eventPositionAsTimeMenuItem",
    "exportMenuItem",
    "goToMenuItem",
    "importMenuItem",
    "markerListDeleteMenuItem",
    "markerListEditMenuButton",
    "mixerScrollToOutputsMenuItem",
    "moveMenuItem",
    "navigateMenuBar",
    "newProjectMenuItem",
    "noInputMenuLabel",
    "pluginWindowControlsViewMenuItem",
    "pluginWindowEditorViewMenuItem",
    "pluginWindowViewSwitcher",
    "sliderPanHint",
    "sliderVolumeHint",
    "sortTracksByAudioChannelMenuItem",
    "sortTracksByCreationDateMenuItem",
    "sortTracksByInstrumentNameMenuItem",
    "sortTracksByMIDIChannelMenuItem",
    "sortTracksByOutputChannelMenuItem",
    "tempoMenuItem",
    "trackMenuBar",
    "viewMenuBar",
}
_MENU = r"AXLocalePolicy\s*\.\s*(?:\w*Menu(?!Path\b)\w*|sliderPanHint|sliderVolumeHint|pluginWindowViewSwitcher)"
_MENU_TITLES = sorted(name for name in _AMBIGUOUS if not name.startswith("slider"))
_DIRECT = re.compile(
    rf"\blabelPath\s*:\s*\[\s*{_MENU}\s*,?\s*\]"
    rf"|\bAXLocalePolicy\s*\.\s*(?:{'|'.join(sorted(_AMBIGUOUS))})"
    r"\s*\.\s*(?:matches|hasPrefixAny|containsNormalized|containsExact)\s*\("
    rf"|\bAXLocalePolicy\s*\.\s*(?:{'|'.join(_MENU_TITLES)})"
    r"\s*\.\s*(?:containsAny|labels\s*\.\s*(?:contains|(?:first|last)(?:Index)?|filter))\s*[({]"
)
_LOOKUP = re.compile(r"\b(SemanticSelector|elementMatches(?:Result)?|matches|findDescendant|findMenuItem|menuItem(?:Read)?)\s*\(")
# A role or path must qualify the lookup itself. Fields inside a metadata
# dictionary or closure never count, even when their names happen to match.
_MEMBER = r"(?!nil\b|none\b|false\b)[^\W\d]\w*(?:\s*\.\s*(?!none\b)\w+)*"
_PARENT = rf'(?:{_MEMBER}|"_")'  # inspect() masks nonempty string literals.
_SCOPE = re.compile(
    rf'(?:under|role|inMenuBar|parentPath)\s*:\s*(?:{_PARENT}|\.\s*{_MEMBER}'
    rf'|[a-z]\w*\s*\(\s*{_MEMBER}\s*(?:,[^()]*)?\))')
_PATH = re.compile(rf"labelPath\s*:\s*\[\s*{_MEMBER}(?:\s*,\s*{_MEMBER})+\s*,?\s*\]")
_PARENT_PATH = re.compile(rf"parentPath\s*:\s*\[\s*{_PARENT}(?:\s*,\s*{_PARENT})*\s*,?\s*\]")
_MENU_REF = re.compile(rf"\b{_MENU}\b")


def lookup_arguments(code, start):
    """Split a masked call at its own commas, retaining nested label references."""
    depth = 0
    for index in range(start, len(code)):
        char = code[index]
        if not depth and char in ',)':
            yield code[start:index].strip()
            if char == ')':
                return
            start = index + 1
        elif char in '([{':
            depth += 1
        elif char in ')]}':
            depth -= 1
    yield code[start:].strip()


def lookup_is_scoped(call, args):
    # The ancestor of a selector and the selected element can have different roles.
    # Require the role on the element whose localized label is being matched.
    if call == "SemanticSelector":
        if any(re.search(r"AXLocalePolicy\s*\.\s*slider(?:Pan|Volume)Hint\b", arg) for arg in args):
            return any(re.fullmatch(r"requiredRole\s*:\s*kAXSliderRole\s+as\s+String", arg) for arg in args)
    if call == "matches":
        for arg in args:
            label = re.fullmatch(r"labels\s*:\s*AXLocalePolicy\s*\.\s*(\w+)", arg)
            if label and label[1] in ("applicationMenuBarItem", "controlSurfacesMenuItem",
                                      "controlSurfaceSetupMenuItem", "controlSurfaceSettingsMenuItem"):
                role = "kAXMenuBarItemRole" if label[1] == "applicationMenuBarItem" else "kAXMenuItemRole"
                return any(re.fullmatch(rf"role\s*:\s*{role}\s+as\s+String", value) for value in args)
    return any(rule.fullmatch(arg) for arg in args for rule in (_SCOPE, _PATH, _PARENT_PATH))


def normalized(value):
    return unicodedata.normalize("NFC", value).replace("\u00a0", " ").strip()


_CODE = re.compile(r'//[^\n]*|/\*|#*(?:"""|")|[()]')
_COMMENT = re.compile(r'/\*|\*/')


def swift_code(source, inspect):
    """Mask strings and comments, scanning each interpolation as a separate expression."""
    blocks = []

    def comment_end(start):
        depth = 1
        for marker in _COMMENT.finditer(source, start):
            depth += 1 if marker[0] == '/*' else -1
            if not depth:
                return marker.end()
        return len(source)

    def string_end(opening):
        hashes = opening[0].rstrip('"')
        quotes = opening[0][len(hashes):]
        delimiter = quotes + hashes
        escape = '\\' + hashes
        pos = opening.end()
        parts = []
        while pos < len(source):
            # A quote in a regex must not swallow code on later lines.
            if len(quotes) == 1 and source[pos] == '\n':
                return pos, '""'
            if source.startswith(delimiter, pos):
                return pos + len(delimiter), inspect(opening.start(), ''.join(parts), hashes)
            if source.startswith(escape, pos):
                end = pos + len(escape) + 1
                if source[end - 1:end] == '(':
                    pos = scan(end)
                    parts.append('_')
                else:
                    parts.append(source[pos:end])
                    pos = end
            else:
                parts.append(source[pos])
                pos += 1
        return pos, '""'

    def scan(start):
        pos = start
        depth = 0
        masked = []
        while match := _CODE.search(source, pos):
            masked.append(source[pos:match.start()])
            pos = match.end()
            token = match[0]
            if token in ('(', ')'):
                if token == ')' and not depth and start:
                    break
                depth += 1 if token == '(' else -1
                masked.append(token)
                continue
            replacement = ' '
            if token == '/*':
                pos = comment_end(pos)
            elif not token.startswith('//'):
                pos, replacement = string_end(match)
            masked.append(replacement + '\n' * source.count('\n', match.start(), pos))
        else:
            masked.append(source[pos:])
        blocks.append((start, ''.join(masked)))
        return pos

    scan(0)
    return blocks


def literal_value(value, hashes):
    if '\\' not in value:
        return value
    # Consume escaped backslashes in the same pass so a literal \u stays literal.
    escape = re.compile(r'\\' + hashes + r'(?:u\{([0-9a-fA-F]{1,8})\}|\\|[tnr]|[ \t]*\r?\n)')

    def decode(match):
        if match[0][-1] in "tnr":
            return {"t": "\t", "n": "\n", "r": "\r"}[match[0][-1]]
        if match[1]:
            return chr(int(match[1], 16))
        return '' if match[0].endswith('\n') else '\\'

    return escape.sub(decode, value)


# Short and lowercase words like "pan" are also protocol keys. Check them
# where a control is looked up without treating a JSON dictionary as UI.
_UI_CONTEXT = re.compile(
    r"(?:\b(?:\w*title|axlabel|identifier|axhelp|axdescription)\s*(?::|==|!=|=)"
    r"|\b(?:menuItem|findButton|findMenuItem|findDescendant)\s*\([^)]*)\s*$", re.I)


def role_filtered_predicate(code, match):
    """Recognize the existing button filters and the export census at their call sites."""
    if not re.search(r'\.\s*matches\s*\($', match[0]):
        return False
    prefix = code[:match.start()]
    if "pluginWindowViewSwitcher" in match[0]:
        # Only the description read from the enumerated button inherits its role.
        body = prefix.rsplit("func ", 1)[-1]
        return (re.match(r"\s*description\s*,", code[match.end():])
                and re.search(
                    r"pluginEditorCensus\(\s*in:\s*window,\s*role:\s*kAXMenuButtonRole,\s*runtime:\s*runtime\)\s*\{"
                    r"\s*case let \.success\(census\):\s*menuButtons\s*=\s*census\.matches\s*case[^{}]*\}"
                    r"[^{}]*for menuButton in menuButtons\s*\{\s*let description:\s*String\?"
                    r"\s*switch descriptionResult\(of:\s*menuButton,\s*runtime:\s*runtime\)\s*\{"
                    r"\s*case let \.success\(observed\):\s*description\s*=\s*observed\s*case[^{}]*\}\s*if\s*$",
                    body))
    if "controlSurfaceNewMenuButton" in match[0]:
        return re.search(r'AXHelpers\.getRole\(\$0,\s*runtime:\s*runtime\.ax\)\s*==\s*"AXMenuButton"\s*&&\s*$', prefix)
    if "markerListEditMenuButton" in match[0]:
        return re.search(r'AXHelpers\.findAllDescendants\([^()]*\brole:\s*kAX(?:Button|CheckBox)Role,'
                         r'[^()]*\)\.first\s*\{\s*$', prefix)
    if "exportMenuItem" in match[0]:
        return (re.search(r'func exportMenuTitleMatches\([^()]*\)\s*->\s*Bool\s*\{\s*$', prefix)
                and 'menuItems(in: app, matching: ProjectStemExportPanelDriver.exportMenuTitleMatches)' in code
                and re.search(r'func menuItems\([^{]*\{[^{}]*censusDescendant\([^()]*'
                              r'role:\s*kAXMenuItemRole\b', code))
    return False


def source_problems(source, labels):
    problems = []

    def inspect(start, value, hashes):
        try:
            value = literal_value(value, hashes)
        except ValueError:
            number = source.count("\n", 0, start) + 1
            problems.append(f"{number}: invalid Unicode escape")
            return '""'
        localized = "\u00a0" in value or any(c.isalpha() and not c.isascii() for c in value)
        value = normalized(value)
        duplicate = value in labels and (
            (len(value) > 3 and (" " in value or not value.islower()))
            or _UI_CONTEXT.search(source[max(0, start - 256):start]))
        if localized or duplicate:
            number = source.count("\n", 0, start) + 1
            problems.append(f"{number}: UI literal {value!r} belongs in AXLocalePolicy")
        # Keep this role distinguishable from an arbitrary nonempty string.
        if value == "AXMenuButton":
            return '"AXMenuButton"'
        return '"_"' if value else '""'

    for start, code in swift_code(source, inspect):
        for match in _DIRECT.finditer(code):
            if role_filtered_predicate(code, match):
                continue
            number = source.count("\n", 0, start) + code.count("\n", 0, match.start()) + 1
            problems.append(f"{number}: menu lookup needs an owning path or AX role: {match.group()}")
        for match in _LOOKUP.finditer(code):
            args = list(lookup_arguments(code, match.end()))
            if not any(_MENU_REF.search(arg) for arg in args):
                continue
            if match[1] == "elementMatches":
                # Only the role on the collection supplying $0 qualifies this predicate.
                role = {"AXLocalePolicy.viewMenuBar": "kAXMenuButtonRole",
                        "AXLocalePolicy.eventPositionAsTimeMenuItem": "kAXMenuItemRole"}.get(
                            args[1] if len(args) > 1 else "")
                if role and args[0] == "$0" and re.search(
                        rf"AXHelpers\.findAllDescendants\(\s*of:\s*\w+,\s*role:\s*{role}\s+as\s+String,"
                        r"[^(){}]*\)\.filter\s*\{\s*AXLocalePolicy\.\s*$", code[:match.start()]):
                    continue
            elif match[1] == "elementMatchesResult":
                # Same rule: $0 must be an element of a census filtered by the menu's AX role.
                role = {"AXLocalePolicy.viewMenuBar": "kAXMenuButtonRole",
                        "AXLocalePolicy.eventPositionAsTimeMenuItem": "kAXMenuItemRole"}.get(
                            args[1] if len(args) > 1 else "")
                loop = re.search(
                    rf"for\s+{re.escape(args[0])}\s+in\s+(\w+)\.matches\s*\{{\s*"
                    r"(?:guard\s+case\s+\.success\(let\s+\w+\)\s*=|switch)\s*AXLocalePolicy\.\s*$",
                    code[:match.start()])
                if role and loop and re.search(
                        rf"case\s+\.success\(let\s+{loop[1]}\)\s*=\s*AXHelpers\.censusDescendantResult\("
                        rf"\s*of:\s*\w+,\s*role:\s*{role}\s+as\s+String,", code[:loop.start()]):
                    continue
                # Or the element was already picked out of a role-filtered menu-item set.
                if re.fullmatch(r"\w+", args[0]) and re.search(
                        rf"\blet\s+{args[0]}\s*=\s*uniqueMenuTarget\([^(){{}}]*,\s*role:\s*kAXMenuItemRole\s+as\s+String,",
                        code[:match.start()]):
                    continue
            elif lookup_is_scoped(match[1], args):
                continue
            number = source.count("\n", 0, start) + code.count("\n", 0, match.start()) + 1
            problems.append(f"{number}: menu lookup needs an owning path or AX role: {match.group()}{', '.join(args)})")
    return problems


def check_sources():
    root = Path(REPO) / "Sources"
    with open(Path(REPO) / "docs/locale/ui-labels.json", encoding="utf-8") as handle:
        labels = {normalized(s) for label in json.load(handle)["labels"].values()
                  for s in (label["canonical"], *label["variants"])}
    policy = root / "LogicProMCP/Accessibility"
    # The offline editor reads and writes a closed project file and never touches Accessibility,
    # so its strings are file-format tokens (chunk IDs, channel labels as stored), not UI labels.
    offline = root / "LogicProMCP/OfflineProject"
    problems = []
    for path in sorted(root.rglob("*.swift")):
        if path in (policy / "AXLocalePolicy.swift", policy / "AXLocaleValues.swift"):
            continue
        if offline in path.parents:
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
