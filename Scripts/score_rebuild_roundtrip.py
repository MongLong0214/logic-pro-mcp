"""#1752 scratch MIDI exchange. Only --live enters the coordinator-owned session."""
from dataclasses import asdict, replace
import io
from pathlib import Path
import shutil
import signal
import sys

import mido

from .score_rebuild import arrange, beat, midi, runner, unattended as host
from .score_rebuild.storage import Refuse, digest, key, private_dir, publish, put_json, require

BASE = Path.home() / ".hermes/cache/logic-cto/f2-live/run-1223125638/Build/pickup"


def fixture():
    # Pickup + four + three quarters puts the next bar exactly at 7680.
    clock = beat.Clock.make([500000]*3 + [600000]*2, [(1, 4), (4, 4), (3, 4), (4, 4), (4, 4)])
    bounds = ((0, 11, 127), (clock.end-2, 11, 127))
    bass = midi.BentLine(0, "bass", "", "Bass", "Bass Line", "", 0,
                         ((480, 960, 40, 84), (960, 4800, 40, 100), (7680, 9600, 45, 91)),
                         bounds, bends=((1920, -4097), (2880, 0)))
    # Expression sweep over an unpitched crash.
    sweep = tuple((7680 + 240*i, 11, 15 + 7*i) for i in range(17))
    kit = arrange.Line(1, "drums", "", "Drums (Kit)", "Drum Groove", "", 9,
                       ((7680, 11520, 49, 98),), tuple(sorted(bounds + sweep)))
    keys = midi.BentLine(2, "keyboard", "", "Keys", "Keyboard Part", "", 2,
                         ((960, 2880, 60, 78), (2880, 4320, 60, 95), (4800, 5760, 64, 72)),
                         tuple(sorted(bounds + ((2400, 64, 127), (5280, 64, 0)))),
                         bends=((1920, 2049), (2880, 0)))
    return arrange.Score(clock, (bass, kit, keys), ())


def events(raw):
    """Absolute ticks in the file's own units, independently of midi._read."""
    doc = mido.MidiFile(file=io.BytesIO(raw))
    require(doc.type == 1, "format_changed")
    tracks, tempo, meters = {}, [], []
    for index, track in enumerate(doc.tracks):
        tick, body = 0, []
        for msg in track:
            tick += msg.time
            if msg.type == "set_tempo":
                tempo.append((tick, msg.tempo))
            elif msg.type == "time_signature":
                meters.append((tick, msg.numerator, msg.denominator))
            elif msg.is_meta:
                continue
            elif msg.type in ("note_on", "note_off"):
                body.append((tick, msg.type, msg.note, msg.velocity, msg.channel))
            elif msg.type == "control_change":
                body.append((tick, "cc", msg.control, msg.value, msg.channel))
            elif msg.type == "pitchwheel":
                body.append((tick, "bend", msg.pitch, 0, msg.channel))
            else:
                raise Refuse("unexpected_event")
        if index:
            require(track.name and track.name not in tracks, "ambiguous_track")
            tracks[track.name] = body
        else:
            require(not body, "music_in_conductor")
    return doc.ticks_per_beat, tempo, meters, tracks


def without_ramps(expected, actual):
    """Logic 13 joins two different CC11 values with a ramp in single steps and keeps both (measured). Only
    values strictly between two supplied neighbours, in order, count as its ramp; anything else stays an added event."""
    points = [r for r in expected if r[1:3] == ("cc", 11)]
    observed = [(i, r) for i, r in enumerate(actual) if r[1:3] == ("cc", 11)]
    channels = {r[4] for r in points}
    if len(channels) != 1 or {r[4] for _, r in observed} not in (channels, {0}):
        return actual, 0
    remove = set()
    for left, right in zip(points, points[1:]):
        start, stop = left[0]/2, right[0]/2
        delta = right[3] - left[3]
        if abs(delta) < 2 or start >= stop:
            continue
        segment = [(i, r) for i, r in observed if start <= r[0] <= stop]
        if len(segment) != abs(delta) + 1:
            continue
        ticks = [row[0] for _, row in segment]
        if ticks[0] != start or ticks[-1] != stop:
            continue
        step = 1 if delta > 0 else -1
        if [row[3] for _, row in segment] != list(range(left[3], right[3]+step, step)):
            continue
        gaps = [b-a for a,b in zip(ticks, ticks[1:])]
        # LB-164: one unit every 15–30 output ticks. A slower linear ramp
        # must divide its interval exactly (up to tick rounding).
        if not (all(15 <= g <= 30 for g in gaps) or
                min(gaps) >= 15 and max(gaps)-min(gaps) <= 1):
            continue
        remove.update(i for i, _ in segment[1:-1])
    return [r for i, r in enumerate(actual) if i not in remove], len(remove)


def _logic_tracks(doc, titles, exported):
    """Validate Logic's strip labels before comparing performance and conductor events."""
    from .score_performance.wire import payload
    ordered = list(titles)
    for i, lane in enumerate(doc["tracks"]):
        for index, event in enumerate(lane):
            event["wire_index"] = index
        def labels(kind):
            return [bytes(payload(e["bytes"])).decode("utf8") for e in lane if e["bytes"][:2] == [255, kind]]
        require(lane and lane[-1]["bytes"] == [255, 47, 0] and
                sum(e["bytes"][:2] == [255, 47] for e in lane) == 1, "invalid_end")
        if i:
            names = labels(3)
            wanted = ordered[i-1:i]
            if not wanted or names != wanted:
                index = next((j for j,e in enumerate(lane) if e["bytes"][:2] == [255,3]), 0)
                raise Refuse(f"regions_changed track={i} index={index} expected={wanted!r} actual={names!r}")
            if exported and labels(4) != [titles[names[0]]]:
                index = next((j for j,e in enumerate(lane) if e["bytes"][:2] == [255,4]), 0)
                raise Refuse(f"instrument_changed track={i} index={index} "
                             f"expected={titles[names[0]]!r} actual={labels(4)!r}")
        # End-of-chunk, file attribution and display labels are not timed performance events.
        lane[:] = [e for e in lane if e["bytes"][0] != 255 or e["bytes"][1] not in
                   (1, 2, 3, 4, 47)]
        if not i:
            require(all(e["bytes"][0] == 255 for e in lane), "music_in_conductor")
            lane.sort(key=lambda e: (e["tick"], e["bytes"][1]))
    require(len(doc["tracks"]) == len(ordered)+1, "regions_changed")


def first_difference(expected, actual, *, tolerance=0):
    from itertools import zip_longest
    a, b = expected["ticksPerQuarter"], actual["ticksPerQuarter"]
    def show(event):
        return "END" if event is None else f"{event['tick']}@{bytes(event['bytes']).hex()}"
    for track, (left, right) in enumerate(zip_longest(expected["tracks"], actual["tracks"], fillvalue=[])):
        for index, (x, y) in enumerate(zip_longest(left, right)):
            if x and y and abs(x["tick"]*b - y["tick"]*a) <= tolerance*a:
                u, v = x["bytes"], y["bytes"]
                if u == v:
                    continue
            position = (y or x).get("wire_index", index)
            return f"track={track} index={position} expected={show(x)} actual={show(y)} ppq={a}/{b}"
    return ""


def wire_difference(before, after, *, delete_notes=False):
    from .score_performance.wire import inspect_song
    left, right = map(inspect_song, (before, after))
    if delete_notes:
        for track in left["tracks"]:
            track[:] = [e for e in track if e["bytes"][0] >> 4 not in (8, 9)]
    return first_difference(left, right)


def checked_export(expected, actual, *, exact=False):
    from .score_performance import InvalidScore
    from .score_performance.sequence import compare_export
    try:
        worst = compare_export(expected, actual)
    except InvalidScore as error:
        detail = first_difference(expected, actual, tolerance=0 if exact else 1)
        error.args = (f"{error.code} {detail}",)
        raise
    if exact:
        difference = first_difference(expected, actual)
        if difference:
            raise InvalidScore("changed_event " + difference)
    return worst


def aligned_export(raw, plan, exported, *, titles=None, exact=False):
    """Compare an align_project result to the reopened SMF, retaining its coverage evidence."""
    from hashlib import sha256
    from .score_performance.sequence import inspect_song
    require(sha256(raw).hexdigest() == plan["sha256"], "alignment_changed")
    expected, actual = map(inspect_song, (raw, exported))
    source_ppq = 480 if plan.get("baseline") and plan.get("ppq") == 480 else 960
    require((expected["ticksPerQuarter"], actual["ticksPerQuarter"]) == (source_ppq, 480), "wrong_ppq")
    require(expected["format"] == actual["format"] == 1, "changed_layout")
    if len(expected["tracks"]) != len(actual["tracks"]):
        i = min(len(expected["tracks"]), len(actual["tracks"]))
        x, y = [d["tracks"][i][0] if i < len(d["tracks"]) else "END" for d in (expected, actual)]
        raise Refuse(f"changed_layout track={i} index=0 expected={x} actual={y}")
    if titles is not None:
        _logic_tracks(expected, titles, False)
        _logic_tracks(actual, titles, True)
    ramps = []
    for left, right in zip(expected["tracks"], actual["tracks"]):
        if titles is not None and any(e["bytes"][0] != 255 for e in right):
            if len({e["bytes"][0] & 15 for e in right if e["bytes"][0] != 255}) != 1:
                raise Refuse("ambiguous_channel " + first_difference(expected, actual))
        def expression(track):
            return [(e["tick"], "cc", 11, b[2], b[0] & 15) for e in track
                    if (b := e["bytes"])[0] >> 4 == 11 and b[1] == 11]
        points, observed = expression(left), expression(right)
        if exact or source_ppq == 480:
            ramps.append(0)
            continue
        kept, count = without_ramps(points, observed)
        ramps.append(count)
        if count:
            # Preserve duplicate occurrences and every other wire event in file order.
            retained = set(map(id, kept))
            rows = iter(observed)
            right[:] = [e for e in right if (b := e["bytes"])[0] >> 4 != 11 or
                        b[1] != 11 or id(next(rows)) in retained]
    worst = checked_export(expected, actual, exact=exact or source_ppq == 480)
    return dict(maxTicks=float(worst), rampValuesAdded=ramps, alignment=plan,
                reopened=sha256(exported).hexdigest())


def compare(raw, exported):
    ppq, tempo, meters, tracks = events(raw)
    out, after, signatures, observed = events(exported)
    require((ppq, out) == (960, 480), "wrong_ppq")
    require(tempo == [(0, 500000), (7680, 600000)] and len(after) == 2 and
            all(t == 2*u and abs(v-w) <= 5 for (t, v), (u, w) in zip(tempo, after)), "tempo_changed")
    require([(t//2, n, d) for t, n, d in meters] == midi._in_force(signatures), "meter_changed")
    require(tracks.keys() == observed.keys(), "regions_changed")
    names = {line.region: line.name for line in fixture().lines}
    for track in mido.MidiFile(file=io.BytesIO(exported)).tracks[1:]:
        require([e.name for e in track if e.type == "instrument_name"] == [names[track.name]], "instrument_changed")
    errors, rewritten, filled = [], {}, {}
    for name, expected in tracks.items():
        actual = observed[name]
        actual, filled[name] = without_ramps(expected, actual)
        require(len(expected) == len(actual), "event_count_changed:" + name)
        # Pair repeated events in order within each identity. Concurrent
        # controllers need not be serialized in the same order by Logic.
        def ordered(rows):
            return sorted(rows, key=lambda r: (r[1:4], r[0]))
        rewritten[name] = 0
        for a, b in zip(ordered(expected), ordered(actual)):
            require(a[1:4] == b[1:4] and b[4] in (0, a[4]), "event_changed:" + name)
            rewritten[name] += a[4] != b[4]
            errors.append(abs(a[0]/2 - b[0]))
    require(max(errors) <= 1, "event_displaced")
    return dict(ppq=out, tempo=after, events=len(errors), maxTicks=max(errors), toChannel1=rewritten, rampValuesAdded=filled)


def project_hash(path):
    require(path.is_dir(), "missing_project")
    files = {}
    for item in path.rglob("*"):
        require(not item.is_symlink(), "linked_project")
        if item.is_file():
            files[str(item.relative_to(path))] = digest(item)
    require(files, "empty_project")
    return key(files)


def work(s, folder, kind, base, path, hashes):
    from .score_rebuild import exchange, locales
    score = fixture()
    require(base == plain(score), "fixture_changed")
    s.root, s.package, s.created, s.score = path.parent, path, False, score
    s.instruments, s.hashes = host.load_banks(folder, score, hashes)
    s.titles = {line.region: line.name for line in score.lines}
    s.src = s.root / "Import Layout.mid"
    clock = score.clock
    s.meta = dict(lanes={**s.titles, midi.LEAD: None}, digest=publish(s.src, midi.host_import(score)),
                  clock=dict(tempi=clock.tempi, bars=len(clock.tempi), endtick=clock.end, end=clock.starts[-1]))
    source = folder / "Arrangement.mid"
    require(source.read_bytes() == midi.smf(score), "fixture_midi_changed")
    baseline = host.project_mutes(score, kind)
    try:
        s.log("initial", dict(kind=kind, pid=s.pid, midi=s.meta["digest"]))
        s.settings()
        s.create(s.src)
        locales.cut_lead(s)
        locales.remove_empty(s)
        exchange.install(s, {})
        layout = locales.assemble(s)
        s.set_mutes(baseline)
        s.save_as(path, True)
        require(s.doc(s.project()) == path, "save_changed")
        s.restore_collection()
        s.close()
        before = project_hash(path)
        copy = s.root / "Reopen.logicx"
        shutil.copytree(path, copy)
        require(project_hash(copy) == before, "bad_copy")
        s.package, s.created = copy, False
        s.settings()
        s.reopen(copy)
        require(s.doc(s.project()) == copy and locales.verify_headers(s) == layout, "wrong_reopen")
        try:
            host.complete_export(s, "reopened", baseline)
        except Refuse as exc:
            # Session.export demands exact ticks. Only the independent
            # fixture check below allows a one-tick difference.
            if str(exc) not in ("performance_changed", "bends_changed"):
                raise
        report = compare(source.read_bytes(), (s.root / "reopened.mid").read_bytes())
        s.close()
        require(before == project_hash(path) and digest(s.src) == s.meta["digest"], "original_changed")
        put_json(s.root / "result.json", dict(report, project=before, imported=s.meta["digest"]))
        print(report, flush=True)
    finally:
        if not getattr(s, "lost_front", False):
            if s.own and s.created and s.path != path and not path.exists() and s.in_project():
                locales.draft(s)
                s.save_as(s.root / "Unfinished Arrangement.logicx")
                s.restore_collection()
                s.close()
            if s.own and s.path == s.package and s.in_project() and s.doc(s.own) == s.package:
                s.restore_collection()
                s.close()
            if not s.own and not s.windows():
                s.revert_policy()


def plain(score):
    """one_session reads legacy Line fields for bank binding. work checks the full SMF separately."""
    return replace(score, lines=tuple(arrange.Line(**{k: v for k, v in vars(line).items() if k != "bends"})
                                      for line in score.lines))


def run(root, session):
    folder = private_dir(root / "Build" / "roundtrip")
    private_dir(folder / "Draft")
    score = fixture()
    for line in score.lines:
        bank, mapping = runner.program_files(BASE, line)
        dest, record = runner.program_files(folder, line)
        shutil.copytree(bank, dest)
        publish(record, mapping.read_bytes())
    value = asdict(plain(score))
    put_json(folder / "Score/performance.json", dict(score=value, measurements=dict(performance=key(value))))
    put_json(folder / "settings.json", runner.revision())
    put_json(folder / "request.json", dict(project="Roundtrip - Instrumental Rebuild v01"))
    src = folder / "Arrangement.mid"
    before = publish(src, midi.smf(score))
    print("scratch", root, flush=True)
    try:
        return session(folder, work)
    finally:
        require(digest(src) == before, "source_midi_changed")
        print("source MIDI sha256", before, flush=True)


if __name__ == "__main__":
    require(len(sys.argv) == 3 and sys.argv[1] == "--live", "live_argument_required")
    import live_revisions
    import owner_away

    def timeout(*_):
        raise TimeoutError("five-minute slot")

    signal.signal(signal.SIGALRM, timeout)
    signal.alarm(270)  # reserve cleanup time
    owner_away.apply()
    run(Path(sys.argv[2]).resolve(), live_revisions.session)
