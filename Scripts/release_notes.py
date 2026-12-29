#!/usr/bin/env python3
"""README "What changed in X.Y.Z" as generator output of the CHANGELOG section, and the site facts.

README.md carries exactly one block between two marker comments:

    <!-- release-notes:begin X.Y.Z -->
    ...
    <!-- release-notes:end -->

`render()` is the only author of what sits between them. `Scripts/check-readme-release-notes.py`
fails when README.md and `render()` disagree, so the section cannot drift from the CHANGELOG the
way a hand-written one did. A list item is shortened to its first sentence (the CHANGELOG keeps the
whole text, and the block links to it); prose lines are copied as they are.

    python3 Scripts/release_notes.py write            # regenerate README.md in place
    python3 Scripts/release_notes.py facts X.Y.Z      # the site facts, as JSON on stdout
"""
import json
import os
import re
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
BEGIN_RE = re.compile(r"^<!-- release-notes:begin (\d+\.\d+\.\d+) -->$", re.M)
END = "<!-- release-notes:end -->"
MAX_ITEM = 300
HEADING_RE = re.compile(r"^## \[(\d+\.\d+\.\d+)\] — (\d{4}-\d{2}-\d{2})\s*$")


def sections(changelog):
    """[(version, date, body_lines)] for every dated section, newest first, as written."""
    found, current = [], None
    for line in changelog.splitlines():
        match = HEADING_RE.match(line)
        if match:
            current = (match.group(1), match.group(2), [])
            found.append(current)
        elif line.startswith("## "):
            current = None
        elif current is not None and line.strip() != "---":
            current[2].append(line)
    return found


def unverified_problems(changelog):
    """What the newest dated section lacks of the two lines the publication asks for (release.yml, #1678).

    Asked on every pull request and before a candidate is built: 3.23.1 was built, qualified and
    tagged before the publication found the second line missing."""
    newest = sections(changelog)[:1]
    if not newest:
        return ["CHANGELOG.md has no dated section"]
    version, _, body = newest[0]
    return verification_problems(version, body)


def verification_problems(version, body):
    wanted = {"Verified on: Logic Pro <version>": r"^Verified on: Logic Pro [0-9]+", "Not verified: <versions>": r"^Not verified: "}
    return [f"CHANGELOG.md [{version}] has no line '{line}'" for line, pattern in wanted.items()
            if not any(re.match(pattern, text) for text in body)]


def section(changelog, version):
    for number, date, body in sections(changelog):
        if number == version:
            return date, body
    raise ValueError(f"CHANGELOG.md has no '## [{version}] — date' section")


def previous_version(changelog, version):
    numbers = [number for number, _, _ in sections(changelog)]
    index = numbers.index(version)
    return numbers[index + 1] if index + 1 < len(numbers) else None


def blocks(body):
    """Split a section body into ('item', text), ('heading', line) and ('prose', paragraph)."""
    out, item, paragraph = [], None, None
    for line in body:
        if re.match(r"^[-*] ", line):
            item, paragraph = [line[2:].strip()], None
            out.append(("item", item))
        elif item is not None and line.startswith("  ") and line.strip():
            item.append(line.strip())
        elif line.startswith("#"):
            item, paragraph = None, None
            out.append(("heading", [line.strip()]))
        elif line.strip():
            item = None
            if paragraph is None:
                paragraph = []
                out.append(("prose", paragraph))
            paragraph.append(line.strip())
        else:
            item, paragraph = None, None
    return [(kind, " ".join(parts)) for kind, parts in out]


def first_sentence(text):
    """Text up to the first sentence end that is outside backticks, capped at MAX_ITEM."""
    if text.startswith("**") and "**" in text[2:]:
        return text[: text.index("**", 2) + 2]
    inside = False
    for index, char in enumerate(text):
        if char == "`":
            inside = not inside
        elif char == "." and not inside and (index + 1 == len(text) or text[index + 1] == " "):
            text = text[: index + 1]
            break
    if len(text) > MAX_ITEM:
        text = text[:MAX_ITEM].rsplit(" ", 1)[0].rstrip(",;:") + " …"
    return text if text.endswith((".", "…", ":")) else text + "."


def anchor(version):
    return "what-changed-in-" + version.replace(".", "")


def render(changelog, version):
    _, body = section(changelog, version)
    previous = previous_version(changelog, version)
    lines = [f"<!-- release-notes:begin {version} -->", f"## What changed in {version}", ""]
    if previous:
        lines += [f"Compared with v{previous}. The full per-change list, with every stated limit, "
                  "is in [CHANGELOG.md](CHANGELOG.md).", ""]
    previous_kind = None
    for kind, text in blocks(body):
        if kind == "item":
            lines.append("- " + first_sentence(text))
        else:
            if previous_kind == "item":
                lines.append("")
            lines += [text, ""]
        previous_kind = kind
    while lines[-1] == "":
        lines.pop()
    lines.append(END)
    return "\n".join(lines)


def current_version(readme):
    found = BEGIN_RE.findall(readme)
    if len(found) != 1 or readme.count(END) != 1:
        raise ValueError("README.md must have exactly one release-notes begin/end marker pair")
    return found[0]


def apply(readme, changelog, version=None):
    """README text with the block (and the contents-line link to it) regenerated."""
    old = current_version(readme)
    version = version or old
    start = BEGIN_RE.search(readme).start()
    end = readme.index(END) + len(END)
    out = readme[:start] + render(changelog, version) + readme[end:]
    return re.sub(r"\[What changed in [0-9.]+\]\(#what-changed-in-[0-9]+\)",
                  f"[What changed in {version}](#{anchor(version)})", out)


def problems(readme, changelog):
    try:
        version = current_version(readme)
        wanted = apply(readme, changelog)
    except ValueError as error:
        return [str(error)]
    if wanted != readme:
        return [f"README.md 'What changed in {version}' differs from the CHANGELOG "
                "section it is generated from; run: python3 Scripts/release_notes.py write"]
    return []


REGISTRY_COUNTS = ("tools", "resources", "resourceTemplates")


def surface_counts(root):
    source = _read("Sources/LogicProMCPListing/Listing.swift", root)
    match = re.search(r'let listingJSON = #"""(.*?)"""#', source, re.S)
    if not match:
        raise ValueError("Missing listingJSON")
    listing = json.loads(match.group(1))
    counts = {}
    for key in (*REGISTRY_COUNTS, "prompts"):
        if not isinstance(listing, dict) or not isinstance(listing.get(key), list) or not listing[key]:
            raise ValueError(f"Invalid listing: {key}")
        counts[key] = len(listing[key])
    commands = _read("docs/COMMAND-PARAMETERS.md", root)
    operations = re.findall(r"^\| `\w+` \|", commands, re.M)
    report = json.loads(_read("docs/qualification/not-qualified-logic13.json", root))
    # Several reasons can be recorded for one operation.
    try:
        excluded = {row["operation"] for row in report["entries"]}
    except (KeyError, TypeError) as error:
        raise ValueError("Invalid qualification list") from error
    if not operations or len(excluded) > len(operations):
        raise ValueError("Invalid operation count")
    return dict(counts, operations=len(operations), qualifiedOperations=len(operations) - len(excluded))


def facts(changelog, version, root=ROOT):
    date, body = section(changelog, version)
    return {
        "version": version,
        "date": date,
        "summary": [text for kind, text in blocks(body) if kind == "prose"],
        "changes": [text for kind, text in blocks(body) if kind == "item"],
        "changelogUrl": f"https://github.com/MongLong0214/logic-pro-mcp/blob/v{version}/CHANGELOG.md",
        "releaseUrl": f"https://github.com/MongLong0214/logic-pro-mcp/releases/tag/v{version}",
        "install": {
            "homebrew": ["brew tap MongLong0214/logic-pro-mcp https://github.com/MongLong0214/logic-pro-mcp",
                         "brew trust monglong0214/logic-pro-mcp", "brew install logic-pro-mcp"],
            "installer": f"https://raw.githubusercontent.com/MongLong0214/logic-pro-mcp/v{version}/Scripts/install.sh",
        },
    }


def _read(name, root=ROOT):
    with open(os.path.join(root, name), encoding="utf-8") as handle:
        return handle.read()


def main(argv):
    if len(argv) == 2 and argv[1] == "write":
        readme = apply(_read("README.md"), _read("CHANGELOG.md"))
        with open(os.path.join(ROOT, "README.md"), "w", encoding="utf-8") as handle:
            handle.write(readme)
        return 0
    if len(argv) == 3 and argv[1] == "facts":
        print(json.dumps(facts(_read("CHANGELOG.md"), argv[2]), indent=2, ensure_ascii=False))
        return 0
    print(__doc__, file=sys.stderr)
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv))
