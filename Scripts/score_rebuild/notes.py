"""The exported score and the independent transcriptions share only this event vocabulary."""
from collections import Counter, defaultdict
from dataclasses import dataclass
import math

from .storage import require

# GM Level 1 percussion. Extended mappings deliberately stay out of the score.
KIT = dict(enumerate((
    "Acoustic Kick", "Kick", "Side Stick", "Snare", "Clap", "Electric Snare", "Low Floor Tom",
    "Closed Hat", "High Floor Tom", "Pedal Hat", "Low Tom", "Open Hat", "Low Mid Tom",
    "High Mid Tom", "Crash 1", "High Tom", "Ride 1", "China", "Ride Bell", "Tambourine",
    "Splash", "Cowbell", "Crash 2", "Vibraslap", "Ride 2", "High Bongo", "Low Bongo",
    "Mute High Conga", "Open High Conga", "Low Conga", "High Timbale", "Low Timbale",
    "High Agogo", "Low Agogo", "Cabasa", "Maracas", "Short Whistle", "Long Whistle",
    "Short Guiro", "Long Guiro", "Claves", "High Wood Block", "Low Wood Block",
    "Mute Cuica", "Open Cuica", "Mute Triangle", "Open Triangle"
), 35))
UNPITCHED = frozenset(("drums", "percussion"))


@dataclass(frozen=True, order=True)
class Note:
    start: float
    stop: float
    key: int
    velocity: int

    def __post_init__(self):
        require(math.isfinite(self.start) and math.isfinite(self.stop) and 0 <= self.start < self.stop,
                "bad_note_duration")
        require(type(self.key) is int and 0 <= self.key <= 127 and
                type(self.velocity) is int and 1 <= self.velocity <= 127, "bad_midi_value")


def compare(played, reference):
    """Maximum count for an ordered matching with a fixed symmetric window, per exact key."""
    def events(sequence):
        by_key = defaultdict(list)
        for start, key in sequence:
            require(math.isfinite(start) and start >= 0 and type(key) is int and 0 <= key <= 127,
                    "invalid_observation")
            by_key[key].append(start)
        return by_key

    a, b = events(played), events(reference)
    matched, missing, extra = 0, 0, 0
    shifts = []
    for key in sorted(a.keys() | b.keys()):
        left, right = sorted(a[key]), sorted(b[key])
        i = j = 0
        while i < len(left) and j < len(right):
            dt = left[i] - right[j]
            if dt < -.050000000001:
                i += 1
            elif dt > .050000000001:
                j += 1
            else:
                shifts.append(abs(dt) * 1000)
                i += 1
                j += 1
                matched += 1
        extra += len(left)
        missing += len(right)
    total = extra + missing
    return dict(matched=matched, missing=missing - matched, extra=extra - matched,
                precision=matched / extra if extra else None, recall=matched / missing if missing else None,
                f1=2 * matched / total if total else None,
                meanAbsMs=sum(shifts) / matched if matched else None)


def polyphony(rows, end, seconds=float):
    """A simultaneous attack is an identical MIDI tick, irrespective of note length."""
    down, edges = Counter(), Counter()
    keys = defaultdict(set)
    for start, stop, key, velocity in rows:
        require(0 <= start < stop <= end and 0 < velocity <= 127, "invalid_score_event")
        require(key not in keys[start], "duplicate_unison")
        keys[start].add(key)
        down[start] += 1
        edges[start] += 1
        edges[stop] -= 1
    prior = held = maximum = 0
    active = total = chord_time = 0.
    for tick, change in sorted(edges.items()):
        dt = seconds(tick) - seconds(prior)
        require(dt >= 0, "nonmonotone_clock")
        total += dt * held
        if held:
            active += dt
        if held >= 3:
            chord_time += dt
        held += change
        require(held >= 0, "orphan_release")
        maximum = max(maximum, held)
        prior = tick
    length = seconds(end) - seconds(0)
    require(held == 0 and length > 0, "invalid_clock")
    return dict(notes=sum(down.values()), maximum=maximum, mean=total / length,
                soundingMean=total / active if active else 0., largestChord=max(down.values(), default=0),
                attacksTogether=sum(v > 1 for v in down.values()), triads=sum(v >= 3 for v in down.values()),
                secondsWithThree=chord_time, activeSeconds=active,
                kickWithHat=sum(bool(36 in ks and ks.intersection({42, 44, 46})) for ks in keys.values()))
