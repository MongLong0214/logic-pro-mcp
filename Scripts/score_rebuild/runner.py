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
    return dict(code={f.name: digest(f) for f in sorted(here.glob("*.py"))},
                systemKit=digest(SYSTEM_KIT) if SYSTEM_KIT.is_file() else None,
                models={**MODELS, **NETWORKS}, numpy=np.__version__, scipy=scipy.__version__,
                soundfile=soundfile.__version__, mido=version("mido"), ort=onnxruntime.__version__)


def _part(song, score, i, lines):
    """Share masks between lines split from the same source."""
    part = song.parts[i]
    pcm = inventory.decode(part.clip, voices.RATE)
    strokes = voices.isolate(score.clock, lines, pcm)
    energy = {name: sum(float(np.sum(np.square(x.audio, dtype=np.float64))) for x in series)
              for name, series in strokes.items()}
    total = sum(energy.values())
    require(total > 0., "silent_extraction")
    for line in lines:
        strikes = strokes[line.name]
        intended = (voices.rms(pcm) * math.sqrt(energy[line.name] / total)
                    * math.sqrt(song.mix.seconds / score.clock.starts[-1]))
        zones = multisample(line.role, strikes)
        yield line, render.calibration(score.clock, line, zones, intended)


def program_files(folder, line):
    return folder / "Instruments" / line.name, folder / "Mappings" / (line.name + ".json")


def _drafts(song, score, folder, emit):
    for i in range(len(song.parts)):
        lines = [line for line in score.lines if line.part == i]
        if not lines:
            continue
        if not all(program_files(folder, line)[1].exists() for line in lines):
            for line, zones in _part(song, score, i, lines):
                instruments.save(line.name, zones, *program_files(folder, line))
        for line in lines:
            zones, _ = instruments.load(*program_files(folder, line))
            emit("instrument", dict(part=i, zones=len(zones)))
            yield line, zones


def programs(song, score, folder, emit):
    """Estimate a single headroom factor. Never normalize the comparison to a recorded bounce."""
    size = round(score.clock.starts[-1] * voices.RATE)
    preview = np.zeros((size, 2), "f")
    root = folder / "Draft"
    for line, zones in _drafts(song, score, root, emit):
        audio, response = render.safety(score.clock, line, zones)
        require(response["silentVoices"] == 0, "silent_voice_before_mixing")
        preview += audio
    peak = voices.amplitude(preview)
    del preview
    require(peak > 0, "silent_mix")
    scale = min(1., .89 / peak)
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
        report.update(patch=record["sha"], mapping=digest(receipt), name=line.name,
                      zones=len(actual), roots=len({v.root for v in actual}), cycles=len(hit),
                      coverage=int((hit[0] >= 0).sum()), total=128 * 127,
                      loops=sum(z.loop is not None for z in actual))
        profiles.append(report)
        mix += sound
        scratch += render.play(exercise.clock, edited, actual)[0]
    require(voices.amplitude(mix) < .97, "insufficient_headroom")
    return dict(source=song.digest, peakBefore=peak, safetyGain=scale, programs=profiles,
                forecastPeak=voices.amplitude(mix), edits=probe.measure(scratch, voices.RATE, plan))


def prepare(song, folder, freeze, emit=lambda *_: None):
    require(freeze == revision(), "settings_changed")
    private_dir(folder)
    put_json(folder / "settings.json", freeze)
    score, report = transcribe.write(song, folder / "Score", key(freeze), emit)
    lines, reasons = qualification.vocabulary(score)
    require(not reasons, "invalid_draft")
    evidence = folder / "preview.json"
    if evidence.exists():
        result = read_json(evidence)
        require(result["checksum"] == key(result["forecast"]) and result["forecast"]["source"] == song.digest,
                "forecast_changed")
        for line, expected in zip(score.lines, result["forecast"]["programs"]):
            _, observed = instruments.load(*program_files(folder, line))
            require(expected["patch"] == observed["sha"] and expected["name"] == line.name
                    and expected["mapping"] == digest(program_files(folder, line)[1]), "bank_changed")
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
