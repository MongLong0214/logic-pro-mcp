"""Order the outputs of an existing verified PCM host and restore its state."""
from copy import deepcopy
from hashlib import sha256
import json
import math
import os
from pathlib import Path
import re


class RenderError(ValueError):
    pass


def check(test, code="invalid_revision"):
    if not test:
        raise RenderError(code)


def digest(value):
    return sha256(json.dumps(value,sort_keys=True,separators=(",",":"),allow_nan=False).encode()).hexdigest()


def jobs(plan):
    check(all(plan.get(key) for key in ("source","project","revision","parts","score","empty_score",
                                        "controls","inputs","voices","bars")))
    check(plan["source"] != plan["project"] and plan["score"] != plan["empty_score"])
    bars, padding = plan["bars"], plan["padding"]
    check(len(bars) >= 2 and bars[0] == 0 and all(type(n) is int for n in bars)
          and all(a < b for a,b in zip(bars,bars[1:])) and type(padding) is int and padding > 0)
    check(plan["stage"] in ("final","pre_master") and math.isfinite(plan["gain_db"]))
    tracks, parts = {}, plan["parts"]
    for part, desc in parts.items():
        check(re.fullmatch("[A-Za-z0-9_][A-Za-z0-9_-]{0,63}",part)
              and not part.startswith("remove-") and part not in {"mix","muted","no_notes"})
        check(desc["spans"] and desc["tracks"])
        for start, end in desc["spans"]:
            check(type(start) is type(end) is int and 0 <= start < end <= bars[-1]-padding)
        for track in desc["tracks"]:
            check(track and track not in tracks)
            tracks[track] = part
    matrix = [("mix",set(parts))]
    matrix.extend((p,{p}) for p in parts)
    matrix.extend(("remove-"+p,set(parts)-{p}) for p in parts)
    matrix.extend([("muted",set()), ("no_notes",set(parts))])
    result = {}
    for name, sounding in matrix:
        before_master = name in parts and plan["stage"] == "pre_master"
        result[name] = dict(project=plan["project"],revision=plan["revision"],voices=plan["voices"],
                            score=plan["empty_score" if name=="no_notes" else "score"],
                            controls=plan["controls"], cycle=False, range=[0,bars[-1]],
                            gain_db=0 if before_master else plan["gain_db"],
                            stage="pre_master" if before_master else "final",
                            tracks=[dict(id=t,part=p,mute=p not in sounding) for t,p in tracks.items()],
                            format=dict(rate=44100,channels=2,bits=24,container="WAVE",interleaved=True,
                                        offline=True,normalize=False,dither=False,tail=False,second_pass=False,
                                        import_project=False,import_library=False))
    return result


def _confirmed(host, target):
    observed = deepcopy(host.observe())
    for track in observed.get("tracks",[]):
        check(track.pop("region",None) is track.get("mute")
              and track.pop("inspector",None) is track.get("mute"),"mute_unconfirmed")
    check(digest(target) == digest(observed),"target_changed")


def _owned(state, plan):
    check(state.get("project") == plan["project"] and state.get("revision") == plan["revision"],
          "foreign_project")


def recover(host, plan, directory):
    marker = Path(directory)/"restore.json"
    check(marker.is_file() and not marker.is_symlink(),"missing_journal")
    record = json.loads(marker.read_bytes())
    check(record["plan"] == digest(plan) and record["digest"] == digest(record["state"]),"changed_journal")
    _owned(record["state"],plan)
    _owned(host.snapshot(),plan)
    host.restore(deepcopy(record["state"]))
    check(host.snapshot() == record["state"], "restoration_unverified")
    marker.unlink()


def render(host, plan, directory):
    """The host owns UI operations, path selection and verified output from the PCM command."""
    from .verify import measure

    matrix = jobs(plan)
    directory = Path(directory)
    directory.mkdir(mode=0o700,exist_ok=False)
    state = deepcopy(host.snapshot())
    _owned(state,plan)
    marker = directory/"restore.json"
    with marker.open("x") as stream:
        json.dump(dict(plan=digest(plan),state=state,digest=digest(state)),stream,allow_nan=False)
        stream.flush()
        os.fsync(stream.fileno())
    fd = os.open(directory,os.O_RDONLY)
    try:
        os.fsync(fd)
    finally:
        os.close(fd)
    try:
        for name, target in matrix.items():
            _owned(host.snapshot(),plan)
            path = directory/(name+".wav")
            check(not path.exists() and not path.is_symlink(),"existing_output")
            host.set_target(deepcopy(target))
            _confirmed(host,target)
            actual = host.bounce(path)
            check(actual == path and path.is_file() and not path.is_symlink(),"filename_changed")
            _confirmed(host,target)
    finally:
        recover(host, plan, directory)
    return measure(directory,plan)
