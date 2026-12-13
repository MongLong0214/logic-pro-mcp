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
import functools
import importlib.util
import json
import os
import re
import shlex
import sys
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


def _strings(rows):
    return {value for row in rows for field in ("title", "description", "help", "value")
            if (value := row.get(field))}


def saved_strings(repo, locale, declared, kind, selected=None, record_id=None, steps=None):
    """A recheck must not let a newer capture answer for the requested record."""
    obs = os.path.join(repo, "docs", "observations")
    evidence = _module("census_evidence")
    with evidence.capture_lock(obs):
        return _saved_strings(obs, evidence, locale, declared, kind, selected, record_id, steps)


def _saved_strings(obs, evidence, locale, declared, kind, selected, record_id, steps):
    records = {}
    for name in sorted(os.listdir(obs)):
        if not name.endswith("-census.json") or f"-{locale}-" not in name:
            continue
        if name.endswith("-navigated-census.json") != (kind == "navigation"):
            continue
        if record_id is not None and name != record_id + ".json":
            continue
        with open(os.path.join(obs, name), encoding="utf-8") as handle:
            record = json.load(handle)
        # Other probes also use the -census suffix. Their reports are not AX captures.
        refs = record["evidence"]
        if not any(evidence.is_census_file(rel) for rel in refs):
            continue
        surface = record["surface"]
        if selected is not None and surface not in selected:
            continue
        if surface in records:
            raise ValueError(f"multiple readings of {surface}; specify --record")
        host = record["host"]
        if host.get("locale") != locale or any(host.get(k) != declared[k] for k in ("version", "build")):
            raise ValueError(f"{name} was filed on a different release or locale; specify a matching --record")
        rel, = refs
        filename = os.path.basename(rel)
        match = evidence.EVIDENCE_NAME.fullmatch(filename)
        if not match or rel != "evidence/" + filename or match.groups()[1:3] != (locale, kind):
            raise ValueError(f"invalid evidence for {surface}")
        date, _, sequence = match[1].partition(".")
        suffix = f"-r{sequence}" if sequence else ""
        action = "-navigated" if kind == "navigation" else ""
        rid = f"{date}-{locale}-{surface.replace('.', '-')}{suffix}{action}-census"
        if record["id"] != rid or record["date"] != date or name != rid + ".json":
            raise ValueError(f"record and evidence name different readings for {surface}")
        records[surface] = record
    if not records or (selected is not None and set(records) != set(selected)):
        raise ValueError(f"no matching {kind} records for {locale} on the declared release")
    readings = {}
    expected = {}
    for surface, record in records.items():
        rel, = record["evidence"]
        if rel not in readings:
            readings[rel] = evidence.load(os.path.join(obs, rel))
        saved = readings[rel]
        if saved.get("kind", "navigation-free") != kind:
            raise ValueError(f"wrong capture kind for {surface}")
        if "kind" not in saved and (not record_id or "steps" in saved or "process" in saved["host"]):
            raise ValueError(f"missing capture kind for {surface}")
        binding, rows = _binding(saved, rel)[record["id"]]
        if not _matches(record, binding):
            raise ValueError(f"changed saved reading for {surface}")
        if kind != "navigation":
            expected[surface] = _strings(rows)
            continue
        # Before step IDs were recorded, these surfaces each had one opener.
        # Do not infer an opener from a caller's filtered selection, or from
        # a shared surface such as the Save and Import panels.
        legacy_step = None
        if (record_id and record.get("schema") == 3 and "steps" not in saved
                and "process" not in saved["host"] and all("step" not in row for row in saved["census"])):
            single = {"system.preferences": "key_commands", "arrange.track_creation": "new_tracks",
                      "arrange.locators": "go_to_position", "system.midi": "control_surface_setup",
                      "editor.step": "step_input_keyboard", "project.export": "export_all_tracks_as_audio_files"}
            current_ids = [s["id"] for s in steps if s["surface"] == surface]
            if surface in single and current_ids == [single[surface]]:
                legacy_step = single[surface]
        per_step = {}
        for row in rows:
            name = row.get("step", legacy_step)
            if not isinstance(name, str) or not name:
                raise ValueError(f"the saved {surface} rows do not identify their navigation step")
            per_step.setdefault(name, []).append(row)
        wanted = selected[surface] if selected is not None else set(per_step)
        if not wanted <= per_step.keys():
            raise ValueError(f"no rows for the selected steps on {surface}")
        for name in wanted:
            current, = [s for s in steps if s["id"] == name]
            if current["surface"] != surface:
                raise ValueError(f"changed surface for {name}")
            if "steps" in saved:
                report, = [s for s in saved["steps"] if s["id"] == name]
                if (report["plan"] != current or report["surface"] != surface or report["status"] != "OPENED"
                        or report["rows"] != len(per_step[name])):
                    raise ValueError(f"changed navigation step or incomplete reading for {name}")
            expected[surface, name] = _strings(per_step[name])
    return expected


def compare_strings(locale, expected, rows, out=print, *, single_record=False, by_step=False):
    """Exit 1 on changed strings, missing surfaces or a newly reached surface."""
    current = {}
    for row in rows:
        surface = classify(row, locale)
        if surface and (not single_record or surface in expected):
            key = (surface, row["step"]) if by_step else surface
            current.setdefault(key, set()).update(_strings([row]))
    different = False
    for surface in sorted(expected.keys() | current.keys()):
        before, after = expected.get(surface), current.get(surface)
        if before == after:
            out(f"agrees   {surface}: {len(before)} strings unchanged")
            continue
        different = True
        gone = sorted((before or set()) - (after or set()))
        new = sorted((after or set()) - (before or set()))
        out(f"DISAGREES {surface}: {len(gone)} string(s) gone, {len(new)} new")
        for value in gone[:6]:
            out(f"    - {value[:80]}")
        for value in new[:6]:
            out(f"    + {value[:80]}")
    return int(different)


def capture_number(repo, obs, date, locale, kind, census):
    """Order a same-day retry by the private observation time, never the filing time."""
    directory = Path(obs) / "evidence"
    if not directory.is_dir():
        return 0
    latest = None
    for path in sorted(directory.iterdir(), reverse=True):
        match = _EVIDENCE.EVIDENCE_NAME.fullmatch(path.name)
        if not match or match.group(2, 3) != (locale, kind):
            continue
        day, _, serial = match[1].partition(".")
        if day != date:
            continue
        saved = _EVIDENCE.load(path)
        number = int(serial or 0)
        if saved.get("capture") == census["capture"]:
            if _EVIDENCE.dumps(saved) != _EVIDENCE.dumps(census):
                raise ValueError("changed capture with a reused identity")
            return number
        if latest is None:
            latest = number, saved
    if latest is None:
        return 0
    number, saved = latest
    if number >= 999999 or _EVIDENCE.capture_time(repo, census) <= _EVIDENCE.capture_time(repo, saved):
        raise ValueError("a same-day capture must be demonstrably newer than the previous reading")
    return number + 1


def finish_filing(obs, pending):
    """Recover a killed writer. Only undo links still owned by its staging directory."""
    if pending.is_symlink():
        raise ValueError("unsafe census staging directory")
    try:
        entries = list(pending.iterdir())
    except FileNotFoundError:
        return
    committed = pending / "verified"
    evidence = _module("census_evidence")
    pairs = []
    for staged in entries:
        if staged.is_symlink() or not staged.is_file():
            raise ValueError(f"unexpected census staging entry: {staged}")
        if staged == committed:
            continue
        if evidence.EVIDENCE_NAME.fullmatch(staged.name):
            path = obs / "evidence" / staged.name
        elif re.fullmatch(r"\d{4}-\d\d-\d\d-.+-census\.json", staged.name):
            path = obs / staged.name
        else:
            raise ValueError(f"unexpected census staging entry: {staged}")
        pairs.append((staged, path))
    if committed not in entries:
        for staged, path in pairs:
            try:
                if os.path.samestat(staged.stat(), path.lstat()):
                    path.unlink()
            except FileNotFoundError:
                pass
    for staged, _ in pairs:
        staged.unlink()
    # Keep the receipt through cleanup. Interruption here cannot roll back a verified capture.
    if committed in entries:
        committed.unlink()
    pending.rmdir()


def publish(files, obs, pending):
    """Keep a private hard link to every new file until the entire set reads back."""
    pending.mkdir(mode=0o700)
    try:
        for path, text in files:
            staged = pending / os.path.basename(path)
            with staged.open("x", encoding="utf-8", newline="\n") as handle:
                handle.write(text)
                handle.flush()
                os.fsync(handle.fileno())
            os.link(staged, path)
            with open(path, encoding="utf-8") as saved:
                if saved.read() != text:
                    raise OSError(f"saved census differs from the reading at {path}")
        (pending / "verified").touch(exist_ok=False)
    finally:
        finish_filing(obs, pending)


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
    strings = sorted(_strings(rows))
    identifiers = sorted({r["identifier"] for r in rows if r.get("identifier")})
    return [
        {"what": f"rows on {surface}", "rows": len(rows),
         "distinct_strings": len(strings), "distinct_identifiers": len(identifiers)},
        {"what": "the strings, verbatim", "strings": strings},
        {"what": "identifiers seen", "identifiers": identifiers},
    ]


def record_id(date, locale, surface, kind, sequence=""):
    suffix = f"-r{sequence}" if sequence else ""
    return f"{date}-{locale}-{surface.replace('.', '-')}{suffix}-{'navigated-' if kind == 'navigation' else ''}census"


def _binding(census, rel):
    """Reconstruct every admissible record from the capture. Summaries never supply readings."""
    host = census["host"]
    locale = host["locale"]
    kind = census.get("kind") or "navigation-free"
    match = _EVIDENCE.EVIDENCE_NAME.fullmatch(os.path.basename(rel))
    if not match or rel != "evidence/" + match[0] or match.group(2, 3) != (locale, kind):
        raise ValueError("wrong census filename or kind")
    date, _, sequence = match[1].partition(".")
    datetime.date.fromisoformat(date)
    if "capture" in census and census["capture"]["date"] != date:
        raise ValueError("wrong census measurement date")
    if sequence and ("capture" not in census or int(sequence) == 0 or not rel.endswith(".jsonl")):
        raise ValueError("invalid census sequence")
    archive = rel.endswith(".census.json") and "kind" not in census and "capture" not in census
    bindings = {}
    for surface, rows in group_rows(census, archive=archive)[0].items():
        rid = record_id(date, locale, surface, kind, sequence)
        bindings[rid] = (dict(id=rid, date=date, surface=surface, host=host,
                              schema=2 if archive else 3, evidence=[rel], observations=observations(surface, rows)), rows)
    return bindings


def _matches(record, expected):
    # Keep booleans and floating point values distinct from integer counts.
    return json.dumps({k: record[k] for k in expected}, sort_keys=True) == json.dumps(expected, sort_keys=True)


def complete_capture(path, census, owners):
    """Return the rows per surface only after the full set of owners reads back."""
    expected = _binding(census, "evidence/" + os.path.basename(path))
    result = {}
    for name, record in owners:
        rid = record["id"]
        if rid not in expected or os.path.basename(name) != rid + ".json":
            raise ValueError(f"wrong census owner: {name}")
        binding, rows = expected[rid]
        surface = binding["surface"]
        if surface in result or not _matches(record, binding):
            raise ValueError(f"wrong or duplicate census record: {name}")
        result[surface] = record, rows
    if len(result) != len(expected):
        raise ValueError(f"incomplete capture: {path}")
    return result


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
    named = re.fullmatch(r"\d{4}-\d\d-\d\d-[a-z]{2}-[A-Z]{2}-[a-z_]+-[a-z_]+-(?:r[0-9]{6}-)?(?:navigated-)?census",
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
    if not write:
        return _file(census_path, repo, write, date, canon)
    evidence = _module("census_evidence")
    obs = Path(repo) / "docs/observations"
    obs.mkdir(parents=True, exist_ok=True)
    pending = obs / evidence.PENDING
    with evidence.capture_lock(obs, write=True, filing=True):
        finish_filing(obs, pending)
        return _file(census_path, repo, write, date, canon, pending)


def _file(census_path, repo, write, date, canon, pending=None):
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
    try:
        number = capture_number(repo, obs_dir, date, locale, kind, census) if write else 0
    except (OSError, KeyError, TypeError, ValueError) as error:
        print(f"REFUSED: cannot resolve the same-day measurement: {error}")
        return 1
    sequence = f"{number:06d}" if number else ""
    stamp = f"{date}.{sequence}" if sequence else date
    ev_rel = f"evidence/{stamp}-{locale}-{kind}.census.jsonl"

    # Validate the original receipt first. Preview, summaries and evidence all
    # use the same projection the trusted probes registered.
    census = _EVIDENCE.publishable(census)
    buckets, unclassified, frame = group_rows(census)

    canon = canon or _load_canon()
    records = {}
    refused = []
    for surface, rows in sorted(buckets.items()):
        rid = record_id(date, locale, surface, kind, sequence)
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
                "command": (f"Scripts/observations/nav-census.py {shlex.quote(locale)} --compare"
                            if kind == "navigation" else f"Scripts/observations/locale-census.sh {shlex.quote(locale)}")
                           + f" --record {shlex.quote(rid)}",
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
    obs = Path(obs_dir)
    ev_path = obs / ev_rel
    # Keep the exact prior bytes on retry. No different record, orphaned
    # reference, or symlink may adopt an older measurement's name.
    compact = _module("compact_json")
    files = [(obs / f"{rid}.json", compact.dumps(rec, 2)) for rid, rec in records.items()]
    files.append((ev_path, _EVIDENCE.dumps(census)))
    try:
        ev_path.parent.mkdir(exist_ok=True)
        owners = _EVIDENCE.owners(obs).get(str(ev_path), [])
        if ev_path.exists():
            complete_capture(ev_path, census, owners)
            if any(p.is_symlink() or p.read_bytes() != text.encode() for p, text in files):
                raise ValueError("refusing to replace a prior measurement")
        elif owners:
            raise ValueError(f"unmatched census record for {ev_rel}")
        else:
            publish(files, obs, pending)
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
