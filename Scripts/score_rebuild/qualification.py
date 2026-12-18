"""A report is computed on the exported events and actual, unnormalised host stems."""
from collections import defaultdict
from dataclasses import asdict
import math

import numpy as np

from . import arrange, midi, reference
from .notes import KIT, UNPITCHED, compare, polyphony
from .storage import digest, key, require

FLOOR = 10. ** (-60. / 20.)


def audibility(clock, line, pcm, rate):
    """Measure stereo absolute peak in [note-on, note-off), with no lead-in or release allowance."""
    require(isinstance(pcm, np.ndarray) and pcm.ndim == 2 and pcm.shape[1] == 2
            and np.isfinite(pcm).all() and 8000 <= rate <= 192000, "invalid_track_render")
    peaks = []
    for on, off, k, v in line.rows:
        # Both endpoints are ceil so that an exact note-off sample is excluded.
        a = math.ceil(clock.seconds(on) * rate - 1.e-7)
        b = math.ceil(clock.seconds(off) * rate - 1.e-7)
        require(0 <= a < b and b <= len(pcm), "short_track_render")
        span = pcm[a:b]
        peak = max(abs(float(np.min(span))), abs(float(np.max(span))))
        peaks.append(peak)
    require(peaks, "no_notes")
    quiet = [j for j, p in enumerate(peaks) if p <= FLOOR]
    return dict(floorDbfs=-60, belowOrEqual=quiet, silent=len(quiet),
                minimumPeakDbfs=20. * math.log10(min(peaks)) if min(peaks) else None,
                notePeaks=peaks)


def part_summary(clock, line):
    counter = polyphony(line.rows, clock.end, clock.seconds)
    keys = [k for _, _, k, _ in line.rows]
    lengths = [clock.seconds(b) - clock.seconds(a) for a, b, k, v in line.rows]
    controllers = defaultdict(int)
    for _, c, _ in line.cc:
        controllers[str(c)] += 1
    illegal = sum(not arrange.legal(line.role, k) for k in keys)
    gm = sum(k in KIT for k in keys) if line.role in UNPITCHED else None
    return dict(**counter, name=line.name, region=line.region, stack=line.stack,
                part=line.part, role=line.role, voice=line.voice,
                shortestSec=min(lengths), medianSec=float(np.median(lengths)), longestSec=max(lengths),
                range=[min(keys), max(keys)], outside=illegal, gm=gm,
                gmRate=gm / len(keys) if gm is not None else None,
                controllers=dict(controllers), controlsPerBar=len(line.cc) / len(clock.tempi),
                controlsPerMinute=60 * len(line.cc) / clock.starts[-1],
                selectionControls=sum(n for k, n in controllers.items() if int(k) not in (1, 7, 10, 11, 64)),
                pitchBends=0)


def vocabulary(score):
    reasons = []
    rows = []
    for line in score.lines:
        v = part_summary(score.clock, line)
        reason = []
        if v["outside"] or v["gmRate"] not in (1., None):
            reason.append("out_of_range")
        # Allow controller-free scores or the two fixed region anchors.
        if line.cc and line.cc != ((0, 11, 127), (score.clock.end - 2, 11, 127)):
            reason.append("unexpected_control_automation")
        if line.role == "bass" or line.voice == "Lead":
            if v["maximum"] != 1:
                reason.append("voice_collision")
        elif line.role == "guitar" and v["maximum"] > 6:
            reason.append("too_many_strings")
        if line.role in UNPITCHED and not v["gmRate"] == 1:
            reason.append("non_gm")
        if v["maximum"] > 10:
            reason.append("impossible_polyphony")
        v["failures"] = reason
        reasons.extend(reason)
        rows.append(v)
    return rows, reasons


def compare_source(score, parts, folder):
    """When a source was split (e.g. pad and lead), compare its union only once."""
    observations = []
    for i, part in enumerate(parts):
        lines = [line for line in score.lines if line.part == i]
        if not lines:
            require(part.muted or part.clip.peak == 0, "untranscribed_instrument")
            observations.append(dict(part=i, silentSource=True))
            continue
        if part.clip is None:
            observations.append(dict(part=i, missingReference=True, muted=part.muted))
            continue
        events = [(score.clock.seconds(a), k) for lane in lines for a, b, k, v in lane.rows]
        ref = reference.measure(part.clip, part.role, folder)
        metrics = {name: compare(events, series) for name, series in ref["events"].items()}
        observations.append(dict(part=i, lines=[v.name for v in lines], role=part.role,
                                 matches=metrics, independentAgreement=ref["agreement"],
                                 kitAgreement=ref.get("kitAgreement"),
                                 referenceHash=ref["sha"], notes=len(events)))
    return observations


def shared_frames(seconds, rate, length, clock):
    """Frames of the source mix a track render covers. A host bounce of a tempo map may end a few frames early
    (logic.py accepts up to max(7, 2 per tempo) frames); within that the shared span is compared, beyond it refused."""
    frames = round(seconds * rate)
    require(frames - length <= max(7, 2 * len(clock.tempi)), "short_track_render")
    return min(frames, length)


def score_card(source, score, folder, saved, reopened, renders):
    """Derive the audit from two host reads and channel-isolated bounces."""
    from .inventory import audio, decode
    from .storage import data
    require(not saved.samefile(reopened), "missing_reopened_export")
    initial, before = midi.verify(score, data(saved))
    actual, after = midi.verify(score, data(reopened))
    require(initial == actual and before == after, "reopened_midi_changed")
    stats, failures = vocabulary(actual)
    require(len(renders) == len(actual.lines) and len({p.resolve() for p in renders}) == len(renders),
            "missing_software_instrument_render")
    clips = set()
    for row, line, path in zip(stats, actual.lines, renders):
        sample = audio(path)
        require(sample.channels == 2 and sample.sha not in clips, "duplicate_track_render")
        clips.add(sample.sha)
        pcm = decode(sample, sample.rate)
        row.update(audibility(actual.clock, line, pcm, sample.rate))
        if source.supplied:
            part = source.parts[line.part]
            require(part.muted == line.muted, "wrong_track_mute")
            row["muted"] = line.muted
            if not line.muted:
                from .voices import rms
                frames = shared_frames(source.mix.seconds, sample.rate, len(pcm), actual.clock)
                measured = rms(pcm[:frames])
                error = 20 * math.log10(max(measured, 1e-12) / part.clip.rms)
                row.update(stemRms=part.clip.rms, renderRms=measured, levelErrorDb=error)
                if abs(error) > .5:
                    failures.append("track_level_mismatch")
        row["render"] = sample.sha
        if row["silent"]:
            failures.append("silent_note")
    validation = compare_source(actual, source.parts, folder)
    return dict(failures=sorted(set(failures)), lines=stats, instruments=validation,
                reopen=after, saved=digest(saved), reopened=digest(reopened),
                controls=sum(sum(o["controllers"].values()) for o in stats),
                selection=sum(o["selectionControls"] for o in stats),
                outOfRange=sum(o["outside"] for o in stats), silent=sum(o["silent"] for o in stats),
                source=source.digest, played=key(asdict(actual)))
