"""Edit only a closed, fingerprinted Logic copy with a complete MIDI baseline."""
from contextlib import contextmanager
from hashlib import sha256
import os
from pathlib import Path
from tempfile import TemporaryDirectory

from .package import fingerprint, require, revision, transient, working_files
from ..score_performance.wire import read_song
from ..score_rebuild import midi
from ..score_rebuild_roundtrip import events, without_ramps, wire_difference

BAR_ONE = 38400


class OpenCopy:
    """An open package is mutable. Its owner directory and its musical baseline are pinned."""
    def __init__(self, session, path):
        self.path = path
        self.owner, self.package = path.parent.lstat(), path.lstat()
        self.files = working_files(path)
        self.reader = getattr(session, "music_reader", None)
        self.music = self.reader(path) if self.reader else None
        require(not self.reader or self.music is not None, "incomplete_project")
        self.log = getattr(session, "log", None)

    def check(self):
        path = self.path
        require(path.resolve() == path and path.is_dir() and
                os.path.samestat(self.owner, path.parent.lstat()) and
                os.path.samestat(self.package, path.lstat()), "copy_changed")
        current = working_files(path)
        changed = [k for k in sorted(current.keys() | self.files.keys()) if current.get(k) != self.files.get(k)]
        for name in changed:
            if self.log:
                self.log("package difference", {"project": str(path), "file": name,
                         "class": "transient" if transient(name) else "unexplained",
                         "before": self.files.get(name), "after": current.get(name)})
        for name in changed:
            if transient(name):
                continue
            if name == "Alternatives/000/ProjectData":
                require(self.reader and name in current, "copy_changed: missing music or reader")
                actual = self.reader(path)
                fields = ([k for k in self.music.keys() | actual.keys() if self.music.get(k) != actual.get(k)]
                          if isinstance(actual, dict) and isinstance(self.music, dict) else [])
                if self.log:
                    self.log("musical comparison", dict(project=str(path), same=actual == self.music,
                                                       changed=sorted(fields)))
                require(actual == self.music, "copy_changed: musical content " + ", ".join(sorted(fields)))
            else:
                require(False, "copy_changed: " + name)
        self.files = current


def check_empty_state(bound, empty):
    """The MIDI export separately proves exact removal of the notes."""
    for field in ("channels", "routing", "effects", "automation", "markers", "tempo_map", "time_signatures"):
        require(field in bound and field in empty and bound[field] == empty[field],
                "empty_copy_changed: " + field)


@contextmanager
def editing(session, source, expected):
    require(not session.created and not session.own and not session.path
            and not getattr(session, "binding_copy", None), "session_in_use")
    with revision(source, session.root, expected) as work:
        session.binding_copy = OpenCopy(session, work)
        try:
            yield work
            if session.binding_copy.reader:
                session.binding_copy.check()
        finally:
            del session.binding_copy


def writable(session):
    if session.created:
        return True
    pinned = getattr(session, "binding_copy", None)
    if not isinstance(pinned, OpenCopy):
        return False
    require(session.path == pinned.path, "copy_changed")
    if pinned.reader or session.own:
        require(session.own and session.doc(session.own) == pinned.path, "copy_changed: document")
    pinned.check()
    return True


def tempo_edits(aligned, plan, baseline):
    """Logic's project ticks include the ten-bar preroll. Only extend a measured flat map."""
    require(plan["complete"] is True and not plan["diagnostics"] and
            sha256(aligned).hexdigest() == plan["sha256"], "alignment_changed")
    ppq, tempi, meters, parts = events(aligned)
    out, prior, signatures, observed = events(baseline)
    require(ppq == 960 and out == 480 and parts.keys() == observed.keys(), "changed_layout")
    require(meters == [(2*t, n, d) for t, n, d in midi._in_force(signatures)], "meter_changed")
    require(tempi and tempi[0][0] == 0 and len(prior) == 1 and prior[0][0] == 0,
            "ambiguous_conductor")
    for name, wanted in parts.items():
        actual, _ = without_ramps(wanted, observed[name])
        require(len(wanted) == len(actual) and all(
            a[1:] == b[1:] and abs(a[0] - 2*b[0]) <= 2 for a, b in zip(wanted, actual)
        ), "performance_changed")
    changes = []
    if prior[0][1] != tempi[0][1]:
        changes.append(dict(field="tempo_point", point=1, value=60_000_000/tempi[0][1]))
    for t, us in tempi[1:]:
        changes.append(dict(field="tempo_add", tick=BAR_ONE+t, value=60_000_000/us))
    return changes


def delete_notes(primary):
    """Never empty a region. The retained controllers anchor its independent export."""
    song, _ = read_song(primary)
    require(song.type == 1 and not any(not m.is_meta for m in song.tracks[0]), "changed_layout")
    result = []
    names = set()
    for track in song.tracks[1:]:
        labels = [m.name for m in track if m.type == "track_name"]
        require(len(labels) == 1 and track.name.strip() and track.name not in names, "ambiguous_region")
        names.add(track.name)
        if any(m.type == "note_on" and m.velocity for m in track):
            require(any(m.type == "control_change" for m in track), "no_controller_anchor")
            result.append(dict(field="notes", region=track.name, change=dict(delete=True)))
    require(result, "empty_score")
    return result


def export(session, label):
    """Read all tracks. A muted strip would be silently absent in Logic's SMF."""
    require(session.mute_state() == dict.fromkeys(session.titles, False), "unexpected_export_mutes")
    data = session.export_bytes(label)
    require(session.mute_state() == dict.fromkeys(session.titles, False), "export_mutes_changed")
    return data


def edit_copy(live, source, destination, changes):
    """Apply absolute edits to another closed copy. The caller checks a new Logic export."""
    require(changes and not os.path.lexists(destination) and destination.parent == source.parent
            and source.suffix == destination.suffix == ".logicx", "unsafe_destination")
    sealed = fingerprint(source)
    require(live.read_document_count() == 0, "unexpected_document")
    try:
        _, refused = live.call("project.offline_edit", dict(
            source=str(source), destination=str(destination), confirmed=True, edits=changes))
        require(not refused and live.read_document_count() == 0, "offline_edit_incomplete")
        require(fingerprint(destination) != sealed, "unchanged_copy")
    finally:
        require(fingerprint(source) == sealed, "source_changed")


def reopen(session, path):
    session.created = False
    session.settings()
    session.reopen(path)
    require(session.doc(session.project()) == path and list(session.mapping()) == list(session.titles),
            "wrong_reopen")


def bind_copy(session, source, destination, aligned, plan, headers, expected_samples):
    """Bind only after the reopened, tempo-edited copy agrees with the full aligned performance."""
    from ..score_rebuild import exchange, locales
    from ..score_rebuild_roundtrip import aligned_export

    session.package = destination
    with editing(session, source, fingerprint(source)) as work:
        reopen(session, work)
        require(locales.read_headers(session) == headers, "routing_layout_changed")
        aligned_export(aligned, plan, export(session, "before-binding"),
                       titles={k: row[0] for k, row in zip(session.titles, headers)})
        saved = exchange.install(session, {})
        locales.verify_headers(session)
        session.save_as(destination, True)
        require(session.doc(session.project()) == destination, "save_changed")
        raw = export(session, "bound")
        aligned_export(aligned, plan, raw, titles=session.titles)
        session.restore_collection()
        session.close()
    from ..score_rebuild import proof
    return raw, saved, proof.package(destination, session.score, expected_samples)


def check_strips(session, saved):
    from Scripts import ui_flows
    from ..score_rebuild import exchange, locales, unattended

    locales.verify_headers(session)
    levels = {}
    for lane, name in session.titles.items():
        exchange.browser(session, False)
        session.focus(lane)
        inserts = exchange.verify_strip(session, lane, name, levels)
        bypass = session.get(inserts["Channel EQ"], "CheckBox", ui_flows.find("eq_bypass", session.locale)["title"])
        require(session.v(bypass, "Value") == 1, "unexpected_insert")
    unattended.verify_levels(session.score, {}, saved, levels)


def bounce_set(session, directory, targets):
    """Run the requested subset on the open score, restoring the original mix on every exit."""
    from ..score_bounces.pcm import validated_stamp

    require(directory == session.root or session.root in directory.parents, "unsafe_destination")
    captured = {}
    def confirmed(states):
        return session.inspector_mutes() == states and session.mute_state() == states

    before = session.mute_state()
    require(before == dict.fromkeys(session.titles, False) and confirmed(before), "unexpected_mutes")
    try:
        for name, spec in targets.items():
            states = {row["id"]: row["mute"] for row in spec["tracks"]}
            require(states.keys() == before.keys() and len(states) == len(spec["tracks"]), "track_coverage")
            path = directory / (name + ".wav")
            require(path.parent == directory and not os.path.lexists(path), "existing_output")
            session.set_mutes(states)
            require(confirmed(states), "mute_unconfirmed")
            # Logic writes directly to the final name and may leave a valid-looking short
            # WAVE on interruption. Expose only a verified file, without overwriting a race.
            with TemporaryDirectory(dir=session.root) as scratch:
                pending = Path(scratch)/path.name
                session.bounce(str(pending.relative_to(session.root).with_suffix("")))
                require(list(pending.parent.iterdir()) == [pending] and confirmed(states),
                        "bounce_unverified")
                validated_stamp(pending, spec["range"][1])
                os.link(pending, path, follow_symlinks=False)
                pending.unlink()
                captured[path.name] = validated_stamp(path, spec["range"][1])
    finally:
        try:
            session.set_mutes(before)
            require(confirmed(before), "restore_failed")
        finally:
            session.restore_output()
    return captured


def matrices(session, primary, empty, plan, levels, verify, *, deterministic, exports=None):
    """Reopen both projects twice. Check the exported score before and after every mute series."""
    from ..score_bounces.plan import jobs, check, digest
    from ..score_bounces.revision import score_pair
    from ..score_bounces.verify import measure, compare_runs

    check(plan["stage"] == "final" and plan["gain_db"] == 0 and type(deterministic) is bool,
          "unsupported_capture")
    frozen = digest(plan)
    targets = jobs(plan)
    silent = targets.pop("no_notes")
    folders, runs = [], []
    for turn in ("first", "second"):
        directory = session.root/turn
        directory.mkdir(mode=0o700)
        folders.append(directory)
        pair, captured = [], {}
        for slot, path, subset in (("score", primary, targets), ("empty_score", empty, {"no_notes": silent})):
            verify()
            reopen(session, path)
            try:
                check_strips(session, levels)
                label = turn + "-" + slot
                data = export(session, label)
                if sha256(data).hexdigest() != plan[slot]:
                    detail = wire_difference(exports[slot], data) if exports else ""
                    check(False, "changed_score " + detail)
                pair.append(data)
                if slot == "empty_score":
                    ids = score_pair(*pair, plan["parts"])
                    check(ids["controls"] == plan["controls"], "control_mismatch")
                captured.update(bounce_set(session, directory, subset))
                after = export(session, label + "-after")
                if data != after:
                    check(False, "changed_score " + wire_difference(data, after))
            finally:
                if session.in_project() and session.doc(session.own) == path:
                    session.close()
            verify()
            check(digest(plan) == frozen, "changed_plan")
        runs.append(measure(directory, plan, captured=captured))
    repeat = compare_runs(*runs, deterministic=deterministic, directories=folders)
    return dict(runs=runs, repeat=repeat)


def check_cleanup(marked, cleaned, helpers):
    """Only the explicitly named, silent marker regions may vanish during cleanup."""
    from .exchange import _read, _without_helpers, _text
    from ..score_rebuild_roundtrip import checked_export

    full, clean = _read(marked), _read(cleaned)
    require(full["ticksPerQuarter"] == clean["ticksPerQuarter"] == 480, "wrong_ppq")
    slots = []
    for tick, label in helpers:
        hits = [i for i, lane in enumerate(full["tracks"]) if i and
                any(e["bytes"][:2] == [255, 3] and _text(e) == label for e in lane)]
        require(len(hits) == 1 and hits[0] not in slots, "ambiguous_helpers")
        slot = hits[0]
        slots.append(slot)
        # Logic 13.0 writes a channel prefix and the strip's display name into the controller-only helper.
        lane = [e for e in full["tracks"][slot] if e["bytes"][:2] not in ([255, 32], [255, 4])]
        require(len(lane) == 4 and 2*lane[1]["tick"] == tick, "unexpected_helper")
        full["tracks"][slot] = lane
    music = _without_helpers(full, slots)
    require(len(music["tracks"]) == len(clean["tracks"]), "changed_layout")
    checked_export(music, clean, exact=True)


def observed(session, source, copy, raw, roles):
    """Join exported slots to the independently mapped AX track rows in this opening."""
    require(source != copy and session.doc(session.project()) == copy, "wrong_reopen")
    epoch = copy.stat().st_ino
    song, _ = read_song(raw)
    rows, _ = session.rows()
    mapping = session.mapping()
    require(song.type == 1 and roles.keys() == mapping.keys(), "changed_layout")
    tracks = []
    for slot, lane in enumerate(song.tracks[1:], 1):
        require(lane.name in mapping and sum(m.type == "track_name" for m in lane) == 1,
                "ambiguous_region")
        matches = [i for i,row in enumerate(rows, 1) if session.same(row, mapping[lane.name][0])]
        require(len(matches) == 1, "ambiguous_strip")
        tracks.append(dict(slot=slot, region=lane.name, strip=matches[0], part=lane.name,
                           epoch=epoch, role=roles[lane.name]))
    require(len(tracks) == len(mapping) == len({r["strip"] for r in tracks}), "ambiguous_strip")
    return dict(source=str(source), project=str(copy), epoch=epoch,
                export=sha256(raw).hexdigest(), tracks=tracks)


def conductor(aligned, plan, baseline):
    import io
    import mido
    require(plan["complete"] is True and not plan["diagnostics"] and
            plan["baseline"] == sha256(baseline).hexdigest() and
            plan["sha256"] == sha256(aligned).hexdigest(), "alignment_changed")
    song, _ = read_song(aligned)
    original, _ = read_song(baseline)
    require(song.ticks_per_beat == original.ticks_per_beat == 480 and
            song.tracks[1:] == original.tracks[1:], "performance_changed")
    clock = mido.MidiFile(type=1, ticks_per_beat=480)
    lane = mido.MidiTrack()
    elapsed = 0
    for msg in song.tracks[0]:
        elapsed += msg.time
        if msg.type in ("set_tempo", "time_signature", "end_of_track"):
            lane.append(msg.copy(time=elapsed))
            elapsed = 0
    clock.tracks.append(lane)
    buf = io.BytesIO()
    clock.save(file=buf)
    return buf.getvalue()


CLOCK_REGION = "LPM Clock"


def clock_import(aligned, plan, baseline):
    """Logic ignores a metadata-only SMF. Give the clock one silent, named MIDI region."""
    import io
    import mido

    clock, _ = read_song(conductor(aligned, plan, baseline))
    score, wire = read_song(baseline)
    require(all(t.name != CLOCK_REGION for t in score.tracks), "clock_region_collision")
    # The project end (FF2F in track zero) can be hundreds of bars past the performance.
    end = max(t[-1]["tick"] for t in wire["tracks"][1:])
    lane = clock.tracks[0]
    last = sum(m.time for m in lane[:-1])
    require(end > 1 and last < end and lane[-1].type == "end_of_track", "clock_out_of_range")
    lane[-1].time = end-last
    cc = mido.Message("control_change", channel=0, control=11, value=127)
    clock.tracks.append(mido.MidiTrack([
        mido.MetaMessage("track_name", name=CLOCK_REGION), cc, cc.copy(time=end-1),
        mido.MetaMessage("end_of_track", time=1)]))
    buf = io.BytesIO()
    clock.save(file=buf)
    return buf.getvalue()


def verify_clock_import(aligned, exported, titles):
    """Verify the entire open score before authorizing deletion of the one new region."""
    from ..score_rebuild_roundtrip import _logic_tracks, checked_export
    from ..score_performance.wire import inspect_song

    expected = inspect_song(aligned)
    song, observed = read_song(exported)
    require(song.type == 1 and song.ticks_per_beat == expected["ticksPerQuarter"] == 480, "wrong_ppq")
    hits = [i for i,t in enumerate(song.tracks) if i and t.name == CLOCK_REGION]
    require(len(hits) == 1 and len(song.tracks) == len(titles)+2, "missing_clock_region")
    helper = observed["tracks"].pop(hits[0])
    end = max(t[-1]["tick"] for t in expected["tracks"][1:])
    controls = [(e["tick"], e["bytes"]) for e in helper if e["bytes"][:2] not in
                ([255,3], [255,4], [255,32], [255,47])]
    require(controls == [(0,[176,11,127]), (end-1,[176,11,127])] and
            sum(m.type == "track_name" for m in song.tracks[hits[0]]) == 1, "unexpected_clock_region")
    _logic_tracks(expected, titles, False)
    _logic_tracks(observed, titles, True)
    checked_export(expected, observed, exact=True)


def apply_clock(session, aligned, plan, before, titles):
    from ..score_rebuild.logic import wait
    from ..score_rebuild.storage import publish
    from ..score_rebuild_roundtrip import aligned_export

    require(not session.created and writable(session) and session.doc(session.project()) == session.path
            and plan["project"] == str(session.path), "wrong_reopen")
    lanes = session.meta["lanes"]
    count = len(session.rows()[0])
    require(count == len(titles)+len(session.meta.get("isolated", ())) and
            list(lanes) == list(titles) and CLOCK_REGION not in session.meta.get("isolated", ()),
            "unexpected_tracks")
    path = session.root/"Clock Import.mid"
    digest = publish(path, clock_import(aligned, plan, before))
    session.focus(next(reversed(titles)))
    session.import_clock_or_score(path, digest)
    # Keep this read even when the host silently ignores the import.
    marked = session.export_bytes("clock-with-region")
    verify_clock_import(aligned, marked, titles)
    session.meta["lanes"] = dict(lanes, **{CLOCK_REGION: None})
    try:
        require(len(session.rows()[0]) == count+1 and not any(session.mute_state().values()),
                "unexpected_tracks")
        session.focus(CLOCK_REGION)  # verifies exclusive selection of the new region
        require(writable(session) and session.doc(session.project()) == session.path, "copy_changed")
        session.menu("편집", "삭제")
        wait(lambda: set(session.mapping(False)) == set(titles), "clock region removed")
    finally:
        session.meta["lanes"] = lanes
    if len(session.rows()[0]) == count+1:
        session.focus(next(iter(titles)))
        require(writable(session) and list(session.mapping()) == list(titles), "changed_layout")
        session.menu("트랙", "사용하지 않는 트랙 삭제")
        wait(lambda: len(session.rows()[0]) == count, "clock track removed")
    require(len(session.rows()[0]) == count and list(session.mapping()) == list(titles), "changed_layout")
    aligned_export(aligned, plan, export(session, "clock-applied"), titles=titles)
