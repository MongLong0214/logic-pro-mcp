"""Join independent acoustic evidence and optional source MIDI in native frames."""
from bisect import bisect_left, bisect_right
from collections import defaultdict, deque
from dataclasses import dataclass, replace
from fractions import Fraction as Q
from typing import Union

from .timeline import Tempo, insist
from .wire import source_tracks


@dataclass(frozen=True)
class Control:
    frame: int
    number: int  # -1 carries signed, 14-bit pitch wheel data
    value: int
    order: int = 0


@dataclass(frozen=True)
class ControlLane:
    """A source track/channel with its own controls and no matching attack."""
    uid: str
    channel: int
    controls: tuple


@dataclass(frozen=True)
class Note:
    uid: str
    start: int
    end: int
    key: int
    velocity: int
    origin: str
    confidence: float = 1.0
    controls: tuple = ()
    channel: int = 0
    release: int = 0
    zero_off: bool = False
    witnesses: tuple = ()
    parent: str = ""
    layer: str = "main"
    attack_order: int = None
    release_order: int = None


@dataclass(frozen=True)
class Evidence:
    part: str
    role: str
    epoch: Union[int, str]
    recording: str
    notes: tuple
    attacks: tuple
    spans: tuple


def ordered_pairs(left, right, radius, *, separate=True):
    """Sparse order-preserving matching, maximizing count then minimizing total error.

    A node closes a chain of matched events. The prefix tree queries only
    earlier right events. Batch updates keep each left event exclusive.
    """
    insist(list(left) == sorted(left) and list(right) == sorted(right), "unsorted_events")
    tree = [(0, 0, 0)] * (len(right) + 1)
    links = [None]

    def best(k):
        answer = (0, 0, 0)
        while k:
            answer = max(answer, tree[k])
            k -= k & -k
        return answer

    def gap(xs, i):
        return min(xs[i] - xs[i-1] if i else float("inf"),
                   xs[i+1] - xs[i] if i+1 < len(xs) else float("inf"))

    for i, t in enumerate(left):
        updates = []
        for j in range(bisect_left(right, t-radius), bisect_right(right, t+radius)):
            error = abs(t - right[j])
            if separate and error and 2 * error >= min(gap(left, i), gap(right, j)):
                continue
            count, loss, link = best(j)
            links.append((i, j, link))
            updates.append((j+1, (count+1, loss-error, len(links)-1)))
        for k, node in updates:
            while k < len(tree):
                tree[k] = max(tree[k], node)
                k += k & -k
    link = best(len(right))[2]
    result = []
    while link:
        i, j, link = links[link]
        result.append((i, j))
    return list(reversed(result))


def source_notes(song, rate, source, offset=0):
    """Integrate each file's own tempo map, preserving duplicate channel events."""
    ppq, tracks = source_tracks(song)
    clock = Tempo.from_tracks(ppq, tracks)
    result, standalone = [], []
    for lane, track in enumerate(tracks):
        open_notes = defaultdict(deque)
        points = defaultdict(list)
        notes = []
        for order, (tick, msg) in enumerate(track):
            at = offset + round(rate * clock.seconds(Q(tick, ppq)))
            if msg.type in ("pitchwheel", "control_change"):
                number, value = (-1, msg.pitch) if msg.type == "pitchwheel" else (msg.control, msg.value)
                points[msg.channel].append(Control(at, number, value, order))
            elif msg.type in ("note_on", "note_off"):
                key = (msg.channel, msg.note)
                if msg.type == "note_on" and msg.velocity:
                    open_notes[key].append((at, order, msg.velocity))
                else:
                    insist(open_notes[key], "unpaired_release", lane=lane, key=msg.note)
                    start, rank, velocity = open_notes[key].popleft()
                    insist(at >= start, "negative_duration")
                    notes.append(Note(f"{source}/{lane}/{rank}", start, at, msg.note,
                                      velocity, source, channel=msg.channel, release=msg.velocity,
                                      zero_off=msg.type == "note_on", attack_order=rank, release_order=order))
        insist(not any(open_notes.values()), "hanging_note", lane=lane)
        streams = {channel: tuple(values) for channel, values in points.items()}
        result.extend(replace(note, controls=streams.get(note.channel, ())) for note in notes)
        played = {note.channel for note in notes}
        for channel, controls in streams.items():
            if channel not in played:
                standalone.append(ControlLane(f"{source}/{lane}/cc{channel}", channel, controls))
    return sorted(result, key=lambda n: (n.start, n.key)) + standalone


def _notes(events):
    return [event for event in events if not isinstance(event, ControlLane)]


def pitch_pairs(expected, observed, tolerance, *, separate=False):
    matches = []
    for key in sorted({n.key for n in expected}):
        x = sorted((n.start, i) for i, n in enumerate(expected) if n.key == key)
        y = sorted((n.start, j) for j, n in enumerate(observed) if n.key == key)
        for i, j in ordered_pairs([a for a, _ in x], [b for b, _ in y], tolerance, separate=separate):
            matches.append((x[i][1], y[j][1]))
    return matches


def accuracy(expected, observed, rate, *, drums=False):
    expected, observed = _notes(expected), _notes(observed)
    matched = pitch_pairs(expected, observed, round(rate * (.02 if drums else .05)))
    return dict(matches=len(matched), expected=len(expected), inferred=len(observed),
                precision=len(matched)/max(len(observed), 1), recall=len(matched)/max(len(expected), 1))


def reconcile(evidence, proposed, rate):
    """Retain source articulation only where it matches a distinct acoustic note."""
    events = _notes(evidence.notes)
    tolerance = round(rate * (.02 if evidence.role == "drums" else .04))
    seen = {}
    for note in proposed:
        insist(note.uid not in seen or note == seen[note.uid], "conflicting_observation", event=note.uid)
        seen[note.uid] = note
    source = _notes(seen.values())
    pairs = dict(pitch_pairs(events, source, tolerance, separate=True))
    output = []
    for i, event in enumerate(events):
        if i in pairs:
            note = source[pairs[i]]
            end = event.start if note.start == note.end else max(event.start, note.end)
            output.append(replace(note, start=event.start, end=end,
                                  confidence=event.confidence, witnesses=(event.uid, note.uid)))
        else:
            output.append(replace(event, witnesses=(event.uid,)))
    residual = []
    matched = set(pairs.values())
    for index, note in enumerate(source):
        if index in matched:
            continue
        octave = any(abs(item.start-note.start) <= tolerance and abs(item.key-note.key) == 12
                     for item in events)
        residual.append(dict(event=note.uid, reason="octave_disagreement" if octave else "unconfirmed_source"))
    output.extend(item for item in seen.values() if isinstance(item, ControlLane))
    return output, residual


def validate_coverage(clock, epoch, required, evidence, performances, *, analysis_ends=None, attack_frames=None):
    """Reject unsupported edits, incomplete observations and uncovered audible time."""
    # Offline observations carry a nonempty revision, host observations
    # an unsigned project epoch. Never equate booleans with those epochs.
    insist((type(epoch) is int and 0 <= epoch < 2**64)
            or (type(epoch) is str and epoch.strip()), "epoch_mismatch")
    required = list(required)
    insist(required and len(set(required)) == len(required), "duplicate_part")
    insist(len({row.part for row in evidence}) == len(evidence) and
            len({row.recording for row in evidence}) == len(evidence), "duplicate_observation")
    insist(set(required) == {row.part for row in evidence} == set(performances), "incomplete_parts")
    identifiers = set()
    by_part = {}
    for row in evidence:
        part = row.part
        insist(type(row.epoch) is type(epoch) and row.epoch == epoch, "epoch_mismatch", part=part)
        insist(row.role in ("tonal", "bass", "drums", "midi", "noise"), "unsupported_role", part=part)
        insist(row.recording and row.spans, "silent_substitution", part=part)
        observed = _notes(row.notes)
        insist(observed, "missing_attack" if row.attacks else "unaccounted_span", part=part)
        insist(len(set(n.uid for n in row.notes)) == len(row.notes), "duplicate_observation", part=part)
        notes = _notes(performances[part])
        for lane in performances[part]:
            if isinstance(lane, ControlLane):
                insist(lane.uid and lane.uid not in identifiers and lane.controls,
                        "invalid_control_lane", part=part)
                identifiers.add(lane.uid)
        primaries = {n.uid: n for n in notes if not n.parent}
        for note in notes:
            insist(note.uid and note.uid not in identifiers, "duplicate_note", event=note.uid)
            identifiers.add(note.uid)
            insist(0 <= note.start <= note.end <= clock.frames and note.start < clock.frames and 0 <= note.key < 128
                    and 0 < note.velocity < 128 and 0 <= note.release < 128
                    and 0 < note.confidence <= 1 and note.origin, "invalid_note", event=note.uid)
            if note.parent:
                parent = primaries.get(note.parent)
                insist(parent and note.layer != parent.layer and note.start == parent.start
                        and note.end == parent.end and note.key == parent.key,
                        "unlinked_layer", event=note.uid)
        pad = round(clock.rate * (.02 if row.role == "drums" else .04))
        ordered = sorted(primaries.values(), key=lambda n: (n.start, n.end))
        starts = sorted({note.start for note in ordered})
        hits = {i for i, _ in ordered_pairs(row.attacks, starts, pad, separate=False)}
        for i, attack in enumerate(row.attacks):
            insist(0 <= attack < clock.frames and i in hits,
                    "missing_attack", part=part, frame=attack)
        matched = pitch_pairs(observed, ordered, pad)
        supported = {i for i, _ in matched}
        for i, note in enumerate(observed):
            if i not in supported:
                octave = any(abs(n.key-note.key) == 12 and abs(n.start-note.start) <= pad for n in ordered)
                insist(False, "octave_disagreement" if octave else "unaccounted_note",
                        part=part, frame=note.start, key=note.key)
        insist(len(matched) == len(ordered), "unconfirmed_note", part=part)
        # Merge note intervals once, allowing only the measurement tolerance
        # for onset and release uncertainty. A new span cannot hide in a gap.
        # Coverage may borrow the end of a separately measured, uniquely
        # matched decay. The MIDI release itself stays at the source tick.
        decays = {}
        if any(n.start == n.end for n in ordered):
            decays = {j: observed[i].end for i,j in pitch_pairs(observed, ordered, pad, separate=True)
                      if (i,j) in matched and ordered[j].start == ordered[j].end
                      and ordered[j].start < observed[i].end <= clock.frames}
        unions = []
        for index, n in enumerate(ordered):
            end = decays.get(index, max(n.start + 1, n.end))
            if analysis_ends is not None:
                analysis_ends[n.uid] = end
            if unions and unions[-1][1] + pad >= n.start:
                unions[-1][1] = max(unions[-1][1], end)
            else:
                unions.append([n.start, end])
        cursor = 0
        for a, b in sorted(row.spans):
            while cursor < len(unions) and unions[cursor][1] + pad < b:
                cursor += 1
            insist(0 <= a < b <= clock.frames and cursor < len(unions)
                    and unions[cursor][0] - pad <= a and b <= unions[cursor][1] + pad,
                    "unaccounted_span", part=part, start=a, end=b)
        if attack_frames is not None:
            attack_frames.update((ordered[j].uid, int(observed[i].start)) for i,j in matched)
        by_part[part] = dict(recording=row.recording, events=len(ordered), layers=len(notes)-len(ordered),
                             attacks=len(row.attacks), spans=len(row.spans))
    return by_part
