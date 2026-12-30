"""Create and verify reusable local instruments and a separate edit exercise."""

from collections import defaultdict
from dataclasses import asdict, replace
import math
import os
from pathlib import Path

import numpy as np

from . import conform, instruments, inventory, midi, probe, qualification, render, transcribe, voices
from .dynamics import editing_bank, layout, multisample
from .notes import UNPITCHED
from .storage import Refuse, digest, key, private_dir, publish, put_json, read_json, require


def revision():
    from .model import MODELS
    from .meter import NETWORKS
    from .reference import SYSTEM_KIT
    import scipy
    import soundfile
    import onnxruntime
    from importlib.metadata import version

    here = Path(__file__).resolve().parent
    live = here.parent / "verify" / "live"
    return dict(
        code={f.name: digest(f) for f in sorted(here.glob("*.py"))},
        norms={f.name: digest(f) for f in sorted((here.parent / "song_rebuild" / "norms").glob("*.*"))
               if f.suffix in (".py", ".json")},
        hostCode={name: digest(live / name) for name in ("__init__.py", "cfbridge.py", "exclusive.py", "obs.py")},
        systemKit=digest(SYSTEM_KIT) if SYSTEM_KIT.is_file() else None,
        models={**MODELS, **NETWORKS},
        numpy=np.__version__,
        scipy=scipy.__version__,
        soundfile=soundfile.__version__,
        mido=version("mido"),
        ort=onnxruntime.__version__,
    )


def _part(song, score, i, lines):
    """Share masks between lines split from the same source."""
    part = song.parts[i]
    pcm = inventory.decode(part.clip, voices.RATE)
    strokes = voices.isolate(score.clock, lines, pcm)
    energy = {
        name: sum(float(np.sum(np.square(x.audio, dtype=np.float64))) for x in series)
        for name, series in strokes.items()
    }
    total = sum(energy.values())
    require(total > 0.0, "silent_extraction")
    for line in lines:
        strikes = strokes[line.name]
        intended = (
            voices.rms(pcm)
            * math.sqrt(energy[line.name] / total)
            * math.sqrt(song.mix.seconds / score.clock.starts[-1])
        )
        zones = multisample(line.role, strikes)
        yield line, render.calibration(score.clock, line, zones, intended)


def program_files(folder, line):
    return folder / "Instruments" / line.name, folder / "Mappings" / (line.name + ".json")


def premaster(folder):
    """True when the arrangement's forecast sum passes full scale (programs): bounce it in 32-bit float."""
    return read_json(folder / "preview.json")["forecast"].get("premaster") is True


def kit_curve(velocity):
    return 64 + velocity // 2


def kit_layers(zones):
    # Move each boundary with the strikes. Keep soft edits below the new
    # performance range playable through the original quietest layer.
    return [replace(z, soft=kit_curve(z.soft) if z.soft else 0,
                    hard=kit_curve(z.hard + 1) - 1 if z.hard < 127 else 127) for z in zones]


def compress_kit(rows, zones):
    index = layout(zones)[0]
    layers = kit_layers(zones)
    shifted = layout(layers)[0]
    result = []
    for a, b, k, velocity in rows:
        i = index[k, velocity]
        # Two adjacent velocities can round to the same value across an odd
        # layer boundary. Keep the lower strike in its original layer.
        value = min(kit_curve(velocity), layers[i].hard)
        require(shifted[k, value] == i, "kit_layer_changed")
        result.append((a, b, k, value))
    return tuple(result)


def source_program(src, line):
    """The program a part of an as-is performance plays: the one that came with the notes (LPM_MIDI_PROGRAMS), else the source build's."""
    if line.role in original_roles():
        return program_files(Path(src), line)
    own = os.environ.get("LPM_MIDI_PROGRAMS")
    files = program_files(Path(own), line) if own else None
    return files if files and files[1].is_file() else program_files(Path(src), line)


def original_roles():
    if os.environ.get("LPM_MIDI_ASIS") != "1" or not os.environ.get("LPM_MIDI_BANKS"):
        return set()
    return set(filter(None, os.environ.get("LPM_MIDI_UNFITTED", "").split(",")))


def original_lines(score):
    """MIDI import can normalize durations and regenerate controllers. Restore both from the verified score."""
    roles = original_roles()
    if not roles:
        return score
    from .unattended import read_score
    original = read_score(Path(os.environ["LPM_MIDI_BANKS"]))
    require(original.clock == score.clock, "original_clock_changed")
    lines = {(v.role, v.name): v for v in original.lines if v.role in roles}
    require({v.role for v in score.lines if v.role in roles} == roles, "missing_original_part")
    result = []
    for line in score.lines:
        if line.role in roles:
            prior = lines.get((line.role, line.name))
            require(prior is not None and prior.muted == line.muted, "wrong_original_part")
            line = replace(line, rows=prior.rows, cc=prior.cc)
        result.append(line)
    return replace(score, lines=tuple(result))


def copy_program(src, line, dest, receipt):
    bank, mapping = program_files(src, line)
    _, record = instruments.load(bank, mapping)
    for name in [record["patch"], *(item["name"] for item in record["samples"])]:
        publish(dest / name, (bank / name).read_bytes())
    publish(receipt, mapping.read_bytes())


def source_banks(lines):
    """Use final source zones for kits without an override. Pitched drafts stay unchanged."""
    src = os.environ.get("LPM_MIDI_BANKS")
    if os.environ.get("LPM_MIDI_ASIS") != "1" or not src:
        return None
    files = {line.name: source_program(src, line) if line.role in UNPITCHED
             else program_files(Path(src) / "Draft", line) for line in lines}
    require(all(b.is_dir() and m.is_file() for b, m in files.values()), "missing_source_bank")
    return files


def dynamics(song, score, folder, emit):
    """A completed part checkpoint retains the actual velocities and the bank together."""
    root = folder / "Draft"
    updates = {}
    for i, part in enumerate(song.parts):
        lines = [v for v in score.lines if v.part == i]
        if not lines:
            continue
        file = root / ("velocity-%03d.json" % i)
        banks = source_banks(lines)
        token = key(dict(source=part.clip.sha if part.clip else None, clock=asdict(score.clock),
                         lines=[asdict(v) for v in lines], asIs=os.environ.get("LPM_MIDI_ASIS") == "1",
                         **({"banks": {k: digest(m) for k, (_, m) in banks.items()}} if banks else {})))
        if not file.exists():
            if part.muted:
                bundle = [(line, editing_bank(line)) for line in lines]
            elif banks:
                # As-is notes fitted on another build's banks render on those banks: re-sampling the stem from the
                # fitted velocities would split the layers differently and give the performance a different bank.
                bundle = [(line, instruments.load(*banks[line.name])[0]) for line in lines]
            else:
                bundle = list(_part(song, score, i, lines))
                target = inventory.decode(part.clip, voices.RATE)
                if os.environ.get("LPM_MIDI_ASIS") != "1":  # as-is MIDI keeps its fitted velocities
                    bundle = render.expression(score.clock, target, bundle, tiers=bool(song.supplied))
                del target
            gains = {}
            for line, zones in bundle:
                mapping = instruments.save(line.name, zones, *program_files(root, line))
                gains[line.name] = dict(bank=key(mapping), velocities=[v for _, _, _, v in line.rows])
            put_json(file, dict(source=token, changes=gains, checksum=key(gains)))
            del bundle
        record = read_json(file)
        require(record["source"] == token and record["checksum"] == key(record["changes"]), "bad_dynamics")
        for line in lines:
            zones, bank = instruments.load(*program_files(root, line))
            item = record["changes"][line.name]
            values = item["velocities"]
            require(item["bank"] == key(bank) and len(values) == len(line.rows), "wrong_expression_bank")
            index = layout(zones)[0]
            rows = []
            for (on, off, k, old), new in zip(line.rows, values):
                require(
                    type(new) is int
                    and 1 <= new <= 127
                    and abs(old - new) <= 28
                    and index[k, old] == index[k, new],
                    "velocity_layer_changed",
                )
                rows.append((on, off, k, new))
            fitted = replace(line, rows=tuple(rows))
            if song.supplied and not part.muted and line.role == "percussion" and os.environ.get("LPM_MIDI_ASIS") != "1":      # drums: render.expression finds each hit's level
                audio, _ = render.play(score.clock, fitted, zones)
                current = voices.rms(audio[:round(song.mix.seconds * voices.RATE)])
                if part.clip.rms > 1.25 * current:
                    fitted = replace(fitted, compressed=True, rows=compress_kit(rows, zones))
            updates[line.name] = fitted
            emit("instrument", dict(part=i, zones=len(zones)))
    return replace(score, lines=tuple(updates[v.name] for v in score.lines))


def scale_bank(zones, gain, envelopes):
    """Leave small signals linear and soften peaks in the shared instrument."""
    result = []
    for zone, envelope in zip(zones, envelopes):
        wave = zone.wave * float(gain)
        mask = abs(wave) > .75
        excess = (abs(wave[mask]) - .75) / .22
        wave[mask] = np.sign(wave[mask]) * (.75 + .22 * np.tanh(excess))
        result.append(replace(zone, wave=wave * envelope[:, None]))
    return result


def balance_layers(zones, *, kit):
    """Bound the energy of a soft layer relative to harder takes on the same key."""
    weakest = {}
    result = list(zones)
    for i in sorted(range(len(zones)), key=lambda j: -zones[j].soft):
        zone = zones[i]
        # A sustained loop can reverse the apparent dynamics even when
        # the harder sample has a louder attack. Compare at equal velocity.
        frames = voices.RATE // 2
        if kit:
            wave = zone.wave[:frames]
            windows = (frames,)
        else:
            wave = render.note(zone, zone.root, 127, frames, release=0)
            windows = (voices.RATE * 3 // 10, frames)
        identity = zone.root, zone.cycle
        gain = 1.
        for end in windows:
            energy = math.sqrt(float(np.sum(np.square(wave[:end], dtype=np.float64))))
            if energy == 0:
                continue
            key = identity, end
            weakest[key] = min(weakest.get(key, energy), energy)
            gain = min(gain, 1.25 * weakest[key] / energy)
        if gain < 1.:
            result[i] = replace(zone, wave=zone.wave * gain)
    return result


def fit_level(song, clock, line, zones, envelopes, gain):
    frames = round(song.mix.seconds * voices.RATE)
    target = song.parts[line.part].clip.rms
    for _ in range(24):
        bank = scale_bank(zones, gain, envelopes)
        bank = balance_layers(bank, kit=line.role in ("drums", "percussion"))
        pcm, _ = render.play(clock, line, bank)
        current = voices.rms(pcm[:frames])
        require(current > 0, "silent_program")
        if abs(current / target - 1) < .003:
            return pcm, gain, bank
        gain *= (target / current) ** (1.6 if gain > 1.2 and current < target else 1.)
    raise Refuse("unreachable_stem_level")


def limit_layers(clock, line, zones, envelopes, ratio):
    """Apply the strictest peak reduction across all uses of each shared sample."""
    from scipy.ndimage import minimum_filter1d, uniform_filter1d

    index = layout(zones)[0]
    trims = [np.ones_like(env) for env in envelopes]
    for a, b, k, v in line.rows:
        on = round(clock.seconds(a) * voices.RATE)
        off = round(clock.seconds(b) * voices.RATE) + 252
        hot = np.flatnonzero(ratio[on:off] < 1)
        if not len(hot):
            continue
        i = index[k, v]
        zone = zones[i]
        pos = hot * 2 ** ((k - zone.root) / 12.)
        if zone.loop:
            start, end = zone.loop
            pos = np.where(pos >= end, start + (pos - start) % (end - start), pos)
        valid = pos < len(zone.wave)
        np.minimum.at(trims[i], pos[valid].astype(int), ratio[on + hot[valid]])
    for envelope, trim in zip(envelopes, trims):
        if trim.min() < 1:
            envelope *= uniform_filter1d(minimum_filter1d(trim, 23), 19)


def balance(song, score, root):
    """Preserve each stem's energy while leaving headroom for simultaneous attacks."""
    size = round(score.clock.starts[-1] * voices.RATE)
    banks, envelopes, gains = {}, {}, {}
    active = [line for line in score.lines if not line.muted]
    require(active, "silent_mix")
    src = os.environ.get("LPM_MIDI_BANKS") if os.environ.get("LPM_MIDI_ASIS") == "1" else None
    if src:
        # As-is notes were fitted on the source build's final programs. Re-levelling their layers changes the
        # instrument (#1749 fed5 drums: 12.2 -> 6.6 pt), so every program is the source program times ONE gain per
        # part, set to the stem level. A sum above full scale is the master bus's to catch, never the samples'.
        unfitted = original_roles()
        frames = round(song.mix.seconds * voices.RATE)
        preview = np.zeros((size, 2), "f")
        for line in active:
            zones = instruments.load(*source_program(src, line))[0]
            pcm = render.play(score.clock, line, zones)[0]
            if line.role in unfitted:  # nothing was fitted on it: it keeps its own program, sample for sample
                gains[line.name], banks[line.name] = 1., zones
                preview += pcm
                continue
            level = voices.rms(pcm[:frames])
            require(level > 0, "silent_program")
            # A 24-bit sample cannot pass full scale: the gain stops there and the fader pass makes up the rest.
            gain = gains[line.name] = float(min(song.parts[line.part].clip.rms / level,
                                                0.999 / max(voices.amplitude(z.wave) for z in zones)))
            banks[line.name] = [replace(z, wave=(z.wave * gain).astype("f")) for z in zones]
            preview += pcm * np.float32(gain)
        return voices.amplitude(preview), banks, gains
    for line in active:
        zones, _ = instruments.load(*program_files(root, line))
        banks[line.name] = kit_layers(zones) if line.compressed else zones
        envelopes[line.name] = [np.ones(len(z.wave), "f") for z in zones]
        gains[line.name] = 1.
    for _ in range(6):
        preview = np.zeros((size, 2), "f")
        fitted = {}
        for line in active:
            name = line.name
            audio, gains[name], fitted[name] = fit_level(
                song, score.clock, line, banks[name], envelopes[name], gains[name])
            preview += audio
        peak = voices.amplitude(preview)
        if peak < .96:
            return peak, fitted, gains
        ratio = .89 / np.maximum(.89, np.max(abs(preview), axis=1))
        for line in active:
            limit_layers(score.clock, line, banks[line.name], envelopes[line.name], ratio)
    raise Refuse("insufficient_headroom")


def programs(song, score, folder, emit):
    """Fit reusable instruments before saving. Never normalize a host bounce."""
    size = round(score.clock.starts[-1] * voices.RATE)
    root = folder / "Draft"
    if song.supplied:
        peak, fitted, gains = balance(song, score, root)
        scale = 1.
    else:
        preview = np.zeros((size, 2), "f")
        for line in score.lines:
            zones, _ = instruments.load(*program_files(root, line))
            audio, response = render.safety(score.clock, line, zones)
            require(response["silentVoices"] == 0, "silent_voice_before_mixing")
            preview += audio
        peak = voices.amplitude(preview)
        del preview
        require(peak > 0, "silent_mix")
        scale = min(1.0, 0.89 / peak)
    mix = np.zeros((size, 2), "f")
    lifted = {}
    for line in score.lines:
        if song.supplied:
            zones = fitted.get(line.name) or instruments.load(*program_files(root, line))[0]
        else:
            zones = [replace(z, wave=(z.wave * float(scale)).astype("f")) for z in instruments.load(*program_files(root, line))[0]]
        if line.role in original_roles():
            continue
        new, record = lift(score.clock, line, zones)
        if record["count"]:
            lifted[line.name] = record
    score = apply_lift(score, lifted)
    picks = {}
    for line in score.lines:
        if line.role not in UNPITCHED:
            pick = probe.choose(line, probe.voiced(instruments.load(*program_files(root, line))[0]))
            if pick:
                picks[line.name] = pick
    exercise, plan = probe.design(score, picks=picks)
    scratch = np.zeros((round(exercise.clock.starts[-1] * voices.RATE), 2), "f")
    profiles = []
    edit_lifted = {}
    for line, edited in zip(score.lines, exercise.lines):
        zones, _ = instruments.load(*program_files(root, line))
        if song.supplied:
            scaled, gain = fitted.get(line.name, zones), gains.get(line.name, 1.)
        else:
            gain = scale
            scaled = [replace(z, wave=(z.wave * float(scale)).astype("f")) for z in zones]
        dest, receipt = program_files(folder, line)
        if line.role in original_roles():
            copy_program(Path(os.environ["LPM_MIDI_BANKS"]), line, dest, receipt)
        else:
            instruments.save(line.name, scaled, dest, receipt)
        actual, record = instruments.load(dest, receipt)
        sound, report = render.safety(score.clock, line, actual)
        require(report["silentVoices"] == 0, "silent_voice_after_mixing")
        hit = layout(actual)[:, :, 1:]
        require(np.all(hit >= 0), "incomplete_coverage")
        report.update(
            muted=line.muted,
            gain=gain,
            patch=record["sha"],
            mapping=digest(receipt),
            name=line.name,
            zones=len(actual),
            roots=len({v.root for v in actual}),
            cycles=len(hit),
            coverage=int((hit[0] >= 0).sum()),
            total=128 * 127,
            loops=sum(z.loop is not None for z in actual),
        )
        profiles.append(report)
        if not line.muted:
            mix += sound
        # A3 holds in the edit study too: a study note under -60 dBFS on the saved bank is lifted by the same rule.
        edited, record = lift(exercise.clock, edited, actual)
        if record["count"]:
            edit_lifted[line.name] = record
        scratch += render.play(exercise.clock, edited, actual)[0]
    # Source programs keep their level (balance), so their sum may pass full scale: it is bounced pre-master as
    # 32-bit float and headroom is judged after the master Limiter.
    premaster = bool(song.supplied and source_banks([v for v in score.lines if not v.muted])
                     and voices.amplitude(mix) >= 0.97)
    require(premaster or voices.amplitude(mix) < 0.97, "insufficient_headroom")
    return dict(
        source=song.digest,
        peakBefore=peak,
        safetyGain=scale,
        programs=profiles,
        forecastPeak=voices.amplitude(mix),
        edits=probe.measure(scratch, voices.RATE, plan),
        lifted=lifted,
        editLifted=edit_lifted,
        **({"editPicks": picks} if picks else {}),
        **({"premaster": True} if premaster else {}),
    )


# A3 (owner criterion): every note must peak above -60 dBFS in its own render. When the level fit leaves a note
# under that floor, only that note's velocity is raised, just past the floor (+0.5 dB margin), never deleted.
A3_FLOOR = 0.001
A3_TARGET = A3_FLOOR * 10 ** (0.5 / 20)


def lift(clock, line, zones):
    mapping = layout(zones)
    counters = defaultdict(int)
    rows, changed, gains = list(line.rows), [], []
    for i, (a, b, k, v) in enumerate(line.rows):
        cycle = counters[k] % len(mapping)
        counters[k] += 1
        frames = round(clock.seconds(b) * voices.RATE) - round(clock.seconds(a) * voices.RATE)

        def peak(vel):
            return voices.amplitude(render.note(zones[int(mapping[cycle, k, vel])], k, vel, frames)[:frames])

        before = peak(v)
        if before > A3_FLOOR:
            continue
        w = v
        while w < 127 and peak(w) < A3_TARGET:
            w += 1
        rows[i] = (a, b, k, w)
        changed.append([i, w])
        gains.append(round(20 * math.log10(max(peak(w), 1e-12) / max(before, 1e-12)), 2))
    return replace(line, rows=tuple(rows)), dict(count=len(changed), rows=changed, dB=gains)


def apply_lift(score, lifted):
    if not lifted:
        return score
    lines = []
    for line in score.lines:
        rows = list(line.rows)
        for i, w in lifted.get(line.name, {}).get("rows", []):
            a, b, k, _ = rows[i]
            rows[i] = (a, b, k, w)
        lines.append(replace(line, rows=tuple(rows)))
    return replace(score, lines=tuple(lines))


def prepare(song, folder, freeze, emit=lambda *_: None):
    require(freeze == revision(), "settings_changed")
    private_dir(folder)
    put_json(folder / "settings.json", freeze)
    target = inventory.freeze_accompaniment(song, folder) if song.supplied else None
    original, report = transcribe.write(song, folder / "Transcription", key(freeze), emit)
    draft = original_lines(dynamics(song, original, folder, emit))
    score, a7 = conform.conform(draft, song)
    kept = original_roles()
    require(all(a == b for a, b in zip(draft.lines, score.lines, strict=True) if a.role in kept),
            "original_requires_conformance")
    lines, reasons = qualification.vocabulary(score)
    require(not reasons, "invalid_draft")
    evidence = folder / "preview.json"
    if evidence.exists():
        result = read_json(evidence)
        require(
            result["checksum"] == key(result["forecast"]) and result["forecast"]["source"] == song.digest,
            "forecast_changed",
        )
        for line, expected in zip(score.lines, result["forecast"]["programs"]):
            _, observed = instruments.load(*program_files(folder, line))
            require(
                expected["patch"] == observed["sha"]
                and expected["name"] == line.name
                and expected["mapping"] == digest(program_files(folder, line)[1]),
                "bank_changed",
            )
        require(len(result["forecast"]["programs"]) == len(score.lines), "incomplete_bank")
    else:
        forecast = programs(song, score, folder, emit)
        result = dict(checksum=key(forecast), forecast=forecast)
        put_json(evidence, result)
    lifted = result["forecast"].get("lifted", {})
    require(not any(line.name in lifted for line in score.lines if line.role in kept), "original_lifted")
    score = apply_lift(score, lifted)
    for record in a7:
        record["a3Lift"] = lifted.get(record["name"], dict(count=0, rows=[], dB=[]))
        if record["before"] or record["warnings"] or record["a3Lift"]["count"]:
            emit("a7", record)
    put_json(folder / "a7.json", a7)
    report = dict(report, performance=key(asdict(score)), accompaniment=target)
    put_json(
        folder / "Score" / "performance.json",
        dict(score=asdict(score), measurements=report, source=dict(input=song.digest, revision=key(freeze))),
    )
    edit_lifted = result["forecast"].get("editLifted", {})
    edit, plan = probe.design(score, edit_lifted, result["forecast"].get("editPicks"))
    for obj, label in ((score, "Arrangement"), (edit, "Edit Study")):
        publish(folder / (label + ".mid"), midi.smf(obj))
    put_json(folder / "edit.json", dict(plan=plan, score=asdict(edit), lifted=edit_lifted,
                                         picks=result["forecast"].get("editPicks")))
    put_json(folder / "summary.json", dict(qualification="pending_host", lines=lines, **report))
    inventory.verify(song)
    require(freeze == revision(), "settings_changed")
    return score, result["forecast"]
