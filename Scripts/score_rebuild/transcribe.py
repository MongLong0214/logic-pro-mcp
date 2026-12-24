"""Build a score without reading the evaluation models, their predictions or a target score."""
from collections import Counter, defaultdict
from dataclasses import asdict, replace
import os
import time

import numpy as np

from . import arrange, beat, inventory, meter, performance, polyphony, rhythm
from .notes import UNPITCHED
from .storage import data, key, put_json, read_json, require


def _record(source, clock, lanes, details, markers):
    score = arrange.make(clock, lanes, markers)
    as_is = os.environ.get("LPM_MIDI_ASIS") == "1"
    if source.supplied:
        # As-is input keeps its notes but gets the same project shape as refined input: no stacks, silent parts muted.
        from . import refine
        score = replace(score, lines=tuple(
            replace(line if as_is else refine.regularize(clock, line), stack="", muted=source.parts[line.part].muted)
            for line in score.lines))
    if source.supplied and not as_is:
        for line in score.lines:
            detail = details[line.part]
            detail["selection"]["densityRemoved"] = detail["n"] - len(line.rows)
            detail["n"] = detail["selection"]["emitted"] = len(line.rows)
    indices = {line.part for line in score.lines}
    require(all(i in indices or part.muted or part.clip.peak == 0 for i, part in enumerate(source.parts)),
            "untranscribed_instrument")
    for line in score.lines:
        require(line.part < len(source.parts) and line.role == source.parts[line.part].role,
                "incorrect_source")
    return score, dict(instruments=details, tempo=clock.bpm, meter=clock.meter,
                       measures=len(clock.tempi), performance=key(asdict(score)))


def correspondence(source, events, fates, score):
    """Every supplied note, seconds in its own file, with the score row it became or the reason it was dropped."""
    result = []
    for i, part in enumerate(source.parts):
        rows = defaultdict(list)
        for line in score.lines:
            if line.part == i:
                for row in line.rows:
                    rows[row[2]].append(row)
        # Placing on the grid keeps the order of the strikes of one key.
        seen, placed = Counter(), []
        for n in events[i]:
            placed.append(rows[n.key][seen[n.key]])
            seen[n.key] += 1
        evidence = None
        if os.environ.get("LPM_MIDI_ASIS") != "1":
            from . import confidence
            stem = inventory.decode(part.clip, confidence.RATE) if part.clip else None
            evidence = confidence.Evidence(stem, part.role)
        notes = []
        for n, fate in zip(source.supplied[i] + source.doubled[i], fates[i] + ["doubled"] * len(source.doubled[i])):
            row = None if isinstance(fate, str) else placed[fate]
            item = dict(source=[n.start, n.stop, n.key, n.velocity])
            item.update(dict(dropped=fate) if row is None else dict(score=row))
            if evidence is not None:
                item.update(evidence.measure(n, row, score.clock))
            notes.append(item)
        result.append(dict(part=part.name, notes=notes))
    return result


def _sum(parts, rate):
    """All stems together: what may leak into any one of them."""
    total = np.zeros((0, 2), "f")
    for part in parts:
        if part.clip is not None:
            x = inventory.decode(part.clip, rate)
            if len(x) > len(total):
                total = np.pad(total, ((0, len(x) - len(total)), (0, 0)))
            total[:len(x)] += x
    return total


def write(source, folder, fingerprint, emit=lambda *_: None):
    """One immutable receipt per completed part. A crash leaves the completed parts reusable."""
    from .notes import Note
    base = dict(revision=fingerprint, input=source.digest)
    conductor = folder / "clock.json"
    if conductor.exists():
        stored = read_json(conductor)
        require(stored["source"] == base and stored["check"] == key(stored["clock"]),
                "clock_receipt_changed")
        pulse = stored["clock"]
        clock, said = beat.Clock.make(pulse["tempi"], pulse["meter"]), pulse.get("said")
        markers = tuple((t, name) for t, name in pulse["sections"])
    else:
        mix = inventory.decode(source.mix, beat.INPUT_RATE)
        named = meter.given(data(source.metre.path, 1 << 16)) if source.metre else None
        audio = inventory.decode(source.mix, meter.RATE)
        clock, said = meter.track_given(audio, mix, named) if named else (meter.track(audio, mix), None)
        del audio
        markers = arrange.sections(clock, mix)
        del mix
        pulse = dict(tempi=clock.tempi, meter=clock.meter, sections=markers, **(dict(said=said) if said else {}))
        put_json(conductor, dict(source=base, check=key(pulse), clock=pulse))
    require(clock.starts[-1] >= source.mix.seconds - 1.e-6, "short_pulse_map")
    emit("clock", dict(bars=len(clock.tempi), bpm=clock.bpm, **(dict(metre=said) if said else {})))
    details, lanes, total = [], [], None
    played, fates = [], []
    for i, part in enumerate(source.parts):
        item = folder / ("source-%03d.json" % i)
        expected = dict(**base, index=i, audio=part.clip.sha if part.clip else None, midi=[v.sha for v in part.midi])
        if os.environ.get("LPM_MIDI_ASIS") == "1":
            expected["asIs"] = 2  # 2: notes pass through refine.as_is normalisation
        if item.exists():
            stored = read_json(item)
            require(stored["source"] == expected and stored["check"] == key(stored["take"]),
                    "performance_receipt_changed")
            result = stored["take"]
        else:
            start = time.monotonic()
            if source.supplied and os.environ.get("LPM_MIDI_ASIS") == "1":
                # As-is input: an upstream stage already fitted the notes. Keep every
                # note, applying only the trims the score format requires.
                from . import refine
                music, decision = refine.as_is(source.supplied[i], part.role, clock,
                                               (part.clip or source.mix).seconds)
            elif source.supplied:
                from . import refine
                if part.muted:
                    music, decision = refine.edit_only(source.supplied[i], part.role, source.mix.seconds)
                else:
                    stem = inventory.decode(part.clip, refine.RATE)
                    if total is None:
                        total = _sum(source.parts, refine.RATE)
                    rest = total[:len(stem)].copy()
                    rest -= stem[:len(rest)]
                    music, decision = refine.repair(stem, part.role, source.supplied[i], rest)
                    del stem, rest
            else:
                engine = rhythm if part.role in UNPITCHED else polyphony
                alternatives = [inventory.events(m) for m in part.midi]
                music, decision = engine.transcribe(inventory.decode(part.clip, engine.RATE),
                                                    part.role, alternatives)
            # Abstain rather than invent a key or a long trigger for a non-tonal source. Supplied notes that the
            # audio check rejects entirely leave the part with nothing to play: it is muted with reason
            # no_transcribable_notes (it stays in the song, so D still scores its stem).
            if not music and source.supplied and not part.muted and part.clip is not None:
                decision = dict(decision or {}, reason="no_transcribable_notes")
            else:
                require(music or part.muted or part.clip.peak == 0, "no_supported_notes")
            result = dict(notes=[asdict(n) for n in music], decision=decision,
                          elapsed=time.monotonic() - start)
            put_json(item, dict(source=expected, check=key(result), take=result))
        events = [Note(**v) for v in result["notes"]]
        decision = {k: v for k, v in (result["decision"] or {}).items() if k != "fate"}
        played.append(events)
        fates.append((result["decision"] or {}).get("fate", []))
        require(not events or (events == sorted(events) and
                max(n.stop for n in events) <= (part.clip or source.mix).seconds + 1 / 8000), "invalid_span")
        if events:
            parts = [("", events)] if source.supplied else performance.voices(events, part.role)
            for voice, body in parts:
                lanes.append((i, part.role, part.name, voice, body))
        row = dict(part=i, role=part.role, muted=part.muted,
                   stemRms=part.clip.rms if part.clip else None, n=len(events), selection=decision, seconds=result["elapsed"])
        details.append(row)
        emit("transcription", row)
    dropped = {row["part"] for row in details
               if not row["n"] and (row["selection"] or {}).get("reason") == "no_transcribable_notes"}
    if dropped:
        source = replace(source, parts=tuple(replace(p, muted=True) if i in dropped else p
                                             for i, p in enumerate(source.parts)))
        for row in details:
            if row["part"] in dropped:
                row["muted"] = True
    score, measured = _record(source, clock, lanes, details, markers)
    if said:
        measured = dict(measured, metre=said)
    record = dict(source=base, score=asdict(score), measurements=measured)
    put_json(folder / "performance.json", record)
    if source.supplied:
        put_json(folder / "correspondence.json", correspondence(source, played, fates, score))
    return score, measured


def settle(song, measured):
    """The song as transcribed: a part muted for no_transcribable_notes stays muted for every later stage."""
    muted = {row["part"] for row in measured["instruments"] if row.get("muted")}
    return replace(song, parts=tuple(replace(p, muted=True) if i in muted and not p.muted else p
                                     for i, p in enumerate(song.parts)))
