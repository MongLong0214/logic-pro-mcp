"""A7 conformance: bring each draft line into the human MIDI bands of norms.json before Logic.

A line that passes check_midi is returned unchanged (identity). A failing line is edited only for the metrics that
fail and only as far as the band needs, in this order, re-checking after each step:
  velocity   vel_min below p1: raise to p1; vel_range above p99: keep the velocity window that holds the most notes
             and clip the rest into it; vel_distinct above p99: merge the closest pair of values (the rarer one
             moves) until the count fits.
  polyphony  max_poly / p95_poly / frac_poly6 above p99: cap simultaneous notes at the largest K that passes,
             keeping the loudest; a held quieter note ends where the new note starts, and a note is deleted only
             when its own onset exceeds the cap (a chord wider than K). This is the only step that deletes notes.
  onsets     modal_ioi_share below p1 (onset jitter no human DAW part shows): snap onsets to the finest grid in
             1/128, 1/64, 1/32, 1/16 note that passes, durations kept. Producers place notes against the DAW
             grid, so the finest passing grid is the smallest quantisation that makes the part look edited.
  durations  modal_pattern_share below p1: snap note lengths on the same grid ladder.
  duplicates dup_onsets (hard rule): same pitch and tick merged into one note (louder velocity, longer end).
Families come from the part role (same map as the note-fit stage). Every edit is counted per line.
"""
from collections import Counter
from dataclasses import replace
import importlib.util
import json
from pathlib import Path
import tempfile

from .beat import PPQ
from .midi import smf

NORMS = Path(__file__).resolve().parents[1] / "song_rebuild" / "norms"
FAMILY = dict(bass="bass", drums="drums", percussion="drums", guitar="guitar", keyboard="keys", synth="synth",
              woodwinds="lead", strings="strings", brass="lead", effects="synth", fx="synth")
POLY = ("max_poly", "p95_poly", "frac_poly6")
GRIDS = tuple(PPQ * 4 // d for d in (128, 64, 32, 16))
_cache = {}


def _check():
    if not _cache:
        spec = importlib.util.spec_from_file_location("check_midi", NORMS / "check_midi.py")
        module = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(module)
        _cache.update(module=module, norms=json.loads((NORMS / "norms.json").read_text()))
    return _cache["module"], _cache["norms"]


def check(score, line):
    """(family, metrics, fails) for one line exactly as check_midi sees its Draft MIDI file."""
    cm, norms = _check()
    fam = FAMILY.get(line.role, "synth")
    with tempfile.TemporaryDirectory() as d:
        path = Path(d) / "line.mid"
        path.write_bytes(smf(replace(score, lines=(replace(line, rows=tuple(sorted(line.rows))),))))
        parts = [p for p in cm.parse(str(path)) if p["notes"]]
    if not parts:
        return fam, {}, []
    fam, m, fails, _ = cm.check_part(parts[0], fam, norms)
    return fam, m, fails


def _band(fam, name):
    return _check()[1]["families"][fam]["bands"][name]


def _failing(fails, names):
    return any(f.split("=")[0] in names for f in fails)


def _velocity(rows, fam, fails, count):
    rows = list(rows)
    if _failing(fails, ("vel_min",)):
        lo = int(-(-_band(fam, "vel_min")["p1"] // 1))
        for i, (a, b, k, v) in enumerate(rows):
            if v < lo:
                rows[i] = (a, b, k, lo)
                count["velocity_clipped"] += 1
    if _failing(fails, ("vel_range",)):
        span = int(_band(fam, "vel_range")["p99"])
        vels = [v for *_, v in rows]
        lo = max(range(min(vels), max(vels) - span + 1), key=lambda x: sum(x <= v <= x + span for v in vels))
        for i, (a, b, k, v) in enumerate(rows):
            w = min(max(v, lo), lo + span)
            if w != v:
                rows[i] = (a, b, k, w)
                count["velocity_clipped"] += 1
    if _failing(fails, ("vel_distinct",)):
        limit = max(1, int(_band(fam, "vel_distinct")["p99"]))
        while True:
            seen = Counter(v for *_, v in rows)
            if len(seen) <= limit:
                break
            values = sorted(seen)
            x, y = min(zip(values, values[1:]), key=lambda p: (p[1] - p[0], seen[p[0]] + seen[p[1]]))
            src, dst = (x, y) if seen[x] < seen[y] else (y, x)
            for i, (a, b, k, v) in enumerate(rows):
                if v == src:
                    rows[i] = (a, b, k, dst)
                    count["velocity_merged"] += 1
    return rows


def cap(rows, limit, count):
    """Keep at most `limit` sounding notes, keeping the loudest."""
    notes = [list(r) for r in sorted(rows, key=lambda r: (r[0], -r[3], r[2]))]
    active, out = [], []
    for n in notes:
        active = [x for x in active if x[1] > n[0]]
        if len(active) >= limit:
            victim = min(active + [n], key=lambda x: (x[3], -x[0]))
            if victim is n or victim[0] >= n[0]:
                victim[1] = victim[0]  # its own onset exceeds the cap
            else:
                victim[1] = n[0]
                count["shortened"] += 1
            active = [x for x in active if x is not victim]
        if n[1] > n[0]:
            active.append(n)
    for x in notes:
        if x[1] > x[0]:
            out.append(tuple(x))
        else:
            count["deleted"] += 1
    return out


def _clean(rows, count):
    """Merge same-pitch same-tick duplicates and end a held note where the same pitch restarts."""
    by = {}
    for a, b, k, v in sorted(rows):
        if (a, k) in by:
            p = by[a, k]
            by[a, k] = (a, max(b, p[1]), k, max(v, p[3]))
            count["merged"] += 1
        else:
            by[a, k] = (a, b, k, v)
    out, last = [], {}
    for r in sorted(by.values()):
        a, b, k, v = r
        if k in last and out[last[k]][1] > a:
            p = out[last[k]]
            out[last[k]] = (p[0], a, k, p[3])
        last[k] = len(out)
        out.append(r)
    return out


def _snap(rows, grid, onsets, count):
    out = []
    for a, b, k, v in rows:
        if onsets:
            na = round(a / grid) * grid
            nb = na + (b - a)
            if na != a:
                count["moved"] += 1
        else:
            na = a
            nb = a + max(grid, round((b - a) / grid) * grid)
            if nb != b:
                count["resized"] += 1
        out.append((na, nb, k, v))
    return out


def line(score, item):
    """Return (line, record). The line is the same object when it already passes."""
    fam, _, before = check(score, item)
    record = dict(name=item.name, role=item.role, family=fam, before=before, after=before, edits={})
    if not before or item.muted:
        return item, record
    count = Counter()
    rows = list(item.rows)

    def fails(r):
        return check(score, replace(item, rows=tuple(sorted(r))))[2]

    now = before
    if _failing(now, ("dup_onsets",)):
        rows = _clean(rows, count)
        now = fails(rows)
    if _failing(now, ("vel_min", "vel_range", "vel_distinct")):
        rows = _velocity(rows, fam, now, count)
        now = fails(rows)
    if _failing(now, POLY):
        top = max(1, int(_band(fam, "max_poly")["p99"]))
        for k in range(top, 0, -1):
            c = Counter()
            trial = cap(rows, k, c)
            if not _failing(fails(trial), POLY):
                break
        rows = trial
        count.update(c)
        now = fails(rows)
    for metric, onsets in (("modal_ioi_share", True), ("modal_pattern_share", False)):
        if not any(f.startswith(metric + "=") and float(f.split("=")[1].split()[0]) < _band(fam, metric)["p1"]
                   for f in now):
            continue
        for grid in GRIDS:
            c = Counter()
            trial = _clean(_snap(rows, grid, onsets, c), c)
            if not any(f.startswith(metric + "=") for f in fails(trial)):
                break
        rows = trial
        count.update(c)
        now = fails(rows)
    record.update(after=now, edits=dict(count))
    return replace(item, rows=tuple(sorted(rows))), record


def conform(score):
    """Return (score, report). Identity on every line that already passes A7."""
    lines, report = [], []
    for item in score.lines:
        new, record = line(score, item)
        lines.append(new)
        report.append(record)
    if all(a is b for a, b in zip(lines, score.lines)):
        return score, report
    return replace(score, lines=tuple(lines)), report
