#!/usr/bin/env python3
"""Census evidence, stored one row per line.

A census is every AX element Logic showed, as rows. Pretty-printed that is ten thousand lines per locale
and a diff nobody can read; as JSON Lines it is one line per ROW, the header on the first line, and
`git diff` shows exactly the rows that changed.

    {"format": "census-jsonl/1", "host": {...}, "kind": "navigation-free", "menu_bar": [...], "rows": N}
    {"surface": ..., "path": ..., "role": ..., ...}        <- N of these, in census order

The files are stored in Git LFS (`.gitattributes`), which checks out the real bytes; a checkout that did not
fetch them holds a three-line pointer, and `loads` says so instead of failing on a row.

`rows` is stated in the header so a truncated file is refused rather than read short. The BYTES of the file
are what a record binds: `locale_labels.record_facts` hashes the cited evidence file as it is, so editing a
single row, or the header, changes `record_sha256` and every reading resting on it stops verifying.

    load(path)             a census document {"host", "menu_bar", "kind", "census": [rows]} from a `.jsonl`
                           or a legacy `.json` evidence file; ValueError when the file is not one
    publishable(doc)       the census without the rows that describe this machine instead of Logic
    dumps(doc)             the JSONL text of the publishable census document
    EXTENSIONS             the suffixes that name census evidence
"""
import json
import re

FORMAT = "census-jsonl/1"
EXTENSIONS = (".census.jsonl", ".census.json")

# --------------------------------------------------------------------------------------------------
# PUBLISHING: a census is committed to a public repository, so it carries Logic and not this machine
# --------------------------------------------------------------------------------------------------
#: The Apple menu is macOS's, in the system language: the account name, recent applications, documents
#: and servers, and the App Store's update count. None of it is a Logic label (`locale-align.py`).
SYSTEM_MENU = "AXMenuBar/AXMenuBarItem[Apple]"
#: Items AppKit fills from this machine's state: recent documents and items with their Finder entries,
#: a display's model name, the account name, the Window menu's list of open windows and documents.
#: Dropped with everything under them.
MACHINE_STATE_IDENTIFIERS = frozenset({
    "_openRecentDocument:", "_recentItemRequested:", "_moveToDisplay:", "_logOutRequested:",
    "_logOutNowRequested:", "makeKeyAndOrderFront:"})
#: An absolute path under a home directory names the account; the rest of the path is kept.
HOME = re.compile(r"/Users/[^/\s\"'\[\]]+")
HOME_PLACEHOLDER = "/Users/user"


def publishable(doc):
    """`doc` without the Apple menu and the machine-state items, home paths neutralised.

    A navigation step's `rows` count drops with its rows, so the report still matches the evidence."""
    kept, cut, dropped = [], {}, [SYSTEM_MENU]
    for row in doc["census"]:
        path = row.get("path") or ""
        if (path == SYSTEM_MENU or row.get("identifier") in MACHINE_STATE_IDENTIFIERS
                or any(path.startswith(prefix + "/") for prefix in dropped)):
            dropped.append(path)
            if "step" in row:
                cut[row["step"]] = cut.get(row["step"], 0) + 1
            continue
        kept.append({k: HOME.sub(HOME_PLACEHOLDER, v) if isinstance(v, str) else v for k, v in row.items()})
    out = dict(doc, census=kept)
    if cut:
        out["steps"] = [dict(s, rows=s["rows"] - cut[s["id"]]) if s.get("id") in cut else s for s in doc["steps"]]
    return out


def dumps(doc):
    """The publishable census document as JSONL text: header line, then one line per row, trailing newline."""
    doc = publishable(doc)
    rows = doc["census"]
    header = {"format": FORMAT, "host": doc["host"], "kind": doc.get("kind") or "navigation-free",
              "menu_bar": doc.get("menu_bar") or [], "rows": len(rows)}
    if "steps" in doc:
        header["steps"] = doc["steps"]
    lines = [json.dumps(header, ensure_ascii=False, sort_keys=True, separators=(",", ":"))]
    lines += [json.dumps(row, ensure_ascii=False, sort_keys=True, separators=(",", ":")) for row in rows]
    return "\n".join(lines) + "\n"


def loads(text):
    if text.startswith("version https://git-lfs.github.com/spec/"):
        raise ValueError("this census evidence is a Git LFS pointer, not the rows: the checkout did not fetch LFS "
                         "(`git lfs pull`, or `lfs: true` on actions/checkout)")
    lines = text.split("\n")
    if lines and lines[-1] == "":
        lines.pop()
    if not lines:
        raise ValueError("empty census file")
    header = json.loads(lines[0])
    if not isinstance(header, dict) or header.get("format") != FORMAT:
        raise ValueError(f"not a {FORMAT} header")
    rows = [json.loads(line) for line in lines[1:]]
    if header.get("rows") != len(rows):
        raise ValueError(f"the header says {header.get('rows')} rows and the file holds {len(rows)}")
    return {"host": header["host"], "kind": header.get("kind"), "menu_bar": header.get("menu_bar") or [],
            "census": rows, **({"steps": header["steps"]} if "steps" in header else {})}


def load(path):
    """A census document from `path`, whichever of the two formats it is in."""
    with open(path, encoding="utf-8") as handle:
        text = handle.read()
    if str(path).endswith(".jsonl"):
        return loads(text)
    return json.loads(text)


def fold(text):
    """Compare menu titles the way the policy does: case, no-break spaces and the three-dot ellipsis."""
    return (text or "").replace(" ", " ").replace("...", "…").replace(" …", "…").strip().casefold()


# --------------------------------------------------------------------------------------------------
# RESOLVING a step's menu item from the locale's own census
# --------------------------------------------------------------------------------------------------
def label_strings(labels, name):
    entry = (labels.get("labels") or {}).get(name)
    if not entry:
        return set()
    return {fold(s) for s in [entry["canonical"]] + list(entry.get("variants") or []) if s}


def _titles(path):
    """The bracketed titles of a menu path, outermost first (names may contain `/`)."""
    return [m.group(2) for m in re.finditer(r"(AX[A-Za-z]+)\[(.*?)\](?=/AX|$)", path)]


def menu_rows(census):
    return [r for r in census["census"] if r.get("surface") == "arrange.menus" and r.get("role") == "AXMenuItem"]


def measured_menu_path(strategy, census, labels):
    """A toolbar can name the same action differently. Bind all three titles to
    the menu readings for this locale before looking for the leaf selector."""
    locale = census["host"]["locale"]

    def title(key, role):
        entry = labels.get("labels", {}).get(strategy.get(key), {})
        values = {value for value, reading in entry.get("provenance", {}).items()
                  if reading.get("locale") == locale and value in entry.get("variants", [])
                  and reading.get("role") == role and reading.get("attribute") == "title"}
        if (entry.get("coverage_records", {}).get(locale) and entry.get("coverage_roles", {}).get(locale) == role
                and entry.get("coverage_attributes", {}).get(locale) == "title"):
            values.add(entry.get("canonical"))
        return values.pop() if len(values) == 1 else None

    bar, parent, leaf = title("bar", "AXMenuBarItem"), title("under", "AXMenuItem"), title("label", "AXMenuItem")
    if not all((bar, parent, leaf)):
        return None, "no unique measured menu path for this locale"
    expected = f"AXMenuBar/AXMenuBarItem[{bar}]/AXMenu/AXMenuItem[{parent}]/AXMenu/AXMenuItem[{leaf}]"
    matches = [r for r in menu_rows(census) if fold(r["path"]) == fold(expected)]
    if len(matches) != 1:
        return None, f"{len(matches)} menu items match {expected}"
    row = matches[0]
    titles = _titles(row["path"])
    if (not strategy.get("identifier") or row.get("identifier") != strategy["identifier"]
            or row.get("enabled") is not True or len(titles) != 3 or row.get("title") != titles[-1]):
        return None, "the measured menu command changed or is disabled"
    return row["path"], ""


def resolve(strategy, census, labels):
    """`(path, why)`: the unique menu path a strategy names in this census, else None and the reason."""
    if strategy.get("bar"):
        return measured_menu_path(strategy, census, labels)
    rows = menu_rows(census)
    if "identifier" in strategy:
        hits = [r["path"] for r in rows if r.get("identifier") == strategy["identifier"]]
    elif "label" in strategy:
        wanted = label_strings(labels, strategy["label"])
        if not wanted:
            return None, f"no label set named {strategy['label']}"
        parents = label_strings(labels, strategy["under"]) if strategy.get("under") else None
        hits = []
        for r in rows:
            titles = _titles(r["path"])
            if not titles or fold(titles[-1]) not in wanted:
                continue
            if parents is not None and not any(fold(t) in parents for t in titles[:-1]):
                continue
            hits.append(r["path"])
    else:
        return None, "a strategy names a label, an identifier or a shortcut"
    if len(hits) == 1:
        return hits[0], ""
    return None, f"{len(hits)} menu items match {json.dumps(strategy, ensure_ascii=False)}"


def open_spec(step, census, labels):
    """Bind the first resolving strategy to one concrete item in this launch’s menu tree."""
    reasons = []
    for strategy in step["open"]:
        if "shortcut" in strategy:
            shortcut = strategy["shortcut"]
            matches = [r["path"] for r in menu_rows(census)
                       if (r.get("shortcut") or "").casefold() == shortcut["char"].casefold()
                       and r.get("modifiers") == shortcut["mods"]]
            if len(matches) != 1:
                reasons.append(f"{len(matches)} items for shortcut {shortcut}")
                continue
            return {"surface": step["surface"], "settle": step.get("settle", 1.5), "depth": step.get("depth", 10),
                    "open": {"kind": "menu-shortcut", "path": matches[0], "char": shortcut["char"],
                             "mods": shortcut["mods"]}}, ""
        path, why = resolve(strategy, census, labels)
        if path:
            command = {"kind": "menu-path", "path": path}
            if strategy.get("bar"):
                command["identifier"] = strategy["identifier"]
            return {"surface": step["surface"], "settle": step.get("settle", 1.5), "depth": step.get("depth", 10),
                    "open": command}, ""
        reasons.append(why)
    return None, "; ".join(reasons)


def navigation_gaps(doc, plan, source, labels):
    """Match each planned step to its own consecutive rows, including steps sharing a surface."""
    reports = doc.get("steps", [])
    steps = plan["steps"]
    if (not steps or not isinstance(reports, list)
            or [r["id"] for r in reports] != [s["id"] for s in steps]):
        raise ValueError("incomplete navigation report")
    gaps, offset = [], 0
    rows = doc["census"]
    for step, report in zip(steps, reports):
        name = step["id"]
        # Re-resolve the current strategy against the source menu, independently
        # of the report. Two actions can legitimately share a surface.
        target, _ = open_spec(step, source, labels)
        if (report.get("plan") != step or report.get("target") != target or "target" not in report
                or (report["status"] == "UNRESOLVED") != (target is None)
                or report["status"] not in ("UNRESOLVED", "NOT OPENED", "OPENED")):
            raise ValueError(f"changed action or target for {name}")
        count = report["rows"]
        if type(count) is not int or count < 0 or report["surface"] != step["surface"]:
            raise ValueError(f"invalid navigation report for {name}")
        if report["status"] != "UNRESOLVED" and (
                report["restored"] is not True or report["project_untouched"] is not True):
            raise ValueError(f"navigation did not restore {name}")
        if report["status"] != "OPENED" or not count:
            if count:
                raise ValueError(f"unexpected rows for {name}")
            gaps.append(name)
            continue
        batch = rows[offset:offset + count]
        if len(batch) != count or any(row["surface"] != step["surface"] or row["step"] != name
                                      or not row.get("role") or not row.get("path") for row in batch):
            raise ValueError(f"wrong or missing rows for {name}")
        offset += count
    if len(rows) != offset:
        raise ValueError("navigation rows without a step")
    return gaps


def is_census_file(name):
    return str(name).endswith(EXTENSIONS)
