"""Inspect actual decoded samples before a render can be scored."""
from contextlib import ExitStack
from hashlib import sha256
from pathlib import Path
import struct
import wave

import numpy as np

from .plan import check, digest, jobs, RenderError


SILENCE = 10 ** (-90/20)


def _read(stream, frames):
    block = stream.readframes(frames)
    check(len(block) == frames*6,"incomplete_output")
    raw = np.frombuffer(block,np.uint8).reshape(-1,3).astype(np.int32)
    samples = (raw[:,0] | raw[:,1]<<8 | raw[:,2]<<16)
    signed = ((samples ^ (1<<23)) - (1<<23)).reshape(-1,2)
    check(np.abs(signed).max() < 8388607,"clipped_output")
    return block, signed/8388608.


def _open(stack, path, total):
    check(not path.is_symlink() and path.is_file(),"missing_render")
    file = stack.enter_context(path.open("rb"))
    header = file.read(12)
    check(len(header)==12 and header[:4]==b"RIFF" and header[8:]==b"WAVE"
          and struct.unpack_from("<I",header,4)[0]+8 == path.stat().st_size,"invalid_file")
    file.seek(0)
    stream = stack.enter_context(wave.open(file,"rb"))
    check(stream.getparams()[:4]==(2,3,44100,total) and stream.getcomptype()=="NONE","wrong_format")
    return stream


def _state(directory):
    check(directory.is_dir() and not directory.is_symlink(), "invalid_folder")
    result = {}
    for path in directory.iterdir():
        stat = path.lstat()
        check(path.is_file() and not path.is_symlink() and stat.st_nlink == 1,"invalid_file")
        result[path.name] = (stat.st_dev,stat.st_ino,stat.st_size,stat.st_ctime_ns)
    return result


def measure(directory,plan,*,expected=None):
    directory = Path(directory)
    matrix = jobs(plan)
    total = plan["bars"][-1]
    before = _state(directory)
    check(set(before) == {name+".wav" for name in matrix}, "changed_inventory")
    peaks = dict.fromkeys(matrix,0.)
    hashes = {name:sha256() for name in matrix}
    effects = {part:[[0.,0.] for _ in row["spans"]] for part,row in plan["parts"].items()}
    try:
        with ExitStack() as stack:
            streams = {name:_open(stack,directory/(name+".wav"),total) for name in matrix}
            for offset in range(0,total,16384):
                count = min(total-offset,16384)
                blocks = {}
                for name,stream in streams.items():
                    raw,data = _read(stream,count)
                    hashes[name].update(raw)
                    peaks[name] = max(peaks[name],float(np.max(np.abs(data))))
                    padding = max(0,total-plan["padding"]-offset)
                    if padding < count:
                        check(np.abs(data[padding:]).max() < SILENCE,"unexpected_tail")
                    blocks[name] = data
                for key,row in plan["parts"].items():
                    for i,(a,b) in enumerate(row["spans"]):
                        lo,hi = max(0,a-offset),min(count,b-offset)
                        if lo >= hi:
                            continue
                        isolated = blocks[key][lo:hi]
                        residual = blocks["mix"][lo:hi]-blocks["remove-"+key][lo:hi]
                        for j,samples in enumerate((isolated,residual)):
                            effects[key][i][j] = max(effects[key][i][j],float(np.abs(samples).max()))
    except (OSError, EOFError, wave.Error):
        raise RenderError("invalid_file") from None
    check(_state(directory)==before,"changed_inventory")
    check(max(peaks["muted"],peaks["no_notes"]) < SILENCE,"hidden_audio")
    check(all(min(pair)>SILENCE for spans in effects.values() for pair in spans),"missing_contribution")
    files = {name:dict(rate=44100,channels=2,frames=total,encoding="PCM24",peak=peaks[name],
                       pcm=hashes[name].hexdigest(),score=spec["score"],voices=spec["voices"],
                       stage=spec["stage"],bars=plan["bars"]) for name,spec in matrix.items()}
    result = dict(plan=digest(plan),files=files,effects=effects)
    seal = digest(result)
    check(expected is None or expected==seal,"render_changed")
    return dict(result,digest=seal)


def compare_runs(first,second,*,deterministic):
    for row in (first,second):
        check(row["digest"]==digest({k:v for k,v in row.items() if k!="digest"}),"render_changed")
    check(first["plan"]==second["plan"] and set(first["files"])==set(second["files"]),"revision_changed")
    changed = [k for k,r in first["files"].items() if r["pcm"] != second["files"][k]["pcm"]]
    check(not deterministic or not changed, "nondeterministic_output")
    return dict(identical=not changed, changed=changed,
                peak_delta={k:abs(r["peak"]-second["files"][k]["peak"]) for k,r in first["files"].items()})
