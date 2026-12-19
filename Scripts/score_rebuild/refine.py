"""Use supplied MIDI as the performance. Audio can corroborate or trim each event."""

from collections import Counter, defaultdict
import json
from dataclasses import replace
import os
from pathlib import Path
import re

import numpy as np
from scipy.ndimage import gaussian_filter1d, median_filter
from scipy.signal import find_peaks

from . import arrange, inventory, performance, polyphony
from .beat import PPQ
from .notes import UNPITCHED, Note
from .storage import Refuse, digest, key, require

RATE = polyphony.RATE


class MissingMidiParts(Refuse):
    """Keep local stem labels separate from the stable failure reason."""

    def __init__(self, missing, skipped):
        super().__init__("missing_midi_part")
        self.missing = missing
        self.skipped = skipped


def bind(song, source):
    source = Path(source).absolute()
    separate = source.is_dir()
    paths = inventory.export_paths(source)
    require(len(paths) <= 512, "missing_or_excess_midi")
    exports = tuple(inventory.File(p, digest(p)) for p in paths)
    selected = {}
    # Audible parts every transcription fallback left empty (stage_midi): muted with reason no_transcribable_notes.
    # They stay in the song, so D still scores their stems.
    marker = source.with_name(source.name + "-untranscribable.json")
    untranscribable = set(json.loads(marker.read_text())["parts"]) if separate and marker.exists() else set()
    parts = [replace(p, muted=p.clip is not None and (p.name in untranscribable or inventory.silent(p.clip, song.mix)))
             for p in song.parts]
    pending = []
    by_name = {inventory.normalized(part.name): i for i, part in enumerate(parts)}
    require(len(by_name) == len(parts), "ambiguous_stems")
    for export in exports:
        # A numbered file is one instrument even when each channel lives on
        # its own anonymous track. Only combined exports use track names.
        lanes = inventory.lanes(export, per_part=separate, stems=frozenset(by_name))
        for name, rows in lanes.items():
            if inventory.vocal(name):
                continue
            clean = inventory.label(Path(name + ".mid"))
            pending.append((clean, rows, by_name.get(inventory.normalized(clean))))

    # An exact match takes precedence even if a generic track comes first.
    reserved = {index for _, _, index in pending if index is not None}
    for clean, rows, index in pending:
        if index is None:
            role = inventory.family(clean)
            family = [i for i, part in enumerate(song.parts)
                      if role != "instrument" and part.role == role]
            if family:
                if len(family) > 1:
                    # A qualified name may denote an alternate take of a reserved stem.
                    require(re.fullmatch(dict(inventory.FAMILIES)[role], clean, re.I),
                            "ambiguous_midi_part")
                remaining = [i for i in family if i not in reserved]
                require(len(remaining) == 1, "ambiguous_midi_part")
                index = remaining[0]
            else:
                index = len(parts)
                parts.append(inventory.Part(clean, role, None, (), muted=True))
        require(index not in selected, "ambiguous_midi_part")
        require(rows, "empty_midi")
        # Several channels may double one strike. Preserve its strongest
        # attack and longest release before estimating the dynamics.
        strikes = {}
        for note in rows:
            identity = note.start, note.key
            old = strikes.get(identity, note)
            strikes[identity] = replace(note, velocity=max(old.velocity, note.velocity),
                                        stop=max(old.stop, note.stop))
        selected[index] = tuple(sorted(strikes.values()))
    uncovered = [part for i, part in enumerate(parts) if i not in selected]
    missing = [part.name for part in uncovered if not part.muted]
    skipped = [part.name for part in uncovered if part.muted]
    if missing:
        raise MissingMidiParts(missing, skipped)
    require(paths, "missing_or_excess_midi")
    identity = key([song.digest, "refine", separate, [(p.path.name, p.sha) for p in exports]]
                   + ([sorted(untranscribable)] if untranscribable else [])
                   + (["as-is"] if os.environ.get("LPM_MIDI_ASIS") == "1" else []))
    return replace(
        song,
        parts=tuple(parts),
        supplied=tuple(selected.get(i, ()) for i in range(len(parts))),
        exports=exports,
        export_folder=source if separate else None,
        skipped=tuple(skipped),
        digest=identity,
    )


# Simultaneous notes a single score line can hold; arrange.make refuses more.
VOICE_CAP = {"bass": 1, "guitar": 6}


def as_is(rows, role, clock, duration):
    """Keep every supplied note with its key, onset and velocity.

    Only stops change, and only where the score cannot hold the note otherwise:
    at the song end, at a same-key retrigger, and at a new onset beyond the
    line's voice cap (bass 1, guitar 6). The earliest sounding note yields, as
    a retrigger does in performance.tidy. Onsets and stops are still rounded to
    score ticks by arrange.make. A note that cannot be kept losslessly refuses
    the song with a specific reason.
    """
    if not rows:
        return [], dict(reason="below_threshold_without_midi")
    counts = Counter()
    notes = []
    cap = VOICE_CAP.get(role)

    def trim(old, stop):
        require(clock.tick(old.start) < clock.tick(stop), "as_is_note_too_short")
        return replace(old, stop=stop)

    for n in sorted(rows):
        require(arrange.legal(role, n.key), "as_is_illegal_pitch")
        require(n.start < duration, "as_is_onset_after_end")
        if n.stop > duration:
            n = trim(n, duration)
            counts["trimmedAtEnd"] += 1
        for j, old in enumerate(notes):
            if old.key == n.key and old.stop > n.start:
                notes[j] = trim(old, n.start)
                counts["trimmedAtRetrigger"] += 1
        while cap:
            sounding = [j for j, old in enumerate(notes) if old.stop > n.start]
            if len(sounding) < cap:
                break
            j = min(sounding, key=lambda j: notes[j].start)
            notes[j] = trim(notes[j], n.start)
            counts["trimmedAtVoiceCap"] += 1
        notes.append(n)
    for n in notes:
        require(clock.tick(n.start) < clock.tick(n.stop), "as_is_note_too_short")
    return notes, dict(method="as_is", supplied=len(rows), emitted=len(notes), normalised=dict(counts))


def edit_only(rows, role, duration):
    if not rows:
        return [], dict(reason="below_threshold_without_midi")
    legal = [n for n in rows if arrange.legal(role, n.key) and n.velocity > 1]
    notes = performance.tidy(legal, role, duration, voice_limit=5)
    if not notes:
        # A part without an audible stem is optional: abstain instead of refusing the song.
        return [], dict(reason="no_editable_notes", supplied=len(rows))
    return notes, dict(method="midi_only", supplied=len(rows), emitted=len(notes))


def _attacks(x, rate, drum=False):
    hop = round(rate * 0.005)
    size = hop * 6
    pad = np.pad(x, ((size // 2, size // 2), (0, 0)))
    frames = np.lib.stride_tricks.sliding_window_view(pad, size, axis=0)[::hop]
    window = np.hanning(size).astype("f")
    changes = []
    for i in range(0, len(frames), 256):
        spec = np.linalg.norm(np.fft.rfft(frames[i : i + 256] * window, axis=-1), axis=1)
        changes.append(spec.astype("f"))
    a = np.concatenate(changes)
    # Compress slowly varying spectral colour without boosting the noise floor.
    ceiling = np.percentile(a, 98, axis=0)
    a /= np.maximum(ceiling, max(ceiling.max() * 0.012, 1e-9)) ** 0.55
    rise = np.maximum(0.0, a - np.pad(a, ((3, 0), (0, 0)))[:-3])
    novelty = gaussian_filter1d(np.linalg.norm(rise, axis=1), 1.2)
    local = median_filter(novelty, size=39)
    noise = median_filter(abs(novelty - local), size=39)
    peak = np.percentile(novelty, 99.5)
    threshold = np.maximum(peak * 0.085, local + 4 * noise)
    indices = find_peaks(novelty, height=threshold, prominence=peak * 0.063, distance=12 if drum else 17)[0]
    return np.maximum(0, indices * hop - round(0.006 * rate))


def bass_pitch(note, strength, fund):
    """Check an existing bass attack before a wrong key can shorten its release."""
    start = round(note.start * 100)
    # Ignore the transient and never borrow support from the next note.
    span = slice(start + 3, min(start + 19, round(note.stop * 100)))
    window = strength[span]
    if len(window) < 8:
        return note.key
    prior = slice(max(0, start - 11), max(0, start - 3))
    # The octave can be loud even when the lower note is correct. Its third
    # harmonic is not part of the upper note's own harmonic series.
    lower = note.key - 12
    if arrange.legal("bass", lower) and lower + 19 < fund.shape[1]:
        peaks = fund[span]
        root = peaks[:, lower]
        level = np.median(root)
        present = ((root > .5 * peaks[:, note.key]) & (root > .35 * level)
                   & (peaks[:, lower + 19] > .12 * root))
        past = fund[prior, lower]
        if (level >= max(.001, .5 * np.median(peaks.max(axis=1))) and present.mean() >= .8
                and (not len(past) or np.median(past) <= .35 * level)):
            return lower
    winners = window.argmax(axis=1)
    candidate = int(np.bincount(winners).argmax())
    # A strong second harmonic alone is no reason to move up an octave.
    if candidate - note.key not in (-12, -2, -1, 1, 2) or not arrange.legal("bass", candidate):
        return note.key
    level = np.median(window[:, candidate])
    if (np.mean(winners == candidate) < .8 or level < .001
            or level < 6 * np.median(window[:, note.key])):
        return note.key
    before = strength[prior, candidate]
    if len(before) and np.median(before) > .35 * level:
        return note.key
    return candidate


def repair(x, role, supplied):
    """Measure attacks at 5 ms and pitched decay at 10 ms, retaining the original clock in seconds."""
    kit = role in UNPITCHED
    slow = role in ("strings", "synth", "effects")
    duration = len(x) / RATE
    counts = Counter()
    if not np.any(x):
        return [], {"reason": "silent"}
    hits = _attacks(x, RATE, kit) / RATE
    if not kit:
        fund, strength = polyphony._partials(x, role == "bass")
    proposals = []
    last_pick = {}
    for index, n in enumerate(supplied):
        if not arrange.legal(role, n.key) or n.velocity <= 1 or n.start >= duration:
            counts["invalid"] += 1
            continue
        if not kit and n.stop - n.start < 0.018:
            counts["noise"] += 1
            continue
        i = int(np.searchsorted(hits, n.start))
        near = min(hits[max(0, i - 1) : i + 1], key=lambda t: abs(t - n.start), default=None)
        attack = near is not None and abs(near - n.start) <= (0.016 if slow else 0.038)
        start = float(near) if attack else n.start
        stop = min(duration, max(n.stop, start + (0.065 if kit else 0.055)))
        if stop <= start:
            continue
        if role == "bass" and attack:
            end = min(n.stop, supplied[index + 1].start) if index + 1 < len(supplied) else n.stop
            if end > n.start:
                key = bass_pitch(replace(n, stop=end), strength, fund)
                if key != n.key:
                    n = replace(n, key=key)
                    counts["pitchCorrections"] += 1
        if kit:
            span = x[int(start * RATE) : int(min(duration, start + 0.055) * RATE)]
            energy = float(np.max(abs(span), initial=0))
            if energy < 0.0001 or (not attack and n.velocity < 48):
                counts["ghost"] += 1
                continue
        else:
            a = round(start * 100)
            power = strength[:, n.key]
            before = power[max(0, a - 12) : max(0, a - 2)]
            level = power[a : round(stop * 100)]
            energy = float(np.max(level[:28 if slow else 12], initial=0))
            prior = float(np.median(before)) if len(before) else 0.0
            # A quiet new attack can be authentic. Require evidence of decay or
            # absence before discarding a note without an independent transient.
            # Slow envelopes can bloom inside the preceding chord's decay.
            # Keep a sustained strike supported by audible pitched energy
            # even if a broadband transient cannot pinpoint the attack.
            sustain = slow and len(level) >= 16 and n.velocity >= 56 and energy > 0.4 * prior
            if sustain and np.all(np.diff(level[:28]) <= 0):
                sustain = False
            if not attack and (energy < 0.00007 or (not sustain and energy <= 1.12 * prior)):
                counts["ghost"] += 1
                continue
            if role == "guitar":
                # A pick on a different string can coincide with the tail of
                # this pitch. Keep quiet restrikes with their own energy rise.
                if n.key in last_pick:
                    previous, peak = last_pick[n.key]
                    if (0 <= n.start - previous.stop <= .25 and n.stop - n.start <= .16
                            and n.velocity <= .6 * previous.velocity and energy <= .2 * peak
                            and energy <= max(.00007, 1.5 * prior)):
                        counts["ghost"] += 1
                        continue
                last_pick[n.key] = n, energy
            low = level < 0.235 * np.maximum.accumulate(level)
            edges = np.diff(np.r_[0, low, 0])
            for left, right in zip(np.flatnonzero(edges > 0), np.flatnonzero(edges < 0)):
                if left >= 6 and right - left >= 7:
                    stop = float(a + left) * 0.01
                    counts["trimmed"] += 1
                    break
        proposals.append((Note(start, stop, n.key, n.velocity), energy))
    if role == "bass":
        # Resolve competing pitches before monophonic release clipping. A
        # shared broadband transient alone cannot identify the sounding key.
        winners = []
        for pair in sorted(proposals):
            n, energy = pair
            if winners and n.start - winners[-1][0].start < 0.035:
                old, previous = winners[-1]
                if (energy + 0.0001) * n.velocity > (previous + 0.0001) * old.velocity:
                    winners[-1] = pair
                counts["competing"] += 1
            else:
                winners.append(pair)
        proposals = winners
    observed = performance.velocities([(n.start, n.stop, n.key, e) for n, e in proposals])
    adjusted = [
        replace(n, velocity=round(0.75 * n.velocity + 0.25 * v.velocity))
        for (n, _), v in zip(proposals, observed)
    ]
    limit = {"woodwinds": 5, "strings": 5, "synth": 5, "keyboard": 5, "effects": 5}.get(role)
    result = performance.tidy(adjusted, role, duration, voice_limit=limit)
    return result, dict(
        method="refine",
        supplied=len(supplied),
        emitted=len(result),
        collisions=len(adjusted) - len(result),
        **counts,
    )


def regularize(clock, line):
    """Consolidate near-grid attacks and trim small release variations."""
    def snap(tick):
        # Only move attacks close to a straight or triplet subdivision.
        choices = [round(tick / step) * step for step in (PPQ // 8, PPQ // 6)]
        closest = min(choices, key=lambda t: abs(t - tick))
        if abs(closest - tick) <= 10 and abs(clock.seconds(closest) - clock.seconds(tick)) <= .008:
            return closest
        # A soft envelope has less onset precision than a picked string.
        # Keep its off-grid phrasing at 120 steps per quarter note.
        if line.role in ("strings", "synth"):
            resolution = PPQ // 120
            return round(tick / resolution) * resolution
        return tick

    groups = defaultdict(list)
    for start, stop, key, velocity in line.rows:
        # Apply the same monotone grid to releases and attacks. Moving only
        # the second attack can turn a tiny gap into an overlapping unison.
        on, end = snap(start), snap(stop)
        if end <= on:
            on, end = start, stop
        # Shorten by less than one subdivision so releases never run into
        # the next voice. Preserve very short percussion articulations.
        step = PPQ // 48
        length = (end - on) // step * step
        if length >= 2 * step and clock.seconds(end) - clock.seconds(on + length) <= .016:
            end = on + length
        tier = min(127, max(8, (velocity + 4) // 8 * 8))
        groups[on // clock.bar].append((on, end, key, tier))

    # Measure density across the sounding span. A short fill may be much
    # busier than its surrounding phrase. Keep the boundaries so thinning
    # cannot shrink the span, then share the budget across occupied bars.
    rows = [row for group in groups.values() for row in group]
    limit = {"woodwinds": 12, "strings": 15, "effects": 18, "synth": 18}.get(line.role)
    if limit and rows:
        first = min(rows, key=lambda r: (r[0], -r[3]))
        last = max(rows, key=lambda r: (r[1], r[3]))
        budget = limit * max(clock.bar, last[1] - first[0]) // clock.bar
        if len(rows) > budget:
            ranked = []
            for group in groups.values():
                for rank, row in enumerate(sorted(group, key=lambda r: -r[3])):
                    priority = -1 if row in (first, last) else rank
                    ranked.append((priority, -row[3], row))
            rows = [row for _, _, row in sorted(ranked)[:budget]]
    return replace(line, rows=tuple(sorted(rows)), cc=line.cc)
