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
import hashlib
import json
import os
from pathlib import Path
import re
import subprocess
import tempfile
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


def readings(path):
    """Exclude planned targets and all other census headers from label observations."""
    doc = load(path)
    # The .census.json suffix predates the row format. An envelope with
    # missing rows is corrupt, never a free-form observation.
    if isinstance(doc, dict) and ("census" in doc or (is_census_file(path) and "steps" in doc)
                                  or doc.get("kind") in ("navigation", "navigation-free")
                                  or doc.get("format") == FORMAT):
        if not isinstance(doc.get("census"), list):
            raise ValueError("missing census rows")
        return doc["census"]
    return doc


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
    if "cancel" in expected:
        expected["cancel"] = dict(expected["cancel"])
        if expected["cancel"].get("role") != "AXButton":
            return None
        controls.append(expected["cancel"])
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


_SURFACES = {"AXWindow", "AXSheet", "AXMenuBar", "AXMenu", "AXAlert", "AXDialog", "AXPopover"}
_CONTENT = {"AXOutline", "AXTable", "AXBrowser"}


def _emitted_reading(row, *, navigation=False):
    """Mirror record() and readSurface(): bare structure is traversed but not recorded."""
    attributes = ("title", "description", "help", "value", "identifier")
    if any(row.get(key) is not None and not isinstance(row[key], str) for key in attributes):
        return False
    return (any(row.get(key) is not None for key in attributes)
            or navigation and row.get("subrole") == "AXSearchField")


def _path_roles(row):
    """Roles actually traversed. A slash in a menu title (e.g. Sub/VCA) is not a step."""
    path = row.get("path")
    if not isinstance(path, str):
        return []
    roles = []
    for component in re.split(r"/(?=AX)", path):
        part = re.fullmatch(r"(AX[A-Za-z0-9_]+)(?:\[[^\]]*\]|\{[^}]*\})?", component)
        if not part:
            return []
        roles.append(part[1])
    return roles if roles[-1] == row.get("role") else []


def publishable_rows(rows):
    """File panels may expose filenames, search terms, paths and previews.

    Keep the verified buttons and option controls. Rebuild paths from roles
    and stable identifiers so a description cannot leak through a path.
    """
    if not rows or rows[0].get("identifier") not in ("open-panel", "save-panel"):
        return rows
    root_keys = ("surface", "step", "role", "subrole", "path", "title", "identifier")
    result = [{key: rows[0][key] for key in root_keys if key in rows[0]}]
    buttons = {"CancelButton", "OKButton", "NewFolderButton", "OptionsButton"}
    for row in rows[1:]:
        role, identifier = row["role"], row.get("identifier")
        resource = isinstance(identifier, str) and re.fullmatch(r"_NS:[0-9]+", identifier)
        if not (role == "AXButton" and identifier in buttons
                or role == "AXRadioButton"
                or role == "AXCheckBox" and resource
                or role == "AXPopUpButton" and (resource or identifier == "where popup")
                or role == "AXTextField" and identifier == "saveAsNameTextField"):
            continue
        roles = _path_roles(row)
        if not roles:
            raise ValueError("invalid file panel control path")
        path = rows[0]["path"] + "/" + "/".join(roles[1:])
        public = {key: row[key] for key in ("surface", "step", "role", "subrole", "enabled") if key in row}
        if identifier in buttons or identifier in ("saveAsNameTextField", "where popup") or resource:
            public["identifier"] = identifier
            path += "{" + identifier + "}"
        public["path"] = path
        if role in ("AXButton", "AXRadioButton", "AXCheckBox") and row.get("title"):
            public["title"] = row["title"]
        if (role == "AXPopUpButton" and identifier == "_NS:317" and row.get("value")
                and row.get("surface") == "project.export"):
            public["value"] = row["value"]
        result.append(public)
    return result


def matched_surface(target, rows, appeared, closed_by, *, fixture=None, published=False):
    """Recheck the actual root, descendant rows and the close action against the resolved plan."""
    expected = target["identity"]
    if not rows or not _emitted_reading(rows[0]):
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
        name, sep, suffix = normalize("NFC", title).rpartition(" - ")
        if (not name or not sep or suffix != normalize("NFC", expected["title_suffix"])
                or fixture_identity(name) != (fixture if fixture is not None else fixture_identity())
                or root.get("fixtureDocument", True) is not True):
            return False
    depth = target.get("depth", 10)
    if type(depth) is not int or not 0 <= depth <= 16 or _path_roles(root) != [role]:
        return False
    for row in rows[1:]:
        roles = _path_roles(row)
        # readSurface records the child at remaining == 0, and the content
        # container itself, but never any descendants of that container.
        if (not roles or not _emitted_reading(row, navigation=True)
                or not row["path"].startswith(path + "/AX") or len(roles) > depth + 2
                or _SURFACES.intersection(roles[1:]) or _CONTENT.intersection(roles[1:-1])):
            return False
    if expected.get("stem_options"):
        popups = [row for row in rows[1:] if row["role"] == "AXPopUpButton"]
        titled = [r.get("identifier") for r in popups if (r.get("title") or "").strip()]
        # Only the published copy has had the destination title removed.
        if len(popups) != 6 or titled != ([] if published else ["where popup"]):
            return False
    controls = ([expected["control"]] if "control" in expected else []) + expected.get("witnesses", [])
    if "cancel" in expected:
        cancel = [row for row in rows[1:] if matches(row, expected["cancel"])]
        if len(cancel) != 1 or any(matches(cancel[0], check) for check in controls):
            return False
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


def fixture_identity(name=None):
    """Bind a project title without storing a new copy of its path or name."""
    if name is None:
        path = os.environ.get("LPM_LOCALE_FIXTURE") or "QualFixtureR11.logicx"
        name = os.path.splitext(os.path.basename(os.path.normpath(path)))[0]
    return hashlib.sha256(normalize("NFC", name).encode("utf-8")).hexdigest()


def _receipt_dir(repo, host):
    # Only the live entry points write here. Never trust a receipt supplied
    # in the capture, the tracked branch, a replay argument or a RESULT line.
    if not current_process(host):
        raise ValueError("missing capture process")
    git = Path(repo).resolve() / ".git"
    if git.is_file():
        git = Path(subprocess.check_output(["git", "-C", repo, "rev-parse", "--absolute-git-dir"],
                                           text=True).strip())
    if git.is_symlink() or not git.is_dir():
        raise ValueError("no local capture history for this worktree")
    return git / "locale-census" / host["process"].split(":")[1]


def _retain(path, text):
    path.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
    with tempfile.NamedTemporaryFile(dir=path.parent) as tmp:
        tmp.write(text.encode("utf-8"))
        tmp.flush()
        try:
            os.link(tmp.name, path)
        except FileExistsError:
            if path.read_bytes() != text.encode("utf-8"):
                raise ValueError("conflicting capture for this Logic launch")


def _digest(doc):
    return hashlib.sha256(dumps(doc).encode("utf-8")).hexdigest()


def retain_live_menu(repo, doc):
    """Called only after the Swift image check and observed menu language agree."""
    verify_menu_source(doc)
    folder = _receipt_dir(repo, doc["host"])
    _retain(folder / "launch", json.dumps(doc["host"], sort_keys=True))
    _retain(folder / (_digest(doc) + ".menu"), dumps(doc))


def retained_menu(repo, doc, key=None):
    folder = _receipt_dir(repo, doc["host"])
    if key is None:
        key = _digest(doc)
    if not re.fullmatch("[0-9a-f]{64}", key):
        raise ValueError("invalid source menu identity")
    try:
        host = json.loads((folder / "launch").read_text(encoding="utf-8"))
        menu = loads((folder / (key + ".menu")).read_text(encoding="utf-8"))
    except FileNotFoundError as error:
        raise ValueError("no trusted live menu capture") from error
    if doc["host"] != host or menu["host"] != host or _digest(menu) != key:
        raise ValueError("changed menu, locale or capture process")
    verify_menu_source(menu)
    return menu


def retain_live_navigation(repo, doc, menu, labels):
    """Pin the pre-regeneration inputs independently of the public report."""
    if doc.get("kind") != "navigation" or menu["host"] != doc["host"]:
        raise ValueError("navigation does not belong to the verified menu")
    retained_menu(repo, menu)
    context = {"menu": _digest(menu), "projection": labels, "fixture": fixture_identity()}
    _retain(_receipt_dir(repo, doc["host"]) / (_digest(doc) + ".navigation"),
            json.dumps(context, sort_keys=True, separators=(",", ":")))


def capture_context(repo, doc):
    path = _receipt_dir(repo, doc["host"]) / (_digest(doc) + ".navigation")
    try:
        context = json.loads(path.read_text(encoding="utf-8"))
    except FileNotFoundError as error:
        raise ValueError("no trusted live navigation capture") from error
    return retained_menu(repo, doc, context["menu"]), context["projection"], context["fixture"]


def current_process(host):
    """Legacy evidence remains readable but cannot establish a new pair of live captures."""
    return (host.get("app") == "Logic Pro"
            and re.fullmatch(r"vnode-v1:[0-9a-f]{64}", str(host.get("process", ""))) is not None)


def verify_menu_source(doc):
    """The raw, read-only tree cannot include rows reached through another screen."""
    if "steps" in doc or doc.get("kind", "navigation-free") != "navigation-free":
        raise ValueError("navigation in a menu reading")
    rows = doc.get("census")
    if (not isinstance(rows, list) or any(not isinstance(r, dict) for r in rows)
            or {r.get("surface") for r in rows} != {"arrange.menus", "arrange.window"}):
        raise ValueError("expected both read-only inventories")
    for row in rows:
        roles = _path_roles(row)
        if "step" in row or not roles or not _emitted_reading(row):
            raise ValueError("a read-only row has the wrong source")
        if row["surface"] == "arrange.menus":
            # Bar item plus walkMenu depths 0 through 6.
            if (roles[:2] != ["AXMenuBar", "AXMenuBarItem"] or len(roles) > 9
                    or any(role != ("AXMenu", "AXMenuItem")[i % 2] for i, role in enumerate(roles[2:]))):
                raise ValueError("unexpected surface in the menu tree")
        elif roles[0] != "AXWindow" or len(roles) > 10 or _SURFACES.intersection(roles[1:]):
            # walkWindow records the children at depths 0 through 8.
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


def verify_capture(repo, doc, plan):
    """A refiling replays the captured menu and projection, never a newer reading."""
    menu, labels, fixture = capture_context(repo, doc)
    requested = {report["id"] for report in doc["steps"]}
    selected = dict(plan, steps=[s for s in plan["steps"] if s["id"] in requested])
    return navigation_gaps(doc, selected, menu, labels, fixture=fixture)


def navigation_gaps(doc, plan, source, labels, *, fixture=None):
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
        if publishable_rows(batch) != batch:
            raise ValueError(f"private file panel content for {name}")
        if not matched_surface(target, batch, report.get("appeared"), report.get("closed_by"),
                               fixture=fixture, published=True):
            raise ValueError(f"unexpected surface or close action for {name}")
        offset += count
    if len(rows) != offset:
        raise ValueError("navigation rows without a step")
    return gaps


def is_census_file(name):
    return str(name).endswith(EXTENSIONS)
