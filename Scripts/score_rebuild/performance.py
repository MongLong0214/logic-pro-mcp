"""Musical event decisions. All edits preserve key meaning independently of instrument loading."""
from collections import defaultdict
from dataclasses import replace
import math

import numpy as np

from .notes import KIT, Note, UNPITCHED, compare


def candidate(notes, alternatives):
    """Score alternate takes by one-to-one pitch and onset agreement with the audio."""
    target = [(n.start, n.key) for n in notes]
    quality = [compare([(n.start, n.key) for n in seq], target) for seq in alternatives]
    if not quality:
        return [], dict(takes=quality, choice=None)
    choice = max(range(len(quality)), key=lambda i: quality[i]["f1"] or 0.)
    result = dict(takes=quality, choice=choice)
    if (quality[choice]["f1"] or 0.) < .07:
        result["choice"] = None
        result["reason"] = "insufficient_acoustic_agreement"
        return [], result
    return alternatives[choice], result


def velocities(observations):
    """Map measured strike strength to a playable range, without encoding sample numbers."""
    if not observations:
        return []
    power = np.array([20 * math.log10(max(1e-10, r[3])) for r in observations])
    center = float(np.percentile(power, 60))
    spread = max(12., float(np.percentile(power, 95) - np.percentile(power, 15)))
    v = np.clip(np.rint(79 + (power - center) * min(3.5, 63 / spread)), 22, 123)
    return [Note(float(t), float(end), int(key), int(strength))
            for (t, end, key, _), strength in zip(observations, v)]


def tidy(events, role, duration, *, voice_limit=None):
    """Coalesce true unisons, align shared attacks and release the previous note at a retrigger."""
    if not events:
        return []
    unpitched = role in UNPITCHED
    grouping = .023 if unpitched else .031
    minimum = .019 if unpitched else .050
    maximum = {"guitar": 6, "bass": 1, "lead": 1, "drums": 5, "percussion": 4}.get(role, 10)
    if voice_limit is not None:
        maximum = min(maximum, voice_limit)
    by_key = defaultdict(list)
    for n in sorted(events):
        if (unpitched and n.key not in KIT) or n.start >= duration:
            continue
        seq = by_key[n.key]
        if seq and n.start - seq[-1].start < (.042 if unpitched else .069):
            old = seq[-1]
            seq[-1] = replace(old, stop=max(old.stop, n.stop), velocity=max(old.velocity, n.velocity))
        else:
            seq.append(n)
    events = sorted(n for seq in by_key.values() for n in seq)
    # Chords keep separate note lengths. A guitar strum remains spread if the
    # pick crosses the strings more slowly than the coincidence window.
    aligned = []
    i = 0
    while i < len(events):
        j = i + 1
        while maximum > 1 and j < len(events) and events[j].start - events[i].start <= grouping:
            j += 1
        group = events[i:j]
        at = float(np.median([n.start for n in group]))
        if unpitched:
            at = min((n.start for n in group if n.key in (36, 38)), default=at)
        for n in group:
            end = min(n.stop, duration)
            if end - at >= minimum:
                aligned.append(replace(n, start=at, stop=end))
        i = j
    live = {}
    out = []
    for n in sorted(aligned, key=lambda e: (e.start, -e.velocity, e.key)):
        live = {k: i for k, i in live.items() if out[i].stop > n.start}
        conflicts = [n.key] if n.key in live else []
        if role == "drums" and n.key in (42, 44, 46):
            conflicts = [key for key in live if key in (42, 44, 46)]
        if maximum == 1:
            conflicts = list(live)
        if not conflicts and len(live) >= maximum:
            weakest = min(live.values(), key=lambda j: out[j].velocity)
            if out[weakest].velocity >= n.velocity:
                continue
            conflicts = [out[weakest].key]
        for k in conflicts:
            j = live.pop(k)
            prev = out[j]
            out[j] = replace(prev, stop=n.start) if n.start - prev.start >= minimum else None
        live[n.key] = len(out)
        out.append(n)
    return sorted(e for e in out if e is not None)


def voices(notes, family):
    """Separate a sustained chord bed from an independently moving top voice."""
    if family != "synth" or not notes:
        return [("", notes)]
    active = []
    melody = []
    bed = []
    down = defaultdict(list)
    for n in notes:
        down[n.start].append(n)
    for attack, group in sorted(down.items()):
        active = [n for n in active if n.stop > attack]
        top = max(group, key=lambda n: n.key)
        others = [n for n in active + group if n is not top and n not in melody[-1:]]
        different = bool(others and top.key - max(x.key for x in others) >= 5)
        separate = len(group) == 1 or (different and top.stop - attack < .70)
        free = not melody or melody[-1].stop <= attack + .002
        if free and separate and (different or (not others and top.stop - attack <= 1.3)):
            if melody and melody[-1].stop > attack:
                melody[-1] = replace(melody[-1], stop=attack)
            melody.append(top)
            bed.extend(n for n in group if n != top)
        else:
            bed.extend(group)
        active.extend(group)
    if len(melody) >= 4 and len(bed) >= 5:
        return [("Pad", sorted(bed)), ("Lead", melody)]
    label = "Pad" if len(bed) > len(melody) else "Lead"
    return [(label, notes)]
