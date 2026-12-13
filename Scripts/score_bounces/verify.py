"""Check decoded audio, contribution intervals and repeatability on one clock."""
from contextlib import ExitStack
from copy import deepcopy
import math
from pathlib import Path

import numpy as np

from .pcm import Reader, directory_id, inventory
from .plan import check, digest, jobs, RenderError


SILENCE = 10 ** (-90 / 20)
LSB = 2 ** -23


def _scale(plan):
    # A solo taken before the master must be compared at the declared gain.
    try:
        gain = 10.0 ** (plan["gain_db"] / 20.0) if plan["stage"] == "pre_master" else 1.0
    except OverflowError:
        raise RenderError("invalid_gain") from None
    check(math.isfinite(gain) and gain > 0, "invalid_gain")
    return gain


class Contributions:
    def __init__(self, plan):
        self.gain = _scale(plan)
        self.parts = plan["parts"]
        self.law = plan.get("mix_law", "sum")
        self.peak = {p: [[0., 0.] for _ in d["spans"]] for p, d in self.parts.items()}
        self.sum_error = 0.0
        self.residual = dict.fromkeys(self.parts, 0.0)

    def add(self, blocks, offset):
        mix = blocks["mix"]
        total = np.zeros_like(mix)
        for part, row in self.parts.items():
            isolated = blocks[part]
            contribution = mix - blocks["remove-" + part]
            total += isolated
            delta = float(np.max(np.abs(contribution - isolated * self.gain)))
            self.residual[part] = max(delta, self.residual[part])
            for i, (start, end) in enumerate(row["spans"]):
                lo, hi = max(0, start - offset), min(len(mix), end - offset)
                if lo >= hi:
                    continue
                pair = self.peak[part][i]
                for channel, samples in enumerate((isolated, contribution)):
                    pair[channel] = max(pair[channel], float(np.max(np.abs(samples[lo:hi]))))
        self.sum_error = max(self.sum_error, float(np.max(np.abs(mix - total * self.gain))))

    def finish(self):
        check(all(min(pair) > SILENCE for spans in self.peak.values() for pair in spans),
              "missing_contribution")
        # One integer step for each independently quantized file. No delay,
        # cross-correlation or gain fit is performed on any output.
        if self.law == "sum":
            check(self.sum_error <= (1 + len(self.parts) * self.gain) * LSB
                  and max(self.residual.values()) <= (2 + self.gain) * LSB, "nonadditive_output")
        return dict(law=self.law, gain=self.gain, sum_peak=self.sum_error,
                    removal_peak=self.residual, residual_checked=self.law == "sum",
                    residual_skipped_reason=None if self.law == "sum" else
                    "Shared processing can change the mix when a part is removed.")


def _read_all(directory, plan, matrix, before):
    frames = plan["bars"][-1]
    end = frames - plan["padding"]
    tests = Contributions(plan)
    with ExitStack() as stack:
        streams = {name: Reader(stack, directory / (name + ".wav"), before[name + ".wav"], frames)
                   for name in matrix}
        for offset in range(0, frames, 16384):
            count = min(frames - offset, 16384)
            blocks = {name: stream.read(count) for name, stream in streams.items()}
            if offset + count > end:
                for block in blocks.values():
                    check(np.max(np.abs(block[max(0, end - offset):])) < SILENCE, "unexpected_tail")
            tests.add(blocks, offset)
        files = {}
        for name, spec in matrix.items():
            audio = streams[name].finish(frames)
            files[name] = dict(audio, score=spec["score"], voices=spec["voices"],
                               gain_db=spec["gain_db"], controls=spec["controls"],
                               stage=spec["stage"], bars=list(plan["bars"]))
    check(max(files["muted"]["peak"], files["no_notes"]["peak"]) < SILENCE, "hidden_audio")
    return files, tests.peak, tests.finish()


def measure(directory, plan, *, expected=None, captured=None):
    """Bind a whole immutable file set, or fail without issuing a partial report."""
    directory = Path(directory)
    frozen = deepcopy(plan)
    matrix = jobs(frozen)
    identity = directory_id(directory)
    before = inventory(directory)
    check(captured is None or before == captured, "changed_inventory")
    check(set(before) == {name + ".wav" for name in matrix}, "changed_inventory")
    try:
        files, effects, acoustic = _read_all(directory, frozen, matrix, before)
    except (OSError, EOFError):
        raise RenderError("invalid_file") from None
    check(directory_id(directory) == identity and inventory(directory) == before, "changed_inventory")
    check(digest(plan) == digest(frozen), "changed_plan")
    result = dict(plan=digest(frozen), files=files, effects=effects, acoustic=acoustic,
                  folder=digest(identity), capture=digest(before), revision=frozen["revision"],
                  source=frozen["source"], project=frozen["project"], inputs=frozen["inputs"])
    seal = digest(result)
    check(expected is None or expected == seal, "render_changed")
    return dict(result, digest=seal)


def _distance(first, second, keys, directories):
    check(len(directories) == 2, "invalid_folders")
    roots = tuple(map(Path, directories))
    stamps = []
    for path, report in zip(roots, (first, second)):
        state = inventory(path)
        check(digest(directory_id(path)) == report["folder"] and digest(state) == report["capture"],
              "render_changed")
        stamps.append(state)
    distances = {}
    for key in keys:
        name = key + ".wav"
        size = first["files"][key]["frames"]
        with ExitStack() as stack:
            left, right = readers = [Reader(stack, root / name, state[name], size)
                                     for root, state in zip(roots, stamps)]
            peak = energy = 0.0
            for offset in range(0, size, 16384):
                block = min(size - offset, 16384)
                diff = left.read(block) - right.read(block)
                peak = max(peak, float(np.max(np.abs(diff))))
                energy += float(np.sum(diff * diff))
            for report, reader in zip((first, second), readers):
                info = reader.finish(size)
                check(all(report["files"][key][k] == v for k, v in info.items()), "render_changed")
        # Unbiased per-sample variance of two repetitions is (x-y)^2 / 2.
        distances[key] = dict(peak=peak, rms=math.sqrt(energy / (2 * size)),
                              mean_variance=energy / (4 * size))
    for path, state in zip(roots, stamps):
        check(inventory(path) == state, "render_changed")
    return distances


def compare_runs(first, second, *, deterministic, directories=None):
    check(type(deterministic) is bool, "missing_repeat_mode")
    for row in (first, second):
        check(isinstance(row, dict) and "digest" in row
              and row["digest"] == digest({k: v for k, v in row.items() if k != "digest"}),
              "render_changed")
    check(first["plan"] == second["plan"] and set(first["files"]) == set(second["files"]),
          "revision_changed")
    check(first["capture"] != second["capture"] and first["folder"] != second["folder"],
          "repeated_capture")
    a, b = first["files"], second["files"]
    changed = [k for k in a if a[k]["pcm"] != b[k]["pcm"]]
    check(not deterministic or not changed, "nondeterministic_output")
    if changed:
        check(directories is not None, "missing_repeat_audio")
    deviations = _distance(first, second, changed, directories) if directories is not None else {}
    return dict(identical=not changed, changed=changed, deviations=deviations,
                peak_delta={k: abs(a[k]["peak"] - b[k]["peak"]) for k in a})
