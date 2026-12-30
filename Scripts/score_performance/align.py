"""Recover conductor changes for a complete, separately identified Logic export."""
from collections import defaultdict, deque
from fractions import Fraction as Q
from hashlib import sha256
import json
import subprocess

import numpy as np

from .performance import Note, ordered_pairs, validate_coverage
from .sequence import split_layout
from .wire import conductor_value, inspect_song, payload, read_song
from .sound import infer, recording_digest, regions
from .timeline import InvalidScore, Timeline, insist, tick


def _observed(data, baseline, parts):
    insist(baseline["source"] and baseline["project"] and baseline["source"] != baseline["project"]
            and sha256(data).hexdigest() == baseline["export"], "changed_project")
    song, before = read_song(data)
    conductor, music = split_layout(before)
    changes = {}
    for event in conductor:
        raw = event["bytes"]
        if raw[1] in (81, 88):
            key = event["tick"], raw[1]
            # Some exports repeat identical conductor chunks. A disagreement
            # at a shared position cannot be resolved by track order.
            value = conductor_value(raw)
            insist(changes.setdefault(key, value) == value, "ambiguous_conductor")
    epoch = baseline.get("epoch")
    insist(type(epoch) is int and 0 <= epoch < 2**64, "epoch_mismatch")
    rows = baseline["tracks"]
    slots = {row["slot"]: row for row in rows}
    # Named but completely empty regions retain a lane without claiming
    # any acoustic evidence. A controller-only lane still needs a binding.
    active = {slot for slot, events in music.items() if any(e["bytes"][0] != 255 for e in events)}
    insist(len(rows) == len(slots) and set(slots) == active
            and parts and {r["part"] for r in rows} == set(parts), "incomplete_parts")
    insist(len({r["region"] for r in rows}) == len(rows) and len({r["strip"] for r in rows}) == len(rows)
            and all(r["region"] and r["strip"] and type(r.get("epoch")) is int and r["epoch"] == epoch
                    for r in rows),
            "epoch_mismatch")
    notes, markers = {}, []
    quarters = defaultdict(set)
    for index, track in enumerate(song.tracks):
        pending = defaultdict(deque)
        for ordinal, msg in enumerate(track):
            at = before["tracks"][index][ordinal]["tick"]
            if msg.type == "marker":
                markers.append((msg.text, Q(at, song.ticks_per_beat)))
            if index not in active:
                continue
            insist(msg.type not in ("program_change", "sysex"),
                    "unsupported_part_event")
            if msg.type not in ("note_on", "note_off"):
                continue
            slot = slots[index]
            key = msg.channel, msg.note
            if msg.type == "note_on" and msg.velocity:
                uid = f"{index}/{ordinal}"
                pending[key].append(uid)
                quarters[slot["part"]].add(Q(at, song.ticks_per_beat))
                notes[uid] = dict(slot=index, region=slot["region"], strip=slot["strip"],
                                  part=slot["part"], key=msg.note, channel=msg.channel+1,
                                  velocity=msg.velocity, start=at, parent=uid, layer="main")
            else:
                insist(pending[key], "unpaired_release")
                note = notes[pending[key].popleft()]
                insist(at >= note["start"], "invalid_note")
                note.update(end=at, release=msg.velocity, zero_off=msg.type=="note_on")
        insist(not any(pending.values()), "hanging_note")
    # Bound controller lanes belong to the part but contribute no attacks.
    # Every audible reference part still needs at least one played note.
    insist(set(quarters) == set(parts), "empty_part")
    return before, conductor, music, quarters, notes, markers


def _pulses(samples, rate, frames):
    insist(samples.shape == (frames, 2) and np.isfinite(samples).all(), "changed_clock")
    spans, times = regions(samples, rate, percussive=True)
    insist(spans and times, "silent_substitution")
    # A support boundary is rounded down to the start of a detector hop.
    # Recover the first active sample in that hop before fitting a pickup.
    starts = {start for start, _ in spans}
    hop = max(1, round(rate * .002))
    for index, at in enumerate(times):
        if at in starts:
            active = np.flatnonzero(np.max(np.abs(samples[at:at+hop]), axis=1) >= 10**-3.75)
            if len(active):
                times[index] = at + int(active[0])
    # An inverted right channel must not cancel the attack in the left.
    strengths = np.array([np.max(np.abs(samples[t:t+round(.035*rate)])) for t in times])
    return times, strengths / max(1e-10, np.percentile(strengths, 95))


def _meter(q, accent):
    # A three-quarter bar can also contain six eighths. Distinguish the
    # two groupings using the interior accent, independently of its duration.
    median = np.median(accent)
    insist(max(accent) > median * 1.45, "ambiguous_meter")
    down = [i for i, value in enumerate(accent) if value >= max(.72*max(accent), 1.4*median)]
    insist(len(down) >= 3, "ambiguous_meter")
    changes = []
    for i, j in zip(down, down[1:]):
        width = q[j] - q[i]
        insist(width in (2, 3, 4, 5, Q(7,2)), "ambiguous_meter")
        n, d = (7, 8) if width == Q(7,2) else (int(width), 4)
        if width == 3:
            inner = {x-q[i]: strength for x, strength in zip(q[i+1:j], accent[i+1:j])}
            if Q(3,2) in inner:
                other = [s for x,s in inner.items() if x != Q(3,2)]
                insist(other, "ambiguous_meter")
                if inner[Q(3,2)] > max(other)*1.35:
                    n, d = 6, 8
                else:
                    insist(min(inner.get(1,0), inner.get(2,0)) > inner[Q(3,2)]*1.35, "ambiguous_meter")
            else:
                insist(1 in inner and 2 in inner, "ambiguous_meter")
        if not changes or changes[-1][1:] != (n,d):
            changes.append((q[i] if changes else Q(0), n,d))
    width = Q(4*changes[0][1],changes[0][2])
    insist(q[down[0]] % width == 0, "ambiguous_meter")
    return changes, down


def recover_clock(rate, frames, mix, parts, quarters, markers):
    """Estimate the pulse spacing from WAVs. MIDI supplies musical distances only."""
    mix_times, mix_levels = _pulses(mix, rate, frames)
    anchors = defaultdict(list)
    coverage, attacks = {}, {}
    for part in parts:
        xs, levels = _pulses(parts[part], rate, frames)
        attacks[part] = xs
        qs = sorted(quarters[part])
        # A polyphonic chord at one tick contributes one timing witness.
        # Leave unresolved passages out of the clock estimate.
        coverage[part] = dict(audio_attacks=len(xs), midi_attacks=len(qs))
        if len(xs) != len(qs):
            continue
        links = ordered_pairs(xs, mix_times, round(.025*rate), separate=False)
        insist(len(links) == len(xs), "missing_mix_attack", part=part)
        for i, j in links:
            anchors[qs[i]].append((xs[i], min(levels[i], mix_levels[j])))
    q = sorted(anchors)
    insist(len(q) >= 6, "insufficient_pulses")
    t = [round(np.median([x for x,_ in anchors[key]])) for key in q]
    strength = [np.median([w for _,w in anchors[key]]) for key in q]
    insist(all(b>a for a,b in zip(t,t[1:])), "conflicting_pulses")
    meters, down = _meter(q, strength)
    # Each pair of downbeats independently measures elapsed seconds per
    # quarter. The first measured pulse extends backwards over a pickup.
    changes = []
    for a,b in zip(down,down[1:]):
        us = round(Q((t[b]-t[a])*1000000,rate) / (q[b]-q[a]))
        insist(150000 <= us <= 3000000, "ambiguous_tempo")
        if not changes or abs(us-changes[-1][1]) > 250:
            changes.append((q[a] if changes else Q(0),us))
    i = down[0]
    origin = q[i] - Q(t[i]*1000000, rate*changes[0][1])
    # Two rounded downbeats can extrapolate a sub-frame error behind
    # sample zero. A measured pickup constrains that extrapolation.
    if i:
        frames_per_quarter = Q(rate * changes[0][1], 1000000)
        pickup = q[0] - t[0] / frames_per_quarter
        uncertainty = 1 + (q[i] - q[0]) / (q[down[1]] - q[i]) + (q[i] - q[0])*rate/2000000
        if abs(origin - pickup) * frames_per_quarter <= uncertainty:
            origin = pickup
    if abs(origin) < Q(1,192) and (not i or q[0] == 0):
        origin = Q(0)
    clock = Timeline(rate, frames, changes, meters, origin)
    errors = [abs(clock.frame(key) - when) for key,when in zip(q,t)]
    insist(max(errors) <= round(.04*rate), "ambiguous_tempo")
    # Check each instrument against the recovered clock, including tracks
    # that were too noisy or incomplete to define the clock themselves.
    for part in parts:
        observed = attacks[part]
        predicted = [clock.frame(k) for k in sorted(quarters[part])]
        matched = ordered_pairs(predicted, observed, round(.04*rate), separate=False)
        coverage[part]["matched"] = len(matched)
        insist(len(matched) == len(observed) == len(predicted), "missing_attack", part=part)
    sections = [(label,clock.frame(x),x) for label,x in sorted(markers,key=lambda row:row[1])]
    clock = Timeline(rate,frames,changes,meters,origin,sections)
    clock.grid_evidence = dict(beat_errors=errors, downbeat_errors=[errors[i] for i in down],
                               confirmed_downbeats=len(down), parts=coverage, chosen="audio")
    return clock


def align_project(data, baseline, mix, parts, rate, tool):
    """Emit new SMF bytes. Never modify or save either project in this analysis."""
    before, metadata, music, quarters, notes, markers = _observed(data, baseline, parts)
    clock = recover_clock(rate, len(mix), mix, parts, quarters, markers)
    ppq = before["ticksPerQuarter"]
    conductor = [e for e in metadata if e["bytes"][1] not in (81,88)]
    for q, us in zip(clock.tempo.qs, clock.tempo.us):
        conductor.append(dict(tick=tick(q,ppq), bytes=[255,81,3,*us.to_bytes(3,"big")]))
    for q,n,d in clock.meters:
        conductor.append(dict(tick=tick(q,ppq), bytes=[255,88,4,n,d.bit_length()-1,24,8]))
    conductor.sort(key=lambda event:event["tick"])
    last = max(track[-1]["tick"] for track in before["tracks"])
    conductor.append(dict(tick=last,bytes=[255,47,0]))
    # Logic can give several strips the same display name. Bind by slot and
    # region, giving only ambiguous or unrepresentable names an exchange alias.
    tracks, names, output_slots = [conductor], {}, {}
    used = {bytes(payload(e["bytes"])).decode("latin-1").casefold()
            for e in conductor if e["bytes"][:2] == [255,3]}
    for index, events in music.items():
        labels = [e for e in events if e["bytes"][:2] == [255,3]]
        owners = [e for e in events if e["bytes"][:2] == [255,4]]
        insist(len(labels) <= 1 and len(owners) <= 1, "ambiguous_track")
        first = next((i for i,e in enumerate(events) if e["bytes"][0] != 255), len(events))
        insist(all(events.index(e) < first for e in labels + owners), "ambiguous_track")
        label = bytes(payload(labels[0]["bytes"])).decode("latin-1") if labels else ""
        if not (label and label.isascii() and label.isprintable() and label.strip() == label
                and len(label) <= 127 and label.casefold() not in used):
            label = f"Part{index:04d}"
            while label.casefold() in used:
                label += "_"
            insist(len(label) <= 127, "ambiguous_track")
        if not labels or labels[0]["tick"] or payload(labels[0]["bytes"]) != list(label.encode("ascii")):
            events = [dict(tick=0, bytes=[255,3,len(label),*label.encode("ascii")])] + [
                e for e in events if e["bytes"][:2] != [255,3]]
        names[str(index)] = label
        used.add(label.casefold())
        output_slots[index] = len(tracks)
        tracks.append(events)
    bindings = {}
    for row in baseline["tracks"]:
        slot = row["slot"]
        bindings[str(slot)] = dict(slot=slot, output_slot=output_slots[slot], track=names[str(slot)],
                                   region=row["region"], strip=row["strip"], part=row["part"], epoch=row["epoch"])
    document = dict(before, format=1, tracks=tracks)
    output = subprocess.run([tool,"encode"], input=json.dumps(document).encode(),
                            capture_output=True, check=True, timeout=120).stdout
    insist(inspect_song(output) == document, "changed_export")
    for note in notes.values():
        note.update(track=names[str(note["slot"])], output_slot=output_slots[note["slot"]],
                    start_frame=clock.frame(Q(note["start"],ppq)),
                    end_frame=clock.frame(Q(note["end"],ppq)))
        # Preserve same-tick triggers on the wire. Only coverage uses a
        # nonempty analysis span for a note shorter than one audio frame.
        note["analysis_end_frame"] = max(note["end_frame"], note["start_frame"]+1)
        insist(0 <= note["start_frame"] < note["analysis_end_frame"] <= len(mix), "note_out_of_range")
    # Diagnose the supplied performance separately from recovering its
    # clock. A pitch discrepancy is input to repair, never a silent rewrite.
    diagnostics, coverage, recordings = [], {}, set()
    for part in parts:
        roles = {r.get("role","tonal") for r in baseline["tracks"] if r["part"] == part}
        insist(len(roles) == 1, "ambiguous_role")
        row = infer(parts[part], rate, part, roles.pop(), baseline["epoch"])
        insist(row.recording not in recordings, "duplicate_observation", part=part)
        recordings.add(row.recording)
        played = [Note(uid, n["start_frame"], n["end_frame"], n["key"], n["velocity"], "project")
                  for uid,n in notes.items() if n["part"] == part]
        try:
            spans, assignments = {}, {}
            coverage.update(validate_coverage(clock, baseline["epoch"], [part], [row], {part:played},
                                              analysis_ends=spans, attack_frames=assignments))
            insist(assignments.keys() == {n.uid for n in played}, "incomplete_assignments", part=part)
            for uid, frame in assignments.items():
                notes[uid]["attack_frame"] = frame
            for uid, end in spans.items():
                notes[uid]["analysis_end_frame"] = end
        except InvalidScore as exc:
            diagnostics.append(dict(reason=exc.code, **exc.detail))
            coverage[part] = dict(recording=row.recording, events=len(played), attacks=len(row.attacks))
    return output, dict(timeline=clock.manifest(), voices=notes, ppq=ppq, baseline=baseline["export"],
                        track_names=names, bindings=bindings, coverage=coverage, diagnostics=diagnostics, complete=not diagnostics,
                        epoch=baseline["epoch"], project=baseline["project"], sha256=sha256(output).hexdigest())


def align_folder(folder, expected, data, baseline, tool, **roles):
    """Verify the local input digest on entry and exit. Load one instrument at a time."""
    from pathlib import Path
    import os
    import soundfile as sf
    from ..score_inputs import validate

    insist(isinstance(expected, str) and len(expected) == 64, "missing_digest")
    report = validate(folder, expected=expected, **roles)
    # Two concurrent float64 stereo recordings, plus bounded analysis windows.
    insist(report["frames"] * 32 <= 4 * 1024**3, "resource_exhausted")

    def load(record):
        path = Path(folder) / record["file"]
        flags = os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK
        with os.fdopen(os.open(path, flags), "rb") as stream:
            digest = sha256()
            size = os.fstat(stream.fileno()).st_size
            insist(0 < size <= 0xffffffff + 8, "input_changed")
            for at in range(0, size, 262144):
                count = min(262144, size-at)
                block = stream.read(count)
                insist(len(block) == count and os.fstat(stream.fileno()).st_size == size, "input_changed")
                digest.update(block)
            insist(digest.hexdigest() == record["sha256"], "input_changed")
            stream.seek(0)
            samples, rate = sf.read(stream, frames=record["frames"], dtype="float64", always_2d=True)
        insist(rate == report["rate"] and samples.shape == (report["frames"],2), "changed_clock")
        insist(recording_digest(samples) == record["decoded_sha256"], "input_changed")
        return samples

    class Instruments(dict):
        def __getitem__(self, key):
            return load(super().__getitem__(key))

    parts = Instruments((row["part"],row) for row in report["parts"])
    output, plan = align_project(data, baseline, load(report["mix"]), parts, report["rate"], tool)
    validate(folder, expected=expected, **roles)
    plan.update(inputs=expected, reference_class=report["reference_class"])
    return output, plan
