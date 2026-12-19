"""Dev-only oracle for the #1906 offline editor tests: applies one edit with logicxkit
(https://github.com/phierceweb/logicxkit, Apache-2.0, pinned 6713ad3) to a ProjectData and
writes the result, so a test can compare our Swift edit byte for byte. Not used at runtime.

usage: logicxkit-oracle.py IN OUT OP ARGS...
  move SLOT TICK | rename SLOT NAME | copy SLOT TICK (prints the new slot and sequence id)
  wav NUMBER TICK WAV FOLDER (a WAV on the track of listed audio region NUMBER)
  check (validates IN with logicxkit, writes its region listing to OUT) | tempo_add TICK BPM | tempo_set BPM
"""
import sys

from logicxkit.logic.services.regions.region_edit import move_region, rename_region
from logicxkit.logic.services.regions.region_locate import listed
from logicxkit.logic.services.song.tempo_write import add_tempo, set_tempo
from logicxkit.logic.services.midi.midi_edit import copy_region


def number(data: bytes, slot: int) -> int:
    hits = [loc.number for loc in listed(data) if loc.midi and loc.midi.slot == slot]
    if len(hits) != 1:
        raise SystemExit(f"slot {slot}: {len(hits)} regions")
    return hits[0]


def main() -> None:
    src, dst, op, *args = sys.argv[1:]
    data = open(src, "rb").read()
    if op == "move":
        out = move_region(data, number(data, int(args[0])), int(args[1]))
    elif op == "rename":
        out = rename_region(data, number(data, int(args[0])), args[1])
    elif op == "check":
        from logicxkit.logic.services.regions.audio_write import measured_count
        from logicxkit.logic.services.stream.stream import project_records
        from logicxkit.logic.services.stream.validate import require_valid
        require_valid(data)
        try:
            files = measured_count(project_records(data))
        except ValueError:
            files = -1                       # not in the layout logicxkit's import extends
        lines = [f"audio_files {files}"]
        lines += [f"{loc.kind} {loc.region.start} {(loc.midi or loc.audio).name}" for loc in listed(data)]
        open(dst, "w").write("\n".join(lines) + "\n")
        return
    elif op == "wav":
        from pathlib import Path
        from logicxkit.logic.services.regions.audio_write import add_audio_region
        loc = listed(data)[int(args[0]) - 1]
        out, _report = add_audio_region(data, track=loc.audio.track, start=int(args[1]), wav=Path(args[2]), media_folder=Path(args[3]))
    elif op == "copy":
        track = next(loc.midi.track for loc in listed(data) if loc.midi and loc.midi.slot == int(args[0]))
        out, report = copy_region(data, int(args[0]), track, int(args[1]))
        print(report["slot"], report["seq_id"])
    elif op == "tempo_add":
        out = add_tempo(data, int(args[0]), float(args[1]))
    elif op == "tempo_set":
        out = set_tempo(data, float(args[0]))
    else:
        raise SystemExit(f"unknown op {op}")
    open(dst, "wb").write(out)


if __name__ == "__main__":
    main()
