#!/usr/bin/env python3
"""What the two meters of a Mixer strip say while a song plays (#2067): text, pace, and where in the strip they measure.

A copy of the note probe's project plays one tone of a known peak. The tone's track is played at three fader levels, so
the numbers tell whether the meter stands before or after the fader, on the track and on Stereo Out.
"""
import argparse
import array
from pathlib import Path
import shutil
import signal
import math
import time
import wave

from recipe_runner import Live, wait_for
from session_fixture import select_mode, set_mixer

FIXTURE = Path.home() / ".hermes/cache/logic-cto/train-e-live/fixture/FlexPitch.logicx"
METERS = dict(peak="mixerPeakLevelMeter", reduction="mixerGainReductionMeterControl")
TEXTS = ("AXValue", "AXValueDescription", "AXTitle", "AXHelp", "AXEnabled")
LEVELS = ("0.0", "-12.0", "-6.0")


def require(ok, reason):
    if not ok:
        raise RuntimeError(str(reason)[:600])


def tone_peak(project):
    with wave.open(str(project / "Media/Audio Files/v030-tone2.wav")) as f:
        require(f.getsampwidth() == 2, "expected 16 bit")
        samples = array.array("h", f.readframes(f.getnframes()))
    return 20 * math.log10(max(map(abs, samples)) / 32768)


def meters(it):
    rows = []
    for name, strip in it.named_strips(it.mixer_area()):
        found = {}
        for e, _ in it.ax.walk(strip, 2):
            for key, label in METERS.items():
                if it.L.matches(it.get(e, "AXDescription"), label):
                    found[key] = e
        rows.append((name, found))
    return rows


def texts(it, rows):
    return {f"{i} {name} {key}": [str(it.get(e, a)) for a in TEXTS] for i, (name, found) in enumerate(rows)
            for key, e in found.items()}


def play(it, rows, seconds):
    """Read only AXValue, as fast as it goes. Return each meter's changes with their time."""
    reply, refused = it.call("transport.goto_bar", dict(bar=1))
    require(not refused, reply)
    reply, refused = it.call("transport.play")
    require(not refused, reply)
    start, turns, series = time.monotonic(), 0, {}
    middle = None
    while time.monotonic() - start < seconds:
        for i, (name, found) in enumerate(rows):
            for key, e in found.items():
                value, held = str(it.get(e, "AXValue")), series.setdefault(f"{i} {name} {key}", [])
                if not held or held[-1][1] != value:
                    held.append((round(time.monotonic() - start, 3), value))
        turns += 1
        if middle is None and time.monotonic() - start > 3:
            middle = texts(it, rows)
    spent = time.monotonic() - start
    reply, refused = it.call("transport.stop")
    require(not refused, reply)
    return dict(turns=turns, ms_per_turn=round(1000 * spent / turns, 1), series=series, middle=middle)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--binary", required=True)
    parser.add_argument("--out", required=True, type=Path)
    args = parser.parse_args()
    args.out.mkdir(parents=True)
    points, passed, problem = ["strips", *(f"play {x}" for x in LEVELS), "cleanup"], set(), "not reached"
    it = Live(args.binary, args.out.resolve(), False)
    it.copy = args.out.resolve() / "Meters.logicx"

    def timeout(*_):
        raise TimeoutError("probe deadline")

    signal.signal(signal.SIGALRM, timeout)
    signal.alarm(240)
    try:
        shutil.copytree(FIXTURE, it.copy)
        it.note(tone_peak_dbfs=round(tone_peak(it.copy), 2))
        it.start()
        reply, refused = it.call("project.open", dict(path=str(it.copy), confirmed=True))
        require(not refused, reply)
        it.bring(it.L.LOGIC_BUNDLE)
        it.ready()
        set_mixer(it, 1)
        select_mode(it, "mixerPresentationAll")
        rows = wait_for(lambda: meters(it), lambda r: len(r) > 4 and any("peak" in f for _, f in r), 10)
        before = texts(it, rows)
        it.note(stopped=before)
        print("MEASURE stopped", *(f"{k}={v[0]}" for k, v in before.items()), sep=" | ")
        require(any("peak" in f for _, f in rows), "no peak meter found")
        passed.add("strips")
        track = next(i for i, n in enumerate(it.read_tracks()) if "Audio 3" in n)
        for level in LEVELS:
            reply, refused = it.call("mixer.set_volume", dict(index=track, level_db=level))
            require(not refused and reply.get("state") == "A", reply)
            # Setting a level can make Logic draw the strip again.
            rows = meters(it)
            result = play(it, rows, 6)
            it.note(level=level, **result, after=texts(it, rows))
            print(f"MEASURE fader={level} ms_per_turn={result['ms_per_turn']}")
            for key, held in result["series"].items():
                if len(held) > 1:
                    print(f"MEASURE fader={level} {key} changes={len(held)} first={held[:12]} last={held[-1]}")
            passed.add(f"play {level}")
    except Exception as exc:
        problem = repr(exc)
        it.note(failure=problem)
    finally:
        signal.alarm(60)
        try:
            if it.osa("get count of documents") == "1" and Path(it.osa("get path of every document")).resolve() == it.copy:
                it.call("project.close", dict(path=str(it.copy), saving="no", confirmed=True))
            require(it.osa("get count of documents") == "0", "document still open")
            shutil.rmtree(it.copy)
            passed.add("cleanup")
        except Exception as exc:
            problem += " cleanup: " + repr(exc)
        finally:
            if it.server and it.server.poll() is None:
                it.server.terminate()
            it.record.close()
            signal.alarm(0)
    for point in points:
        print("PASS" if point in passed else "FAIL", point, "" if point in passed else problem)
    print(f"RESULT {len(passed)}/{len(points)}")
    return int(len(passed) != len(points))


if __name__ == "__main__":
    raise SystemExit(main())
