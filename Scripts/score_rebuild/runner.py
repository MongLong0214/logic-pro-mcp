"""Create and verify reusable local instruments and a separate edit exercise."""

from dataclasses import asdict, replace
import math
from pathlib import Path

import numpy as np

from . import instruments, inventory, midi, probe, qualification, render, transcribe, voices
from .dynamics import layout, multisample
from .storage import digest, key, private_dir, publish, put_json, read_json, require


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


def dynamics(song, score, folder, emit):
    """A completed part checkpoint retains the actual velocities and the bank together."""
    root = folder / "Draft"
    updates = {}
    for i, part in enumerate(song.parts):
        lines = [v for v in score.lines if v.part == i]
        if not lines:
            continue
        file = root / ("velocity-%03d.json" % i)
        token = key(dict(source=part.clip.sha, clock=asdict(score.clock), lines=[asdict(v) for v in lines]))
        if not file.exists():
            bundle = list(_part(song, score, i, lines))
            target = inventory.decode(part.clip, voices.RATE)
            gains = {}
            for line, zones in render.expression(score.clock, target, bundle, tiers=bool(song.supplied)):
                mapping = instruments.save(line.name, zones, *program_files(root, line))
                gains[line.name] = dict(bank=key(mapping), velocities=[v for _, _, _, v in line.rows])
            put_json(file, dict(source=token, changes=gains, checksum=key(gains)))
            del target, bundle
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
            updates[line.name] = replace(line, rows=tuple(rows))
            emit("instrument", dict(part=i, zones=len(zones)))
    return replace(score, lines=tuple(updates[v.name] for v in score.lines))


def programs(song, score, folder, emit):
    """Estimate a single headroom factor. Never normalize the comparison to a recorded bounce."""
    size = round(score.clock.starts[-1] * voices.RATE)
    preview = np.zeros((size, 2), "f")
    root = folder / "Draft"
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
    exercise, plan = probe.design(score)
    scratch = np.zeros((round(exercise.clock.starts[-1] * voices.RATE), 2), "f")
    profiles = []
    for line, edited in zip(score.lines, exercise.lines):
        zones, _ = instruments.load(*program_files(root, line))
        scaled = [replace(z, wave=(z.wave * float(scale)).astype("f")) for z in zones]
        dest, receipt = program_files(folder, line)
        instruments.save(line.name, scaled, dest, receipt)
        actual, record = instruments.load(dest, receipt)
        sound, report = render.safety(score.clock, line, actual)
        require(report["silentVoices"] == 0, "silent_voice_after_mixing")
        hit = layout(actual)[:, :, 1:]
        require(np.all(hit >= 0), "incomplete_coverage")
        report.update(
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
        mix += sound
        scratch += render.play(exercise.clock, edited, actual)[0]
    require(voices.amplitude(mix) < 0.97, "insufficient_headroom")
    return dict(
        source=song.digest,
        peakBefore=peak,
        safetyGain=scale,
        programs=profiles,
        forecastPeak=voices.amplitude(mix),
        edits=probe.measure(scratch, voices.RATE, plan),
    )


def prepare(song, folder, freeze, emit=lambda *_: None):
    require(freeze == revision(), "settings_changed")
    private_dir(folder)
    put_json(folder / "settings.json", freeze)
    original, report = transcribe.write(song, folder / "Transcription", key(freeze), emit)
    score = dynamics(song, original, folder, emit)
    report = dict(report, performance=key(asdict(score)))
    put_json(
        folder / "Score" / "performance.json",
        dict(score=asdict(score), measurements=report, source=dict(input=song.digest, revision=key(freeze))),
    )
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
    edit, plan = probe.design(score)
    for obj, label in ((score, "Arrangement"), (edit, "Edit Study")):
        publish(folder / (label + ".mid"), midi.smf(obj))
    put_json(folder / "edit.json", dict(plan=plan, score=asdict(edit)))
    put_json(folder / "summary.json", dict(qualification="pending_host", lines=lines, **report))
    inventory.verify(song)
    require(freeze == revision(), "settings_changed")
    return score, result["forecast"]
