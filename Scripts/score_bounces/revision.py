"""Read both exported scores, including the absolute times of non-note events."""
from collections import Counter
from hashlib import sha256
import struct

from ..score_performance.wire import read_song
from .plan import RenderError, check, digest


def _lanes(raw):
    check(isinstance(raw, bytes) and raw, "invalid_score")
    try:
        song, wire = read_song(raw)
    except (OSError, EOFError, IndexError, KeyError, ValueError, TypeError, struct.error):
        raise RenderError("invalid_score") from None

    retained = []
    played = {}
    names = set()
    for index, (lane, events) in enumerate(zip(song.tracks, wire["tracks"])):
        check(lane and lane[-1].type == "end_of_track"
              and sum(m.type == "end_of_track" for m in lane) == 1, "invalid_track")
        # Keep conductor events in order. A separate conductor needs no instrument.
        conductor = index == 0 and song.type == 1 and all(m.is_meta for m in lane)
        labels = [m.name for m in lane if m.type == "track_name"]
        if not conductor:
            check(len(labels) == 1 and labels[0].strip() and labels[0] not in names,
                  "ambiguous_tracks")
            names.add(labels[0])
        kept = []
        active = Counter()
        count = 0
        for msg, event in zip(lane, events):
            if msg.type not in ("note_on", "note_off"):
                kept.append(event)
                continue
            note = (msg.channel, msg.note)
            if msg.type == "note_on" and msg.velocity:
                count += 1
                active[note] += 1
            else:
                check(active[note] > 0, "unpaired_note")
                active[note] -= 1
        check(not any(active.values()), "unpaired_note")
        if count:
            played[labels[0]] = count
        retained.append(kept)
    return dict(wire, tracks=retained), names, played


def score_pair(primary, empty, parts):
    """Return a control digest only for an independently verified notes-only deletion."""
    base, names, played = _lanes(primary)
    clean, other, remaining = _lanes(empty)
    expected = {track for row in parts.values() for track in row["tracks"]}
    check(names == other == expected, "track_coverage")
    check(not remaining and base == clean, "control_mismatch")
    check(all(any(track in played for track in row["tracks"]) for row in parts.values()),
          "missing_part_notes")
    return dict(score=sha256(primary).hexdigest(), empty_score=sha256(empty).hexdigest(),
                controls=digest(base), removed=sum(played.values()))


def file_digests(files):
    """Hash fresh project data and every supplied MIDI file, never host hash labels."""
    check(isinstance(files, dict) and {"project", "source", "inputs", "voices", "revision"} <= files.keys(),
          "target_changed")
    check(any(isinstance(k, str) and k.startswith("midi/") and k[5:] for k in files), "target_changed")
    check(all(isinstance(k, str) and k and isinstance(v, bytes) and v for k, v in files.items()),
          "target_changed")
    return {k: sha256(v).hexdigest() for k, v in files.items()}


def confirm_inputs(host, plan):
    """The host re-reads the immutable project and input set and exports both scores."""
    state = host.read_inputs()
    check(isinstance(state, dict), "missing_inputs")
    check(file_digests(state.get("files")) == plan.get("files"), "target_changed")
    for key in ("source", "inputs", "voices"):
        check(state.get(key) == plan[key], "source_changed")
    result = score_pair(state.get("primary"), state.get("empty"), plan["parts"])
    check(all(result[k] == plan[k] for k in ("score", "empty_score", "controls")),
          "changed_score")
    return result
