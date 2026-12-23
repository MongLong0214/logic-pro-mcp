"""#1752 preregistered test. Run as a module with dev or judge.

Each kind separately replaces a seeded tenth (rounded) of the eligible
notes per part. Compare strictly against every untouched note in that part
and seed. Pool counts, never award ties. Test supplied evidence alone,
without giving the detector corrected rows or drop decisions.
"""
from collections import Counter, defaultdict
from dataclasses import replace
import random
import sys

from scipy.signal import resample_poly

from . import score_rebuild_metre_song as song
from .score_rebuild import confidence
from .score_rebuild.notes import Note

DEV = ("late", "gap", "semitone", "octave")
NEW = ("early", "fifth", "chord", "piece")


def faults(kind, role, notes, seed):
    rng = random.Random(f"{seed}:{role}:{kind}")
    strikes = defaultdict(set)
    for n in notes:
        strikes[n.start].add(n.key)
    starts = sorted(strikes)
    gaps = [(a+b)/2 for a, b in zip(starts, starts[1:]) if b-a >= .2]
    choices = {}
    for i, n in enumerate(notes):
        keys = strikes[n.start]
        if kind in ("late", "early", "gap"):
            t = rng.choice(gaps) if kind == "gap" else n.start + (.06 if kind == "late" else -.04)
            if t >= 0:
                choices[i] = replace(n, start=t, stop=t + n.stop-n.start)
        elif kind == "piece" and role == "drums":
            choices[i] = replace(n, key=rng.choice(sorted({36, 38, 42, 49} - keys)))
        elif role != "drums" and kind == "chord" and len(keys) >= 3:
            choices[i] = replace(n, key=rng.choice(sorted(set(range(min(keys), max(keys)+1)) - keys)))
        elif role != "drums" and kind in ("semitone", "octave", "fifth"):
            step = dict(semitone=1, octave=12, fifth=7)[kind]
            options = sorted({n.key-step, n.key+step} - keys)
            if options:
                choices[i] = replace(n, key=rng.choice(options))
    return {i: choices[i] for i in rng.sample(list(choices), round(len(choices)/10))}


def run(seeds, kinds):
    wins, pairs, flags = Counter(), Counter(), Counter()
    clock = song.clock()
    for seed in seeds:
        for role, stem in song.render(song.BARS, seed=seed).items():
            stem = resample_poly(stem, confidence.RATE, 44100, axis=0)
            notes = [Note(clock.seconds(t), clock.seconds(t+d), k, v)
                     for r, t, d, k, v in song.score() if r == role]
            evidence = confidence.Evidence(stem, role)
            def measure(n):
                row = (clock.tick(n.start), clock.tick(min(clock.starts[-1], n.stop)), n.key, n.velocity)
                return evidence.measure(n, row, clock)

            clean = [measure(n) for n in notes]
            for kind in kinds:
                bad = faults(kind, role, notes, seed)
                if not bad:
                    continue
                right = [v for i, v in enumerate(clean) if i not in bad]
                flags["right"] += len(right)
                flags["flagged"] += sum(bool(v["disagrees"]) for v in right)
                for n in bad.values():
                    score = measure(n)["confidence"]
                    wins[kind] += sum(score < v["confidence"] for v in right)
                    pairs[kind] += len(right)
    return {k: (wins[k], pairs[k]) for k in kinds}, (flags["flagged"], flags["right"])


if __name__ == "__main__":
    seeds, kinds = {"dev": (range(1, 4), DEV), "judge": (range(21, 24), DEV + NEW)}[sys.argv[1]]
    results, flags = run(seeds, kinds)
    failed = []
    for k, (n, d) in results.items():
        print(k, n, d, n/d)
        if n/d < (.90 if k in DEV else .80):
            failed.append(k)
    print("disagreements", *flags, flags[0]/flags[1])
    if flags[0]/flags[1] > .05:
        failed.append("disagreements")
    if failed:
        sys.exit("FAILED " + ", ".join(failed))
