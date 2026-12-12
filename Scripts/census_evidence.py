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
from contextlib import contextmanager
import fcntl
import json
import os
import re

FORMAT = "census-jsonl/1"
EXTENSIONS = (".census.jsonl", ".census.json")
EVIDENCE_NAME = re.compile(r"^(\d{4}-\d{2}-\d{2}(?:\.\d{6})?)-(.+?)-(navigation-free|navigation)\.census\.json(l?)$")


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


class UnhydratedCensus(ValueError):
    """The local checkout has a Git LFS reference instead of the saved reading."""


class DamagedCensus(ValueError):
    """A saved file cannot be decoded as the complete capture that was written."""


def loads(text):
    try:
        return _decode(text)
    except UnhydratedCensus:
        raise
    except (ValueError, KeyError, TypeError) as exc:
        raise DamagedCensus(f"invalid census file: {exc}") from exc


def _decode(text):
    if text.startswith("version https://git-lfs.github.com/spec/"):
        raise UnhydratedCensus("this census evidence is a Git LFS pointer, not the rows: the checkout did not "
                               "fetch LFS (`git lfs pull`, or `lfs: true` on actions/checkout)")
    lines = text.split("\n")
    if lines and lines[-1] == "":
        lines.pop()
    if not lines:
        raise ValueError("empty census file")
    header = json.loads(lines[0])
    if not isinstance(header, dict) or header.get("format") != FORMAT:
        raise ValueError(f"not a {FORMAT} header")
    rows = [json.loads(line) for line in lines[1:]]
    if (type(header.get("rows")) is not int or not isinstance(header.get("host"), dict)
            or not all(isinstance(row, dict) for row in rows)):
        raise ValueError("invalid census host, count or row")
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


PENDING = ".census-pending"


@contextmanager
def capture_lock(obs_dir, *, write=False, filing=False):
    """Readers must see all or none of a filing, including its readback."""
    directory = os.open(obs_dir, os.O_RDONLY | os.O_DIRECTORY)
    try:
        mode = fcntl.LOCK_EX if write else fcntl.LOCK_SH
        fcntl.flock(directory, mode | fcntl.LOCK_NB)
        if not filing and os.path.lexists(os.path.join(obs_dir, PENDING)):
            raise ValueError("interrupted census filing: retry the filing before using its readings")
        yield
    finally:
        os.close(directory)


def observation_records(obs_dir):
    """Fail closed on a failed directory read or unreadable owner."""
    for name in sorted(os.listdir(obs_dir)):
        if name.startswith("20") and name.endswith(".json"):
            path = os.path.join(obs_dir, name)
            with open(path, encoding="utf-8") as handle:
                yield path, json.load(handle)


def owners(obs_dir):
    by_evidence = {}
    for path, record in observation_records(obs_dir):
        for rel in record.get("evidence") or []:
            if is_census_file(rel):
                key = os.path.normpath(os.path.join(obs_dir, rel))
                by_evidence.setdefault(key, []).append((path, record))
    return by_evidence


def complete_capture(path, doc, records, classify):
    """A raw file alone is not proof that its surface records were filed."""
    match = EVIDENCE_NAME.fullmatch(os.path.basename(path))
    if not match:
        raise ValueError(f"wrong capture name: {path}")
    stamp, locale, kind = match.group(1, 2, 3)
    day, _, seq = stamp.partition(".")
    suffix = ("-r" + seq if seq else "") + ("-navigated" if kind == "navigation" else "")
    required = {classify(row, locale) for row in doc["census"]} - {None}
    if (doc["host"]["locale"] != locale or doc.get("kind") != kind
            or {r["surface"] for _, r in records} != required or len(records) != len(required)):
        raise ValueError(f"incomplete capture: {path}")
    for name, record in records:
        rid = f"{day}-{locale}-{record['surface'].replace('.', '-')}{suffix}-census"
        if (record["id"] != rid or record["date"] != day or os.path.basename(name) != rid + ".json"
                or record["evidence"] != ["evidence/" + os.path.basename(path)]):
            raise ValueError(f"wrong census owner: {name}")
        record_rows(record, doc, classify)
    return required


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


def resolve(strategy, census, labels):
    """`(path, why)`: the unique menu path a strategy names in this census, else None and the reason."""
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
            return {"surface": step["surface"], "settle": step.get("settle", 1.5), "depth": step.get("depth", 10),
                    "open": {"kind": "menu-path", "path": path}}, ""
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


def record_rows(record, doc, classify):
    """Return only the rows whose capture and surface support every saved observation."""
    host, surface = record["host"], record["surface"]
    kind = "navigation" if record["id"].endswith("-navigated-census") else "navigation-free"
    rel, = record["evidence"]
    if (doc["host"] != host or doc["kind"] != kind or host.get("binding") == "unknown"
            or not rel.endswith(tuple(f"-{host['locale']}-{kind}{ext}" for ext in EXTENSIONS))):
        raise ValueError("wrong host, locale or capture kind")
    rows = [row for row in doc["census"] if classify(row, host["locale"]) == surface]
    strings = {value for row in rows for field in ("title", "description", "help", "value")
               if (value := row.get(field))}
    ids = {row["identifier"] for row in rows if row.get("identifier")}
    counts, labels, identifiers = record["observations"]
    if (not rows or counts["rows"] != len(rows) or counts["distinct_strings"] != len(strings)
            or counts["distinct_identifiers"] != len(ids) or labels["strings"] != sorted(strings)
            or identifiers["identifiers"] != sorted(ids)):
        raise ValueError(f"rows, strings or identifiers do not match {surface}")
    return rows, strings


def is_census_file(name):
    return str(name).endswith(EXTENSIONS)
