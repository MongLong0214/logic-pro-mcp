"""Render a fixed four-part score and measure MIDI refinement against the original."""

import argparse
import io
import json
import random
import subprocess
from pathlib import Path

import mido
import numpy as np
import soundfile as sf

from .score_rebuild import (
    arrange,
    inventory,
    midi,
    notes,
    reference,
    refine,
    runner,
    storage,
    transcribe,
)

PROGRAMS = {"bass": 33, "drums": 0, "guitar": 25, "keyboard": 0}
RATE = 44100


def fixture(role, seed):
    """Sixteen bars with repeated strikes, syncopation, strumming and overlapping parts."""
    rng = random.Random(seed)
    events = []
    for bar, root in enumerate((36, 33, 29, 31, 36, 40, 29, 31, 33, 29, 36, 31, 38, 31, 36, 36)):
        third = 3 if root in (33, 38, 40) else 4

        def add(at, pitch, beats, strength=90, bar=bar):
            start = 960 + bar * 3840 + round(at * 960)
            end = start + round(beats * 960)
            events.extend([(start, rng.randint(strength - 13, strength + 13), pitch), (end, 0, pitch)])

        if role == "bass":
            for at, step, span in [
                (0, 0, 0.83),
                (1, 0, 0.36),
                (1.5, 7, 0.42),
                (2, 12, 0.71),
                (3, 7, 0.39),
                (3.5, third, 0.33),
            ]:
                add(at, root + step, span)
        elif role == "drums":
            for i in range(8):
                add(i / 2, 46 if i == 7 and bar % 2 else 42, 0.16, 77 if i % 2 else 94)
            for t in (0, 1.5, 2, 2.75):
                add(t, 36, 0.18, 103)
            for t in (1, 3):
                add(t, 38, 0.18, 98)
            if bar % 4 == 0:
                add(0, 49, 0.8)
            if bar % 4 == 3:
                add(3.25, 47, 0.16)
                add(3.5, 43, 0.22)
        elif role == "guitar":
            for j, step in enumerate([0, 7, 12 + third, 7]):
                add(j * 0.5, root + 12 + step, 0.47 if j == 3 else 0.83)
            for at in (2, 3.25):
                for j, step in enumerate([0, 7, 12 + third, 19]):
                    add(at + j * 0.021, root + 12 + step, 0.87 if at == 2 else 0.49)
        else:
            for at, span in [(0, 1.27), (1.5, 0.39), (2, 1.57)]:
                for step in (0, 12 + third, 19, 24):
                    add(at, root + 12 + step, span)
            add(2.75, root + 36 + third, 0.44, 77)
    doc = mido.MidiFile(type=0, ticks_per_beat=960)
    track = doc.add_track(role)
    track.append(mido.MetaMessage("set_tempo", tempo=625000))
    channel = 9 if role == "drums" else 0
    track.append(mido.Message("program_change", channel=channel, program=PROGRAMS[role]))
    previous = 0
    for tick, velocity, pitch in sorted(events):
        track.append(
            mido.Message(
                "note_on" if velocity else "note_off",
                channel=channel,
                time=tick - previous,
                note=pitch,
                velocity=velocity,
            )
        )
        previous = tick
    buffer = io.BytesIO()
    doc.save(file=buffer)
    return buffer.getvalue()


def room_level(dry, audio):
    storage.require(
        dry.shape == audio.shape and np.isfinite(dry).all() and np.isfinite(audio).all() and np.any(dry),
        "invalid_room_signals",
    )
    direct = np.sum(dry * audio) / np.sum(dry * dry)
    energy = float(np.sum((direct * dry) ** 2))
    residual = float(np.sum((audio - direct * dry) ** 2))
    storage.require(energy > 0 and residual > 0, "unverified_room")
    ratio = float(10 * np.log10(residual / energy))
    storage.require(-35 < ratio < 0, "unverified_room")
    return ratio


def render(root, executable, seed):
    storage.require(not any(root.iterdir()), "render_directory_occupied")
    stems = storage.private_dir(root / "Stems")
    mix = np.zeros((44 * RATE, 2), dtype="f")
    receipt = {}
    for role, program in PROGRAMS.items():
        path = root / "Reference" / (role + ".mid")
        sha = storage.publish(path, fixture(role, seed))
        events = inventory.events(inventory.File(path, sha))
        commands = sorted(
            (round(t * RATE), v, n.key) for n in events for t, v in [(n.start, n.velocity), (n.stop, 0)]
        )
        control = "".join(f"{f} {k} {v}\n" for f, v, k in commands) + f"{len(mix)} -1 0\n"
        waves = []
        for wet in (0, 24):
            output = root / f"{role}-{wet}.wav"
            subprocess.run(
                [executable, str(program), role, reference.SYSTEM_KIT, output, str(wet)],
                input=control,
                text=True,
                check=True,
                timeout=90,
            )
            x, rate = sf.read(output, dtype="float32")
            storage.require(
                rate == RATE and x.shape == mix.shape and np.isfinite(x).all() and np.max(abs(x)) > 0.001,
                "invalid_sampler_render",
            )
            waves.append(x)
        dry, audio = waves
        ratio = room_level(dry, audio)
        audio = audio * (0.65 / np.max(abs(audio)))
        sf.write(stems / (role + ".wav"), audio, rate, subtype="PCM_24")
        mix += audio * 0.25
        receipt[role] = {
            "notes": len(events),
            "midi": sha,
            "roomDb": ratio,
            "program": program,
            "audio": storage.digest(stems / (role + ".wav")),
        }
    sf.write(root / "Mix.wav", mix, RATE, subtype="PCM_24")
    storage.put_json(
        root / "render.json",
        {
            "parts": receipt,
            "seed": seed,
            "wet": 24,
            "room": "mediumHall",
            "renderer": storage.digest(executable),
            "bank": storage.digest(reference.SYSTEM_KIT),
            "mix": storage.digest(root / "Mix.wav"),
        },
    )


def damaged(role, events, seed):
    """Export at a fixed 120 BPM, preserving source seconds modulo small performance errors."""
    rng = random.Random(seed)
    doc = mido.MidiFile(type=0, ticks_per_beat=960)
    track = doc.add_track(role)
    stamps = []
    channel = 9 if role == "drums" else 0

    def add(t, end, key, velocity):
        stamps.extend([(round(t * 1920), velocity, key), (round(end * 1920), 0, key)])

    unused = sorted(set(range(48, 65)) - {n.key for n in events})
    ghosts = noise = 0
    for i, n in enumerate(events):
        following = next((m.start for m in events[i + 1 :] if m.key == n.key), n.stop + 2)
        jitter = rng.uniform(-0.016, 0.016)
        end = min(following - 0.025, n.stop + rng.uniform(-0.025, 0.095))
        add(n.start + jitter, end, n.key, n.velocity)
        if i % 3 == 0 and following - end > 0.265:
            t = end + rng.uniform(0.085, 0.145)
            add(t, t + 0.09, n.key, rng.randint(24, 46))
            ghosts += 1
        if i % 6 == 0 and role != "drums":
            add(n.start + 0.044, n.start + 0.049, rng.choice(unused), 70)
            noise += 1
    previous = 0
    for tick, v, k in sorted(stamps):
        track.append(
            mido.Message(
                "note_on" if v else "note_off", note=k, velocity=v, channel=channel, time=tick - previous
            )
        )
        previous = tick
    buf = io.BytesIO()
    doc.save(file=buf)
    return buf.getvalue(), {"ghosts": ghosts, "noise": noise}


def evaluate(root):
    manifest = storage.read_json(root / "render.json")
    storage.require(
        manifest["room"] == "mediumHall"
        and manifest["wet"] == 24
        and manifest["bank"] == storage.digest(reference.SYSTEM_KIT),
        "benchmark_setup_changed",
    )
    for role, program in PROGRAMS.items():
        spec = manifest["parts"][role]
        path = root / "Reference" / (role + ".mid")
        storage.require(
            spec["program"] == program and storage.data(path) == fixture(role, manifest["seed"]),
            "benchmark_score_changed",
        )
        dry, sr = sf.read(root / f"{role}-0.wav", dtype="float32")
        wet, wr = sf.read(root / f"{role}-24.wav", dtype="float32")
        audio, ar = sf.read(root / "Stems" / (role + ".wav"), dtype="float32")
        storage.require(
            sr == wr == ar == RATE
            and wet.shape == audio.shape == (44 * RATE, 2)
            and abs(room_level(dry, wet) - spec["roomDb"]) < 0.001
            and np.max(abs(audio - wet * (0.65 / np.max(abs(wet))))) < 2e-7,
            "benchmark_render_changed",
        )
    song = inventory.collect(root / "Mix.wav", root / "Stems")
    storage.require(
        song.mix.sha == manifest["mix"]
        and len(song.parts) == 4
        and not song.unused
        and {p.role for p in song.parts} == set(PROGRAMS)
        and all(not p.midi and p.clip.sha == manifest["parts"][p.role]["audio"] for p in song.parts),
        "benchmark_inputs_changed",
    )
    revision = storage.key(runner.revision())
    dest = root / "Refinement" / revision
    inputs = storage.private_dir(dest / "Defects")
    defects = {}
    for role in PROGRAMS:
        path = root / "Reference" / (role + ".mid")
        truth = inventory.events(inventory.File(path, manifest["parts"][role]["midi"]))
        payload, defects[role] = damaged(role, truth, manifest["seed"])
        storage.publish(inputs / (role + ".mid"), payload)
    song = refine.bind(song, inputs)
    score, measurements = transcribe.write(song, dest, revision)
    result = {}
    for i, part in enumerate(song.parts):
        role = part.role
        path = root / "Reference" / (role + ".mid")
        truth = inventory.events(inventory.File(path, manifest["parts"][role]["midi"]))
        (line,) = [v for v in score.lines if v.part == i]
        storage.require(not line.cc, "unexpected_controls")
        path = dest / (line.region + ".mid")
        payload = midi.smf(arrange.Score(score.clock, (line,), score.markers))
        final = inventory.events(inventory.File(path, storage.publish(path, payload)))

        def compare(rows, truth=truth):
            return notes.compare([(n.start, n.key) for n in rows], [(n.start, n.key) for n in truth])

        result[role] = dict(
            **compare(final),
            before=compare(song.supplied[i])["f1"],
            **defects[role],
            edits=measurements["instruments"][i]["selection"],
        )
    bars = np.arange(16) * 2.5 + 0.625
    delta = np.min(abs(bars[:, None] - np.asarray(score.clock.starts)), axis=1)
    print(
        json.dumps(
            {
                "meter": score.clock.meter,
                "bpm": score.clock.bpm,
                "medianBarErrorMs": float(np.median(delta)) * 1000,
            }
        )
    )
    inventory.verify(song)
    storage.require(revision == storage.key(runner.revision()), "changed_code")
    storage.put_json(dest / "f1.json", result)
    print(json.dumps(result))
    return all(row["f1"] >= 0.93 for row in result.values())


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("root", type=Path)
    parser.add_argument("--render", type=Path)
    parser.add_argument("--seed", type=int, default=731)
    args = parser.parse_args()
    directory = storage.private_dir(args.root.resolve())
    if args.render:
        render(directory, args.render.resolve(), args.seed)
    raise SystemExit(0 if evaluate(directory) else 1)
