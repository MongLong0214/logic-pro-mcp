#!/usr/bin/env python3
"""project.bounce delivers the range that was asked for, whatever is selected in the project (#1695).

Two projects of 128 bars at 120 bpm with sound in bars 1 and 2, saved with one region of bar 2 selected and with one
Flex note of it selected. Logic opens its Bounce window on that selection. Run under LIVE.lock, no document open.
"""
import argparse
import os
import shutil
import wave
from pathlib import Path

from recipe_runner import Live

BAR = 96000  # frames at 48 kHz
FIXTURES = Path(os.environ.get("BOUNCE_RANGE_FIXTURES", Path.home() / ".hermes/cache/logic-cto/train-e-live/fixture"))
CASES = [("region_project", "BounceRegionSelected", "project"), ("note_project", "BounceNoteSelected", "project"),
         ("region_cycle", "BounceRegionSelected", "cycle"), ("note_cycle", "BounceNoteSelected", "cycle")]
points = [name for name, _, _ in CASES] + ["selection_kept", "closed"]


def heard(path):
    """Length in frames and the bars, from 0, that hold sound."""
    with wave.open(str(path), "rb") as audio:
        assert (audio.getframerate(), audio.getnchannels(), audio.getsampwidth()) == (48000, 2, 3), audio.getparams()
        length, bars, bar = audio.getnframes(), [], 0
        while data := audio.readframes(BAR):
            if max(abs(int.from_bytes(data[k:k+3], "little", signed=True)) for k in range(0, len(data) - 2, 48)) > 8000:
                bars.append(bar)
            bar += 1
    return length, bars


def selected(it):
    return sorted(it.get(e, "AXDescription") for e in it.regions(it.window()) if it.get(e, "AXSelected"))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--binary", required=True)
    parser.add_argument("--out", type=Path, required=True)
    args = parser.parse_args()
    out = args.out.resolve()
    out.mkdir(parents=True, exist_ok=True)
    it = Live(args.binary, out, False)
    passed, problems, kept = set(), {}, []
    try:
        it.start()
        for name, fixture, wanted in CASES:
            project = out / f"{name}.logicx"
            shutil.copytree(FIXTURES / f"{fixture}.logicx", project)
            try:
                reply, refused = it.call("project.open", dict(path=str(project), confirmed=True))
                assert not refused, reply
                it.pinned_document = str(project)
                it.ready(30)
                before = selected(it)
                assert before == ["v030-tone2"], f"fixture opened with {before}"
                reply, refused = it.call("project.bounce", dict(path=str(project), output_dir=str(out), filename=name, range=wanted,
                                                                file_type="wav", bit_depth="24", sample_rate=48000))
                shown = reply.get("settings") or {}
                target = out / f"{name}.wav"
                length, bars = heard(target) if target.exists() else (0, [])
                kept.append(selected(it) == before)
                it.note(case=name, length=length, bars=bars, start=shown.get("start"), end=shown.get("end"), kept=kept[-1])
                asked = (128 * BAR, "129 1 1 1", True) if wanted == "project" else (4 * BAR, "5 1 1 1", False)
                got = (length, shown.get("end"), shown.get("whole_project"))
                assert (not refused and reply.get("state") == "A" and got == asked and shown.get("start") == "1 1 1 1"
                        and bars == [0, 1]), f"{reply.get('state')} {reply.get('failure_stage')} {got} instead of {asked}, bars {bars}"
                passed.add(name)
            except Exception as error:  # the next case has its own copy
                problems[name] = repr(error)[:400]
            finally:
                it.call("project.close", dict(path=str(project), saving="no", confirmed=True))
        if len(kept) == len(CASES) and all(kept):
            passed.add("selection_kept")
        if it.osa("get count of documents") == "0":
            passed.add("closed")
    finally:
        if it.server and it.server.poll() is None:
            it.server.stdin.close()
            it.server.wait(15)
        it.record.close()
    for point in points:
        print("PASS" if point in passed else "FAIL", point, problems.get(point, ""))
    print(f"RESULT {len(passed)}/{len(points)}")
    return int(len(passed) != len(points))


if __name__ == "__main__":
    raise SystemExit(main())
