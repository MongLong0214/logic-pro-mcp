#!/usr/bin/env python3
"""The offline half of a locale campaign: census -> evidence file -> one record per surface.

    python3 locale-campaign-records.py <census.json> <repo> [--write]

Reads a census produced by locale-census, classifies its rows into the surfaces SURFACES.md names,
writes the census under docs/observations/evidence/ and one observation record per surface that
cites it. The records are shaped to satisfy check-observation-records.py: a generated host block,
a runnable reverify command, non-empty observations and limits, and a conclusion whose numbers are
all present in the observations. Without --write it prints what it would write.

The live campaign verifies the application and the disposable project. A menu preview can
classify rows offline. Publication and navigation replay require the original worktree's
capture history.
"""
import datetime
import fcntl
import functools
import importlib.util
import json
import os
import re
import shlex
import sys
import tempfile
from pathlib import Path

HERE = os.path.dirname(os.path.abspath(__file__))

# WHICH SURFACE A CENSUS ROW BELONGS TO is decided by the main-window AREA its path passes through.
#
# The area names are Apple's strings, per locale, read from the row each comes from and committed in
# docs/locale/census-areas.json (`census_areas.py --write`): `Control Bar` / `Barra de controles` /
# `控制列`, and the Tracks area's four children composed from `%@ header`, `%@ contents`, `%@ legend`
# and `%@ time ruler` (`Cabecera de Pistas`, `En-tête Pistes`). This used to be a list of spellings
# typed after reading a census in en, ko, ja and de -- which left 526 to 537 rows unfiled in each of
# the other six locales, and would have left every future locale the same way.
#
# The AX tree has the same SHAPE in every locale (measured on all ten censuses of 2026-11-17/18), so
# the rules below are about the tree and only the names are localised:
#
#   AXToolbar|AXGroup[<Control Bar>] and its Transport Display      -> arrange.transport
#   AXGroup[<Mixer>] and a strip's AXLayoutArea[<Mixer>] in the
#       Inspector                                                   -> mixer.channel_strips
#   the rest of AXGroup[<Inspector>]                                -> inspector.channel_strip
#   AXGroup[<Library>]                                              -> library.patches
#   AXGroup[<Event>] and its Event / Marker / Tempo / Signature tabs -> editor.event_list
#   AXGroup[<Tracks>]:  its `contents` and `time ruler` children    -> arrange.regions
#                       its `header` and `legend` children          -> arrange.track_headers
#                       its own controls (snap, zoom, folders)      -> arrange.area_controls
#
# More specific first: a path passes through `AXGroup[Tracks]` on its way to `AXGroup[Tracks header]`,
# and through `AXToolbar[Control Bar]` on its way to `AXCheckBox[Mixer]`, which is a transport control.
# A row no rule places stays unplaced and is counted in its record's `limits`: the window itself, three
# bare buttons and one image have no area to be filed under.
#
# The probe names an element by its description cut to 28 characters (`locale-census.swift`), so an
# area whose name is longer is matched on its first 28.
PROBE_NAME_LIMIT = 28

#: (surface, areas whose bracketed name in the path files a row under it), most specific first.
AREA_RULES = [
    ("arrange.transport",     ("control_bar", "transport_display", "playhead_position")),
    ("arrange.regions",       ("contents", "time_ruler")),
    ("arrange.track_headers", ("header", "legend")),
    ("mixer.channel_strips",  ("mixer",)),
    ("library.patches",       ("library",)),
    ("editor.event_list",     ("event", "marker", "tempo", "signature")),
    ("inspector.channel_strip", ("inspector",)),
    ("arrange.area_controls", ("tracks",)),
]


def _areas():
    path = os.path.join(HERE, "census_areas.py")
    spec = importlib.util.spec_from_file_location("census_areas_for_records", path)
    module = importlib.util.module_from_spec(spec)
    sys.modules[spec.name] = module
    spec.loader.exec_module(module)
    return module


_AREAS = _areas()


def _fold(text):
    return text.replace("\u00a0", " ").casefold()


def _segments(path):
    """The bracketed names along a census path, folded: `AXGroup[Tracks]` -> `tracks`."""
    return [_fold(name) for _role, name in _EVIDENCE.path_components(path) if name]


def _names_for(locale):
    """`{area: [folded names]}` the committed table gives `locale`, or every locale's when it is None."""
    return {area: [_fold(n[:PROBE_NAME_LIMIT]) for n in found]
            for area, found in _AREAS.names(locale).items()}


# The unversioned JSON archive was written by the schema-2 classifier at a5ea8674b.
# Preserve its ordered substring semantics only when reconstructing that format.
_ARCHIVE_AREAS = (
    ("arrange.transport", ("{Transport}", "[컨트롤 막대", "[Control Bar", "[LCD",
                           "[コントロールバー", "[Steuerungsleiste")),
    ("mixer.channel_strips", ("[왼쪽 인스펙터 채널 스트립", "[오른쪽 인스펙터 채널 스트립",
                               "[Left Inspector", "[Right Inspector", "[믹서", "[Mixer", "[ミキサー")),
    ("library.patches", ("[라이브러리", "[Library", "[ライブラリ", "[Bibliothek")),
    ("arrange.regions", ("[트랙 콘텐츠", "[Track Content", "[Tracks contents", "[トラックコンテンツ", "[Spuren enthält")),
    ("arrange.track_headers", ("[트랙 헤더", "[Track Header", "[트랙 헤더 목록", "’ 트랙]", "' Track]", "[トラックヘッダ")),
)


def classify(row, locale=None, *, archive=False):
    """The taxonomy surface a census row belongs to, or None when no rule places it."""
    if row["surface"] == "arrange.menus":
        return "arrange.menus"
    if row["surface"] not in ("arrange.window",):
        # A row read by a navigation census (nav-census.py) was read INSIDE a surface its step named, and
        # carries it. The area rules below are about where a row sits in the main window's tree.
        return row["surface"]
    if archive:
        for surface, markers in _ARCHIVE_AREAS:
            if any(marker in row["path"] for marker in markers):
                return surface
    else:
        names = _names_for(locale)
        segments = _segments(row["path"])
        for surface, areas in AREA_RULES:
            wanted = {name for area in areas for name in names.get(area, ())}
            if any(seg in wanted for seg in segments):
                return surface
    # A row outside every named area still says what it is in its help text. Kept for the censuses
    # taken before 13.0, where regions and headers sat under differently named containers.
    help_ = row.get("help") or ""
    if "리전" in help_ or "region" in help_.lower():
        return "arrange.regions"
    if ("트랙 헤더" in help_ or "track header" in help_.lower()
            or "spur-header" in help_.lower()):
        return "arrange.track_headers"
    return None


def _module(name):
    """A sibling of this directory's parent: `Scripts/<name>.py`, loaded by path."""
    spec = importlib.util.spec_from_file_location(
        f"{name}_for_records", os.path.join(os.path.dirname(HERE), f"{name}.py"))
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


_EVIDENCE = _module("census_evidence")


def is_window_frame(row):
    """Whether a row sits at the window's own level: its title, close/minimise/zoom buttons, proxy icon.

    AppKit draws these (and two unnamed containers hold the areas), they sit directly under `AXWindow`
    with no area between, and the only Logic content they carry is the project name. No surface is true
    of them, so they are counted as window-level rows in a record's `limits` instead of being filed or
    being lumped in with rows a rule failed to place.
    """
    found = _EVIDENCE.path_components(row["path"])
    return (bool(found) and found[0][0] == "AXWindow" and len(found) <= 3
            and not any(name for _role, name in found[1:]))


def missing_release(host):
    """Why this host block cannot say which Logic the census was read on, or None when it can.

    A record that does not name its Logic version AND build is a reading of an unknown release, and the
    ledger counts a reading by the release it describes. Refused here, at the source, rather than filed
    and caught later: `?` is what the probe writes when it cannot read the application's Info.plist.
    """
    if (host or {}).get("app") != "Logic Pro":
        return "the reading does not identify Logic Pro"
    for axis in ("version", "build"):
        value = str((host or {}).get(axis) or "").strip()
        if value in ("", "?", "unknown"):
            return f"the census host carries no Logic {axis} ({value or 'empty'!r})"
    return None


def verify_capture(repo, census):
    kind = census.get("kind", "navigation-free")
    evidence = _EVIDENCE
    if not evidence.current_process(census["host"]):
        raise ValueError("cannot establish the launch of the installed Logic Pro")
    if kind == "navigation-free":
        evidence.retained_menu(repo, census)
        return []
    if kind != "navigation":
        raise ValueError("unknown census kind")
    with open(os.path.join(HERE, "nav-plan.json"), encoding="utf-8") as plan:
        return evidence.verify_capture(repo, census, json.load(plan))


METHOD_NAVIGATED = (
    "Navigated and restored. For each surface the plan names, one menu item or one element was pressed "
    "(found by a label set's own strings, a menu identifier or a key equivalent -- never by a coordinate), "
    "the window or sheet or menu that appeared was read to depth 10, and it was closed through its own "
    "cancel or close button. The window set and the project's modification time were read before and after "
    "each step and had to be equal. Each element with any string became one row of the evidence file."
)

# --------------------------------------------------------------------------------------------------
# THE CANON AXIS
# --------------------------------------------------------------------------------------------------
# A record joining the tree states facts about Logic, so `check-canon-citations.py` wants each of them
# CITED to Apple's bytes or PROVED absent from them (docs/canon/README.md). A census record states
# nothing but strings, so the generator accounts for every distinct string it files:
#
#   ships        a whole value of some pinned corpus      -> a `logic-canon://<source>/<locale>#value`
#                                                            citation carrying the string verbatim
#   absent       a value of no corpus and no near miss    -> one `canon_absent` proof over every corpus
#                                                            the manifest pins (project content, numbers)
#   near miss    absent as bytes, but a shipped label     -> filed under neither: a proof would be
#                folds to it (a colon, an ellipsis)          refused, and the shipped spelling is not
#                                                            something this census read. Named in `limits`
#   unconfirmed  its 32-bit prefix is in a corpus and no  -> REFUSED. Whether it ships is a string
#                string comparison is pinned                 comparison on a machine with Logic, and the
#                                                            generator does not guess it
#
# The citations are pinned by `Scripts/logic_canon.py build`, which reads the citations out of the
# records, and the unconfirmed ones are settled by `logic_canon.py confirm --stdin-json`. Neither runs here.

def _load_canon():
    path = os.path.join(os.path.dirname(os.path.dirname(HERE)), "Scripts", "logic_canon.py")
    spec = importlib.util.spec_from_file_location("logic_canon_for_census_records", path)
    module = importlib.util.module_from_spec(spec)
    sys.modules[spec.name] = module  # dataclass-style modules want to find themselves
    spec.loader.exec_module(module)
    return module


def _locale_preference(host_locale):
    """Corpus locales to cite from, best first, for a census taken in `host_locale`."""
    full = host_locale.replace("-", "_")
    return [full, full.split("_")[0], "en", "-"]


def account_for_strings(strings, host_locale, canon):
    """Sort every string into citations, absences, near misses and unconfirmed ones.

    Returns `(citations, absent, near, unconfirmed, corpora)`. `citations` is `[(ref, string)]` in
    string order. Everything is decided from the committed canon (`canon.presence`), so it runs with
    no Logic; a string the committed canon cannot decide comes back in `unconfirmed`.
    """
    manifest = canon.load_manifest()
    corpora = sorted((source, locale) for source, block in (manifest.get("sources") or {}).items()
                     for locale in (block.get("locales") or []))
    prefer = _locale_preference(host_locale)
    citations, absent, near, unconfirmed = [], [], [], []
    for text in strings:
        # An ASCII string is cited from English: the host locale's file may hold it only as the
        # untranslated English copy, which `check-canon-citations` refuses as "not localized".
        order = (["en"] + [p for p in prefer if p != "en"]) if text.isascii() else prefer
        rank = {locale: i for i, locale in enumerate(order)}
        verdicts = [(source, locale, canon.presence(source, locale, text)) for source, locale in corpora]
        shipped = [(rank.get(locale, len(order)), locale, source)
                   for source, locale, verdict in verdicts if verdict == canon.SHIPS]
        if shipped:
            _rank, locale, source = min(shipped)
            # Joined, not one f-string: `build` scans every file under Scripts/ for the scheme, and a
            # braced scheme literal here is read as a malformed citation.
            citations.append(("logic-canon://" + f"{source}/{locale}#value", text))
        elif any(verdict == canon.UNCONFIRMED for _s, _l, verdict in verdicts):
            unconfirmed.append(text)
        elif any(canon.differs_only_by_decoration(source, locale, text) for source, locale in corpora):
            near.append(text)
        else:
            absent.append(text)
    return citations, absent, near, unconfirmed, corpora


def canon_blocks(strings, host_locale, canon):
    """`(fields, near, unconfirmed)`: the record keys that carry the canon axis, ready to merge."""
    citations, absent, near, unconfirmed, corpora = account_for_strings(strings, host_locale, canon)
    fields = {"canon_groups": _module("canon_groups").group([
        {"ref": ref, "value": text,
         "used_for": "a label this surface exposes to AX, read verbatim from the census; cited so the "
                     "string is Apple's and not one that was typed",
         "binding": {"kind": "record"}}
        for ref, text in citations])}
    if absent:
        fields["canon_absent"] = [{
            "claim": f"{len(absent)} strings this surface exposes are a whole value of no corpus the "
                     f"canon pins, and no shipped label folds to them",
            "strings": absent,
            "searched": [{"source": source, "locale": locale} for source, locale in corpora],
            "why_runtime": "Apple's bytes hold none of them, so the only route to each is the census "
                           "reading itself: they are project content, numbers and runtime text",
        }]
    return fields, near, unconfirmed


def unconfirmed_path(repo, date, locale, kind="navigation-free"):
    """Where a refused census leaves the strings it could not place: beside the census it would file.

    Deterministic, so the operator (or a rule-following runner) can run the printed command, and the
    next run of the same census on the same day finds and replaces the same file.
    """
    return os.path.join(repo, "docs", "observations", "evidence",
                        f"{date}-{locale}-{kind}.unconfirmed.jsonl")


def write_unconfirmed(repo, date, locale, texts, kind="navigation-free"):
    """Write the unplaced strings for `logic_canon.py confirm --stdin-json`; return `(path, command)`.

    The file is JSON Lines, one JSON string per line, so a string carrying a line break, a quote or a
    backslash travels intact and the command has no quoted argument to get wrong: it is plain POSIX sh
    (dash on Linux, sh on macOS), with only the two absolute paths quoted by `shlex.quote`.
    """
    path = unconfirmed_path(repo, date, locale, kind)
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "w", encoding="utf-8", newline="\n") as handle:
        handle.writelines(f"{json.dumps(t, ensure_ascii=False)}\n" for t in sorted(set(texts)))
    tool = os.path.join(repo, "Scripts", "logic_canon.py")
    command = " ".join(["python3", shlex.quote(tool), "confirm", "--stdin-json", "<", shlex.quote(path)])
    return path, command


def _publish(directory, evidence, records, census):
    """Publish an immutable set. A second same-day capture cannot replace any member."""
    directory = Path(directory)
    compact = _module("compact_json")
    files = {directory / (rid + ".json"): compact.dumps(record, 2).encode() for rid, record in records.items()}
    # Install evidence last. A partial write cannot validate any of its dependants.
    files[directory / evidence] = _EVIDENCE.dumps(census).encode()
    (directory / "evidence").mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix=".census-", dir=directory) as scratch:
        staged = {}
        for index, (path, contents) in enumerate(files.items()):
            part = Path(scratch) / str(index)
            part.write_bytes(contents)
            staged[path] = part
        # Concurrent ingests of the same worktree must not adopt one another's
        # partially installed files. The directory lock leaves no lock file.
        fd = os.open(directory, os.O_RDONLY)
        try:
            fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
            for path, contents in files.items():
                if path.is_symlink() or (path.exists() and path.read_bytes() != contents):
                    raise ValueError(f"refusing to replace {path.name} with another measurement")
            for path in directory.glob("*-census.json"):
                if path not in files and evidence in json.loads(path.read_text(encoding="utf-8")).get("evidence", []):
                    raise ValueError(f"unmatched census record {path.name}")
            try:
                for path, part in staged.items():
                    if not path.exists():
                        os.link(part, path)
            except BaseException:
                # A link can succeed just before the interrupt. Only remove
                # files still sharing the inode we staged for this attempt.
                for path, part in reversed(list(staged.items())):
                    if path.exists() and part.samefile(path):
                        path.unlink()
                raise
        finally:
            os.close(fd)


def group_rows(census, *, archive=False):
    """Route once by the same surface rules for filing, label binding and drift publication."""
    buckets, unclassified, frame = {}, 0, 0
    for row in census["census"]:
        surface = classify(row, census["host"]["locale"], archive=archive)
        if surface:
            buckets.setdefault(surface, []).append(row)
        elif is_window_frame(row):
            frame += 1
        else:
            unclassified += 1
    return buckets, unclassified, frame


def observations(surface, rows):
    strings = sorted({v for r in rows for k in ("title", "description", "help", "value") if (v := r.get(k))})
    identifiers = sorted({r["identifier"] for r in rows if r.get("identifier")})
    return [
        {"what": f"rows on {surface}", "rows": len(rows),
         "distinct_strings": len(strings), "distinct_identifiers": len(identifiers)},
        {"what": "the strings, verbatim", "strings": strings},
        {"what": "identifiers seen", "identifiers": identifiers},
    ]


def record_id(date, locale, surface, kind):
    return f"{date}-{locale}-{surface.replace('.', '-')}-{'navigated-' if kind == 'navigation' else ''}census"


def _binding(census, rel):
    """Reconstruct every admissible record from the capture. Summaries never supply readings."""
    host = census["host"]
    locale = host["locale"]
    kind = census.get("kind") or "navigation-free"
    date = census["capture"]["date"] if "capture" in census else rel.split("/")[1][:10]
    datetime.date.fromisoformat(date)
    stem = f"evidence/{date}-{locale}-{kind}"
    if kind not in ("navigation-free", "navigation") or rel not in (stem + ext for ext in _EVIDENCE.EXTENSIONS):
        raise ValueError("wrong census filename or kind")
    archive = rel.endswith(".census.json") and "kind" not in census and "capture" not in census
    return {
        record_id(date, locale, surface, kind):
        (dict(id=record_id(date, locale, surface, kind), date=date, surface=surface, host=host,
              schema=2 if archive else 3, evidence=[rel], observations=observations(surface, rows)), rows)
        for surface, rows in group_rows(census, archive=archive)[0].items()
    }


def _matches(record, expected):
    # Keep booleans and floating point values distinct from integer counts.
    return json.dumps({k: record[k] for k in expected}, sort_keys=True) == json.dumps(expected, sort_keys=True)


def verify_records(census, rel, records):
    """A drift gate publishes exactly the records its verified capture produced."""
    expected = _binding(census, rel)
    return records.keys() == expected.keys() and all(
        _matches(records[key], binding) for key, (binding, _) in expected.items())


@functools.lru_cache(maxsize=32)
def _read_binding(path, rel, signature):
    return _binding(_EVIDENCE.load(path), rel)


def generated_rows(record, directory):
    """None selects hand-written observations. A broken generated record has no sightings."""
    refs = record.get("evidence") or []
    # Reserve the writer's ID shape even when someone strips the evidence and
    # replaces every summary. A descriptive probe name can also end in "-census".
    named = re.fullmatch(r"\d{4}-\d\d-\d\d-[a-z]{2}-[A-Z]{2}-[a-z_]+-[a-z_]+-(?:navigated-)?census",
                         str(record.get("id", "")))
    if not (named or any(isinstance(ref, str) and (ref.endswith(".census.jsonl")
                or ref.endswith(("-navigation.census.json", "-navigation-free.census.json"))) for ref in refs)
            or any(isinstance(o, dict) and str(o.get("what", "")).startswith("rows on ")
                   for o in record.get("observations") or [])):
        return None
    try:
        rel, = refs
        path = Path(directory, rel).resolve()
        if path.parent != Path(directory, "evidence").resolve() or path.name != rel.removeprefix("evidence/"):
            return ()
        st = path.stat()
        signature = (st.st_dev, st.st_ino, st.st_size, st.st_mtime_ns, st.st_ctime_ns)
        expected, rows = _read_binding(path, rel, signature)[record["id"]]
        if _matches(record, expected):
            return rows
    except (OSError, ValueError, KeyError, IndexError, TypeError, AttributeError):
        pass
    return ()


def main(census_path, repo, write, date=None, canon=None):
    census = json.loads(Path(census_path).read_text(encoding="utf-8"))
    host = census["host"]
    locale = host["locale"]
    if locale == "unknown":
        print("census locale is unknown — refusing to file records that cannot say what they are true of")
        return 2
    why = missing_release(host)
    if why:
        print(f"{why} — refusing to file records that cannot say which Logic they are true of")
        return 2
    try:
        if write or census.get("kind", "navigation-free") != "navigation-free":
            verify_capture(repo, census)
            measured = census["capture"]["date"]
            if date is not None and date != measured:
                raise ValueError("filing date differs from the measurement")
            date = measured
        else:
            _EVIDENCE.verify_menu_source(census)
    except (OSError, KeyError, ValueError, TypeError, AttributeError) as error:
        print(f"REFUSED: cannot verify the census before filing: {error}")
        return 1
    date = date or datetime.date.today().isoformat()
    obs_dir = os.path.join(repo, "docs", "observations")
    #: `navigation-free` (menus and the main window, read without pressing anything) or `navigation`
    #: (surfaces opened by nav-census.py, read, and closed again). The kind names the evidence file, the
    #: record ids, the method the record states and the command that re-reads it.
    kind = census.get("kind") or "navigation-free"
    ev_rel = f"evidence/{date}-{locale}-{kind}.census.jsonl"

    # Validate the original receipt first. Preview, summaries and evidence all
    # use the same projection the trusted probes registered.
    census = _EVIDENCE.publishable(census)
    buckets, unclassified, frame = group_rows(census)

    canon = canon or _load_canon()
    records = {}
    refused = []
    for surface, rows in sorted(buckets.items()):
        rid = record_id(date, locale, surface, kind)
        summary = observations(surface, rows)
        strings = summary[1]["strings"]
        canon_fields, near, unconfirmed = canon_blocks(strings, locale, canon)
        if unconfirmed:
            refused.append((rid, unconfirmed))
        records[rid] = {
            "id": rid, "date": date, "schema": 3,
            "subject": f"Every string the {surface} surface exposes to AX in {locale}",
            "question": f"What labels does Logic show on {surface} in {locale}, and on which elements?",
            "verdict": "works",
            "issues": [768, 778],
            "surface": surface,
            "host": host,
            "reverify": {
                "kind": "script",
                "command": (f"Scripts/observations/nav-census.py {locale} --compare" if kind == "navigation"
                            else f"Scripts/observations/locale-census.sh {locale}"),
                "expected": f"a census in {locale} whose {surface} rows carry the same {len(strings)} distinct strings; a differing set means Logic's labels moved and every provenance citing this record wants re-reading",
                "cost": "~1 min with Logic open on the fixture project in that locale",
            },
            "depends": ["Sources/LogicProMCP/Accessibility/AXLocalePolicy.swift"],
            "evidence": [ev_rel],
            "method": (
                METHOD_NAVIGATED if kind == "navigation" else
                "Read, never actuated. The menu bar and every menu were walked without opening them; "
                "the main window was walked to depth 8. Each element with any string became one row of "
                "the evidence file; rows were assigned to this surface by what their path or help text "
                "passes through, and rows no rule could place are counted in limits rather than filed."
            ),
            "observations": summary,
            "conclusion": (
                f"On this host in {locale}, {surface} exposes {len(rows)} elements carrying "
                f"{len(strings)} distinct strings. Every string is in the evidence file verbatim, which "
                f"is what lets a label variant cite this record: the guard requires the string to occur "
                f"in the observations or evidence, and here it does or it does not."
            ),
            "limits": ([
                "Opened by one menu press or one element press each, read, and closed through the "
                "surface's own cancel or close button; no OK, Save, Create, Import, Export or Delete was "
                "pressed and no text was typed. The window set and the project's modification time read "
                "the same before and after every step (nav-census.py refuses to go on otherwise).",
                "Only the surfaces nav-plan.json names were opened: a surface not in the plan is not "
                "measured by this record.",
            ] if kind == "navigation" else [
                "Navigation-free surfaces only: nothing behind a menu press or a button was opened, so "
                "this says nothing about the mixer, plug-in editors or the editors.",
            ]) + [
                (f"{frame} window-level rows (the title bar, its close/minimise/zoom buttons and the "
                 f"unnamed containers directly under the window) belong to no area and are filed under no "
                 f"record; {unclassified} further window rows matched no area rule. All are in the "
                 "evidence file.") if kind != "navigation" else "Every row read is filed under the surface its step named.",
                "One project, one host, one build. A label that depends on project content — a track "
                "name, a region name — is a reading of this fixture, not of Logic.",
            ],
            "supersedes": None,
            **canon_fields,
        }
        if near:
            records[rid]["limits"].append(
                f"{len(near)} strings are neither cited nor proved absent: each is absent from Apple's "
                f"corpora as bytes and a shipped label folds to it (a colon, an ellipsis, a case), so "
                f"the spelling Logic ships is not something this census read: "
                + "; ".join(near))

    if refused:
        for rid, texts in refused:
            print(f"{rid}: {len(texts)} string(s) the committed canon cannot place")
        if not write:
            print("REFUSED: unconfirmed strings in the preview. No files were written.")
            return 2
        path, command = write_unconfirmed(repo, date, locale, [t for _rid, texts in refused for t in texts], kind)
        print("REFUSED: a string whose 32-bit prefix is in a corpus is neither shipped nor absent until a "
              f"string comparison is pinned. The unplaced strings are in {path}. On a machine with "
              f"Logic, read-only for Logic (it pins docs/canon/ledger/presence.tsv), run:\n"
              f"  {command}\n"
              "then file the records again. No record or evidence was written.")
        return 2
    print(f"census {locale} {host['version']} ({host['build']}): {sum(len(v) for v in buckets.values())} rows "
          f"in {len(buckets)} surfaces, {unclassified} unclassified (+{frame} window-level)")
    for rid, rec in records.items():
        print(f"  {rid}: {rec['observations'][0]['rows']} rows, {rec['observations'][0]['distinct_strings']} strings")
    if not write:
        return 0
    try:
        _publish(obs_dir, ev_rel, records, dict(census, kind=kind))
    except (OSError, ValueError) as error:
        print(f"REFUSED: {error}")
        return 1
    stale = unconfirmed_path(repo, date, locale, kind)
    if os.path.exists(stale):
        os.remove(stale)
    print(f"wrote {ev_rel} and {len(records)} record(s)")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1], sys.argv[2], "--write" in sys.argv))
