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
    dumps(doc)             the JSONL text of a census document
    EXTENSIONS             the suffixes that name census evidence
"""
import json
import os
import re
from unicodedata import normalize

FORMAT = "census-jsonl/1"
EXTENSIONS = (".census.jsonl", ".census.json")


def dumps(doc):
    """The census document as JSONL text: header line, then one line per row, trailing newline."""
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
    return [m.group(2) for m in re.finditer(r"(?:^|/)(AX[A-Za-z]+)\[(.*?)\](?=/AX|$)", path)
            if m.group(1) in ("AXMenuBarItem", "AXMenuItem")]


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


def resolve(strategy, census, labels, menu_titles=None):
    """`(path, why)`: the unique menu path a strategy names in this census, else None and the reason."""
    if strategy.get("under") == "bounceMenuItem":
        return measured_menu_path(strategy, census, labels)
    rows = [r for r in menu_rows(census)
            if r.get("identifier") not in ("makeKeyAndOrderFront:", "_openRecentDocument:")
            and ("identifier" not in strategy or r.get("identifier") == strategy["identifier"])]
    if "identifier" in strategy and "label" not in strategy:
        hits = [r["path"] for r in rows]
    elif "label" in strategy:
        name = strategy["label"]
        titles_by_locale = (menu_titles or {}).get(name)
        if titles_by_locale is not None:
            title = titles_by_locale.get(census["host"]["locale"])
            wanted = {fold(title)} if title else set()
        else:
            wanted = label_strings(labels, name)
        if not wanted:
            return None, f"no label set named {strategy['label']}"
        parents = label_strings(labels, strategy["under"]) if strategy.get("under") else None
        hits = []
        for r in rows:
            titles = _titles(r["path"])
            if not titles or r.get("title") is not None and titles[-1] != r["title"]:
                continue
            leaf = fold(titles[-1])
            if leaf not in wanted and not (strategy.get("contains") and any(t in leaf for t in wanted)):
                continue
            if parents is not None and (len(titles) < 2 or fold(titles[-2]) not in parents):
                continue
            if strategy.get("bar") and (len(titles) != 3 or fold(titles[0]) not in label_strings(labels, strategy["bar"])):
                continue
            hits.append(r["path"])
    else:
        return None, "a strategy names a label, an identifier or a shortcut"
    if len(hits) == 1:
        return hits[0], ""
    return None, f"{len(hits)} menu items match {json.dumps(strategy, ensure_ascii=False)}"


def surface_identity(step, census, labels):
    """Resolve the expected window and controls in the observed language before pressing."""
    locale = census["host"]["locale"]

    def text(key):
        entry = labels.get("labels", {}).get(key, {})
        candidates = {s for s, data in entry.get("provenance", {}).items() if data.get("locale") == locale}
        if (entry.get("coverage", {}).get(locale) == "measured"
                and entry.get("coverage_records", {}).get(locale) and entry.get("canonical")):
            candidates.add(entry["canonical"])
        source = entry.get("coverage_derived", {}).get(locale)
        if source and len(parts := source.split(":", 3)) == 4:
            candidates.add(parts[-1])
        if len(candidates) == 1:
            value = candidates.pop()
            if value and value in [entry.get("canonical"), *entry.get("variants", [])]:
                return value
        return None

    expected = dict(step.get("identity") or {})
    if expected.get("role") not in ("AXWindow", "AXSheet") or not isinstance(expected.get("subrole"), str):
        return None
    controls = []
    if "control" in expected:
        expected["control"] = dict(expected["control"])
        controls.append(expected["control"])
    if "witnesses" in expected:
        expected["witnesses"] = [dict(w) for w in expected["witnesses"]]
        controls.extend(expected["witnesses"])
    for control in controls:
        if not control.get("role") or not any(control.get(k) for k in ("title", "identifier", "subrole", "value")):
            return None
    for pattern in [expected, *controls]:
        for field in ("title", "description", "title_suffix", "title_prefix", "value"):
            if field in pattern:
                pattern[field] = text(pattern[field])
                if not pattern[field]:
                    return None
    if not (expected.get("title") or expected.get("description") or expected.get("title_suffix")
            or (expected.get("identifier") or expected.get("title_prefix")) and expected.get("control")):
        return None
    return expected


def matched_surface(target, rows, appeared, closed_by):
    """Recheck the actual root, descendant rows and the close action against the resolved plan."""
    expected = target["identity"]
    if not rows:
        return False
    root = rows[0]
    key = {k: root.get(k) or "" for k in ("role", "subrole", "title")}
    role, title = key["role"], key["title"]
    path = role + (f"[{title}]" if title else "")
    if (appeared != [key] or root["path"] != path or key["subrole"] != expected["subrole"]
            or closed_by not in ([f"{method}({role})"] for method in ("AXCancelButton", "CancelButton", "AXCloseButton"))):
        return False

    panel = root.get("identifier") in ("save-panel", "open-panel")
    if panel and closed_by == [f"AXCloseButton({role})"]:
        return False
    if closed_by == [f"CancelButton({role})"]:
        buttons = [r for r in rows[1:] if r.get("identifier") == "CancelButton"]
        if (not panel or len(buttons) != 1 or buttons[0]["role"] != "AXButton"
                or buttons[0].get("enabled") is not True):
            return False

    def matches(row, pattern):
        return all(normalize("NFC", row.get(field) or "") == normalize("NFC", pattern[field])
                   for field in ("role", "subrole", "title", "description", "identifier", "value") if field in pattern)

    if not matches(root, expected):
        return False
    if "title_prefix" in expected:
        prefix = normalize("NFC", expected["title_prefix"])
        if title != prefix and not normalize("NFC", title).startswith(prefix + " – "):
            return False
    if "title_suffix" in expected:
        fixture = os.path.basename(os.environ.get("LPM_LOCALE_FIXTURE") or "QualFixtureR11.logicx")
        expected_title = os.path.splitext(fixture)[0] + " - " + expected["title_suffix"]
        if (normalize("NFC", title) != normalize("NFC", expected_title)
                or root.get("fixtureDocument", True) is not True):
            return False
    nested = {"AXWindow", "AXSheet", "AXMenu", "AXAlert", "AXDialog", "AXPopover"}
    for row in rows[1:]:
        if (row["role"] in nested or not row["path"].startswith(path + "/AX")
                or any(part in nested for part in re.findall(r"/(AX[A-Za-z]+)", row["path"][len(path):]))):
            return False
    if expected.get("stem_options"):
        popups = [row for row in rows[1:] if row["role"] == "AXPopUpButton"]
        if len(popups) != 6 or [r.get("identifier") for r in popups if (r.get("title") or "").strip()] != ["where popup"]:
            return False
    controls = ([expected["control"]] if "control" in expected else []) + expected.get("witnesses", [])
    return all(type(control.get("count", 1)) is int and control.get("count", 1) > 0
               and sum(matches(row, control) for row in rows[1:]) == control.get("count", 1) for control in controls)


def open_spec(step, census, labels, menu_titles=None):
    """Bind the first resolving strategy to one concrete item in this launch’s menu tree."""
    expected = surface_identity(step, census, labels)
    if expected is None:
        return None, "no unique surface identity for this locale"
    spec = {"surface": step["surface"], "identity": expected, "settle": step.get("settle", 1.5),
            "depth": step.get("depth", 10)}
    reasons = []
    for strategy in step["open"]:
        path, why = resolve(strategy, census, labels, menu_titles)
        if not path:
            reasons.append(why)
            continue
        if "shortcut" in strategy:
            shortcut = strategy["shortcut"]
            matches = [r["path"] for r in menu_rows(census)
                       if (r.get("shortcut") or "").casefold() == shortcut["char"].casefold()
                       and r.get("modifiers") == shortcut["mods"]]
            if matches != [path]:
                reasons.append(f"shortcut does not uniquely name the expected menu item: {shortcut}")
                continue
            command = {"kind": "menu-shortcut", "path": path, "char": shortcut["char"], "mods": shortcut["mods"]}
        else:
            command = {"kind": "menu-path", "path": path}
        if "identifier" in strategy:
            command["identifier"] = strategy["identifier"]
        if strategy.get("pick"):
            command["pick"] = True
        return {**spec, "open": command}, ""
    return None, "; ".join(reasons)


def current_process(host):
    """Legacy evidence remains readable but cannot establish a new pair of live captures."""
    return (host.get("app") == "Logic Pro"
            and re.fullmatch(r"vnode-v1:[0-9a-f]{64}", str(host.get("process", ""))) is not None)


def verify_menu_source(doc):
    """The raw, read-only tree cannot include rows reached through another screen."""
    if "steps" in doc or doc.get("kind", "navigation-free") != "navigation-free":
        raise ValueError("navigation in a menu reading")
    for row in doc["census"]:
        root = {"arrange.menus": "AXMenuBar", "arrange.window": "AXWindow"}.get(row.get("surface"))
        path, role = row["path"], row["role"]
        if (not root or "step" in row or not re.fullmatch("AX[a-zA-Z0-9_]+", role)
                or not re.match(root + r"(?=$|[/{\[])", path)):
            raise ValueError("a read-only row has the wrong source")
        if root == "AXWindow" and (
                (role in {"AXWindow", "AXSheet", "AXAlert", "AXDialog", "AXPopover", "AXMenu"}
                 and (role != "AXWindow" or "/AX" in path))
                or re.search(r"/AX(?:Window|Sheet|Alert|Dialog|Popover|Menu)(?=$|[/{\[])", path)):
            raise ValueError("unexpected surface in a read-only census")


def latest_menu(repo, locale, declared):
    """The latest navigation-free capture of one locale on the exact release."""
    directory = os.path.join(repo, "docs", "observations", "evidence")
    if not os.path.isdir(directory):
        return None
    for name in sorted(os.listdir(directory), reverse=True):
        if not name.endswith(tuple(f"-{locale}-navigation-free{ext}" for ext in EXTENSIONS)):
            continue
        doc = load(os.path.join(directory, name))
        host = doc["host"]
        if (host.get("locale") == locale and doc.get("kind") == "navigation-free"
                and all(host.get(axis) == declared[axis] for axis in ("version", "build"))):
            return doc
    return None


def verify_capture(repo, doc, plan, labels):
    """Live files and replayed files must prove the same steps before acquiring a record."""
    host = doc["host"]
    if not current_process(host):
        raise ValueError("missing capture process")
    menu = latest_menu(repo, host["locale"], host)
    if (not menu or menu["host"] != host
            or not {"arrange.menus", "arrange.window"} <= {r["surface"] for r in menu["census"]}):
        raise ValueError("no matching menu and project capture")
    verify_menu_source(menu)
    requested = {report["id"] for report in doc["steps"]}
    selected = dict(plan, steps=[s for s in plan["steps"] if s["id"] in requested])
    return navigation_gaps(doc, selected, menu, labels)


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
        target, _ = open_spec(step, source, labels, plan.get("menu_titles"))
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
        if not matched_surface(target, batch, report.get("appeared"), report.get("closed_by")):
            raise ValueError(f"unexpected surface or close action for {name}")
        offset += count
    if len(rows) != offset:
        raise ValueError("navigation rows without a step")
    return gaps


def is_census_file(name):
    return str(name).endswith(EXTENSIONS)
