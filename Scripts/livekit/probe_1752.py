#!/usr/bin/env python3
"""Shared synthetic populated Logic fixture. Run in the score-rebuild coordinator lane."""
from dataclasses import asdict, replace
from hashlib import sha256
import io
import os
from pathlib import Path
import sys

import mido
import numpy as np
import soundfile as sf

sys.path.insert(0, str(Path(__file__).resolve().parents[2]))
from Scripts.score_performance.align import align_project
from Scripts.score_rebuild import arrange, beat, dynamics, instruments, midi, runner
from Scripts.score_rebuild.storage import digest, key, private_dir, publish, put_json, require
from Scripts import score_rebuild_roundtrip as trip


def fixture(folder):
    """A pickup, repeated chorus, independent accents, two test oscillators and a noise sweep."""
    clock = beat.Clock.make([500000]*2 + [600000]*4, [(4, 4)]*2 + [(6, 8)]*4)
    bounds = ((0, 11, 127), (clock.end-2, 11, 127))
    hits = [*range(2880, 7680, 960), *range(7680, 16321, 480)]
    rows = tuple((t, t + (960 if t == 3840 else 240), 48, 90) for t in hits)
    sweep = tuple((7680+i*240, 11, 35+i*5) for i in range(16))
    kit = arrange.Line(0, "effects", "", "Sweep", "Pulse", "", 0, rows,
                       tuple(sorted(bounds + sweep + ((3600, 64, 127), (4080, 64, 0)))))
    lines = [kit]
    tones = ((480, 1440, 69, 80), (1920, 2880, 69, 110), (3360, 8080, 81, 80))
    for i, name in enumerate(("Split", "Center"), 1):
        lines.append(midi.BentLine(i, "keyboard", "", name, "Keys " + str(i), "", 0, tones,
                                   bounds, bends=((9600, (-1)**i * 4097), (9840, 0))))
    score = arrange.Score(clock, tuple(lines), ((3840, "Chorus A"), (7680, "Chorus B")))
    doc = mido.MidiFile(file=io.BytesIO(midi.smf(score)))
    doc.tracks[0] = midi._track([(t, 0, mido.MetaMessage("marker", text=n))
                                for t, n in score.markers], clock.end)
    buf = io.BytesIO()
    doc.save(file=buf)
    raw = buf.getvalue()
    publish(folder / "Supplied.mid", raw)
    private_dir(folder / "Draft")
    rate = 48000
    mix = np.zeros((round(clock.starts[-1]*rate), 2))
    paths = {}
    rng = np.random.default_rng(1752)
    for line in lines:
        samples = np.zeros_like(mix)
        zones = []
        if line == kit:
            for tick in hits:
                q = tick/960
                strength = .65 if q in (4, 8, 11, 14, 17) else .31 if q >= 8 and (q-8)%3 == 1.5 else .12
                start = round(clock.seconds(tick)*rate)
                x = np.cos(2*np.pi*np.arange(4800)*.13)*np.exp(-np.arange(4800)/1440)
                samples[start:start+len(x)] = strength*x[:, None]
            noise = rng.uniform(-.08, .08, (4800, 2))*np.exp(-np.arange(4800)[:, None]/1440)
            zones.append(dynamics.Zone(48, 0, 127, 0, 127, 0, None, noise.astype("f")))
        else:
            for a, b, k, v in tones:
                start, stop = (round(clock.seconds(t)*rate) for t in (a, b))
                x = .024*np.cos(2*np.pi*(440 if k == 69 else 880)*np.arange(stop-start)/rate)
                samples[start:stop, line.part-1] = x
            phase = 2*np.pi*440*np.arange(44100)/44100
            for side, (lo, hi, harmonic, weight) in enumerate(((0, 95, 3, .32), (96, 127, 2, .7))):
                x = .09*(np.sin(phase)+weight*np.sin(harmonic*phase))
                wave = np.column_stack([x, x])
                if line.part == 1:
                    wave[:, 1-side] = 0
                zones.append(dynamics.Zone(69, 0, 127, lo, hi, 0, (4410, 39690), wave.astype("f")))
        instruments.save(line.name, zones, *runner.program_files(folder, line))
        paths[line.region] = folder / (line.name + ".wav")
        sf.write(paths[line.region], samples, rate, subtype="FLOAT")
        mix += samples
    full = folder / "Mix.wav"
    sf.write(full, mix, rate, subtype="FLOAT")
    frozen = {p: digest(p) for p in [full, *paths.values(), folder / "Supplied.mid"]}

    def recover(data, base):
        tool = os.environ.get("SCORE_IO", str(Path.home()/".hermes/cache/logic-cto/ci-venv/score-io"))
        result = align_project(data, base, sf.read(full)[0],
                               {name: sf.read(path)[0] for name, path in paths.items()}, rate, tool)
        require(all(digest(p) == value for p, value in frozen.items()), "input_changed")
        return result

    return score, raw, recover


def check_import(setup, exported, titles):
    """Predict Logic 13.0's first import of this fixture. Later reads use the full observed wire."""
    pulse, *keys = setup.lines
    # Fifteen five-unit CC11 segments. Each adds four unit steps at 480 PPQ offsets 30,60,90,105.
    extra = tuple((tick+offset, 11, value+j) for tick, cc, value in pulse.cc
                  if cc == 11 and 7680 <= tick < 11280
                  for j, offset in enumerate((60, 120, 180, 210), 1))
    lines = [replace(pulse, cc=tuple(sorted(pulse.cc+extra)))]
    for line in keys:
        # Both wheels return from ±4097 in 16 intervals, alternating 8 and 7 export ticks.
        (start, value), end = line.bends
        step = 256 if value < 0 else -256
        steps = tuple((start+2*((15*i+1)//2), value+i*step) for i in range(16))
        lines.append(replace(line, bends=steps+(end,)))
    doc = mido.MidiFile(file=io.BytesIO(midi.smf(replace(setup, lines=tuple(lines)))))
    # Require the measured tick-zero C major and 25 fps zero offset, never discard arbitrary FF59/FF54.
    doc.tracks[0][1:1] = [mido.MetaMessage("key_signature", key="C"),
                          mido.MetaMessage("smpte_offset", frame_rate=25)]
    for lane in doc.tracks[1:]:
        lane.insert(0, mido.MetaMessage("channel_prefix", channel=0))
    buf = io.BytesIO()
    doc.save(file=buf)
    expected = buf.getvalue()
    return trip.aligned_export(expected, dict(sha256=sha256(expected).hexdigest()), exported,
                               titles=titles, exact=True)


def populate(s, score, root):
    """Create the supplied test project once, with a flat setup tempo and the native section list."""
    from Scripts.score_rebuild import locales
    setup = replace(score, clock=beat.Clock.make([500000]*5, 4))
    s.root, s.package, s.created, s.score = root, root/"Original.logicx", False, setup
    s.titles = {l.region: l.name for l in score.lines}
    s.src = root/"Layout.mid"
    s.meta = dict(lanes=dict(s.titles, **dict.fromkeys(n for _, n in score.markers)),
                  digest=publish(s.src, midi.host_import(setup)))
    s.settings()
    s.create(s.src)
    def retry():
        s.save_as(root/"Failed Cleanup.logicx")
        s.close()
        s.root = private_dir(root/"Retained")
        s.meta["lanes"] = dict(s.titles, **dict.fromkeys(n for _, n in score.markers))
        s.settings()
        s.create(s.src)
    locales.convert_markers(s, retry)
    locales.remove_empty(s, isolated=s.meta.get("isolated", ()))
    headers = locales.read_headers(s)
    s.save_as(s.package)
    s.close()
    return s.package, setup, headers


def alignment(s, live, folder, score, recover, passed):
    from Scripts.score_project import populated as project, package
    from Scripts.score_rebuild import locales
    source, setup, headers = populate(s, score, s.root)
    sealed = package.fingerprint(source)
    s.created = False
    with project.editing(s, source, sealed) as copy:
        project.reopen(s, copy)
        require(locales.read_headers(s) == headers, "headers_changed")
        before = project.export(s, "baseline")
        titles = {k: row[0] for k, row in zip(s.titles, headers)}
        check_import(setup, before, titles)
        markers = locales.positions(s)
        require(len(markers) == len(score.markers) and
                all(any(n in cell for cell in row) for row, (_, n) in zip(markers, score.markers)), "missing_marker")
        base = project.observed(s, source, copy, before,
                                {l.region: "noise" if l.role == "effects" else "tonal" for l in score.lines})
        aligned, plan = recover(before, base)
        publish(folder/"Recovered.mid", aligned)
        timeline = plan["timeline"]
        require(timeline["tempi"] == [["0", 500000], ["8", 600000]] and
                timeline["meters"] == [["0", 4, 4], ["8", 6, 8]] and
                timeline["evidence"]["downbeat_errors"] == [0]*5 and
                max(timeline["evidence"]["beat_errors"]) == 0, "grid_changed")
        put_json(folder/"grid.json", timeline)
        passed.add("audio-grid")
        require(plan["complete"] and not plan["diagnostics"] and
                len(plan["voices"]) == sum(len(l.rows) for l in score.lines), "coverage_incomplete")
        passed.add("coverage")
        output = copy.with_name("Aligned.logicx")
        clock = s.root/"Conductor.mid"
        publish(clock, project.conductor(aligned, plan, before))
        prior = project.export(s, "pre-clock")
        if prior != before:
            raise ValueError("changed_baseline " + trip.wire_difference(before, prior))
        require(s.doc(s.project()) == copy, "wrong_reopen")
        project.apply_clock(s, aligned, plan, before, titles)
        s.save_as(output)
        require(s.doc(s.project()) == output, "save_changed")
        trip.aligned_export(aligned, plan, project.export(s, "clock-saved"), titles=titles)
        s.close()
        s.score = score
        s.activate()
        project.reopen(s, output)
        after = project.export(s, "aligned")
        report = trip.aligned_export(aligned, plan, after, titles=titles)
        require(trip.events(after)[1] == [(0, 500000), (3840, 600000)], "wrong_transition")
        require(midi._in_force(trip.events(after)[2]) == [(0, 4, 4), (3840, 6, 8)], "wrong_meter_tick")
        require(locales.read_headers(s) == headers and locales.positions(s) == markers, "layout_changed")
        s.close()
        put_json(folder/"aligned.json", {k: v for k, v in report.items() if k != "alignment"})
        passed.add("reopened-events")
        return source, sealed, output, aligned, plan, headers, markers


def cleanup(s):
    from Scripts.score_rebuild import locales
    if getattr(s, "lost_front", False):
        raise RuntimeError("focus_lost")
    if s.own and s.in_project() and s.doc(s.own) == s.path:
        if s.created and s.path != s.package and not s.package.exists():
            locales.draft(s)
            s.save_as(s.root/"Unfinished Arrangement.logicx")
        if s.path and s.root in s.path.parents:
            s.restore_output()
            s.restore_collection()
            s.close()
    if not s.own and not s.windows():
        s.revert_policy()
    require(not s.own and not s.windows() and not s.policy and not s.output and not s.collection, "cleanup_unverified")


def remove_recovered(tmp, passed):
    require("originals-and-restoration" in passed and not any((tmp/"Preferences").glob("*")),
            "recovery_pending")
    if (tmp/"Preferences").is_dir():
        (tmp/"Preferences").rmdir()
    if not any(tmp.iterdir()):
        tmp.rmdir()


def run(points=(), continuation=None):
    import argparse
    import contextlib
    import signal
    import subprocess
    from recipe_runner import Live
    sys.path[:0] = [str(Path(__file__).resolve().parents[1]/"song_rebuild"),
                    str(Path(__file__).resolve().parents[1])]
    import live_revisions
    parser = argparse.ArgumentParser()
    parser.add_argument("--binary", required=True)
    parser.add_argument("--out", type=Path, required=True)
    args = parser.parse_args()
    points = ("audio-grid", "coverage", "reopened-events", *points, "originals-and-restoration")
    passed = set()
    reason = "incomplete"
    def timeout(*_):
        raise TimeoutError("probe_timeout")

    signal.signal(signal.SIGALRM, timeout)
    signal.alarm(520)
    try:
        out = args.out.resolve()
        out.mkdir(mode=0o700, parents=True, exist_ok=False)
        tmp = private_dir(out/"Stages")
        with (out/"probe.log").open("w") as log, \
                contextlib.redirect_stdout(log):
            folder = private_dir(Path(tmp)/"Build"/"Fixture")
            score, raw, recover = fixture(folder)
            value = asdict(trip.plain(score))
            put_json(folder/"Score/performance.json", dict(score=value, measurements=dict(performance=key(value))))
            put_json(folder/"settings.json", runner.revision())
            put_json(folder/"request.json", dict(project="Probe - Instrumental Rebuild v01"))
            live = Live(args.binary, out, False)

            def work(s, build, kind, base, path, hashes):
                s.root = path.parent
                try:
                    live.start()
                    result = alignment(s, live, folder, score, recover, passed)
                    source, sealed, *binding = result
                    if continuation:
                        continuation(s, live, folder, hashes, passed, *binding)
                    from Scripts.score_project.package import fingerprint
                    require(sealed == fingerprint(source) and (folder/"Supplied.mid").read_bytes() == raw and
                            digest(s.src) == s.meta["digest"], "original_changed")
                except Exception as error:
                    print("stage failed", type(error).__name__, str(error), flush=True)
                    raise
                finally:
                    signal.alarm(70)
                    try:
                        cleanup(s)
                    finally:
                        if getattr(s, "cold_ax", None):
                            s.cold_ax.close()
                        if live.server:
                            live.server.stdin.close()
                            try:
                                live.server.wait(10)
                            except subprocess.TimeoutExpired:
                                live.server.kill()
                                live.server.wait(5)
                        live.record.close()
                passed.add("originals-and-restoration")

            live_revisions.session(folder, work)
            for name in ("grid.json", "aligned.json", "measurements.json"):
                if (folder/name).is_file():
                    publish(out/name, (folder/name).read_bytes())
        remove_recovered(tmp, passed)
    except Exception as error:
        reason = type(error).__name__ + " " + " ".join(str(error).split())[:512]
        passed.discard("originals-and-restoration")
    finally:
        signal.alarm(0)
    for point in points:
        print("PASS", point) if point in passed else print("FAIL", point, reason)
    count = sum(p in passed for p in points)
    print(f"RESULT {count}/{len(points)}")
    return int(count != len(points))


if __name__ == "__main__":
    raise SystemExit(run())
