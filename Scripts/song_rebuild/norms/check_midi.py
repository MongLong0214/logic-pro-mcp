#!/usr/bin/env python3
"""check_midi.py - does a MIDI file look like MIDI a human producer makes in a DAW?

Usage
  python -I check_midi.py FILE_OR_DIR... [--map SUBSTR=family ...] [--family F] [--json]
  python -I check_midi.py --build-norms DATA_DIR --out norms.json   (re-measure the bands)

Families: drums bass guitar keys synth strings lead (aliases: percussion->drums,
woodwind->lead, fx->synth, vocal->lead, auto = by channel 10 / GM program per part).
Without --map/--family the family is guessed from the file name (Korean or English words).

Every per-track metric is compared with the human band [p1, p99] measured per family
on human-made MIDI (norms.json next to this file). Hard spec rules override bands.

THRESHOLDS
Hard rules (spec / fixed criteria)
| rule                          | threshold                      | source |
|-------------------------------|--------------------------------|--------|
| drum notes in GM key map      | 100% of drum notes in 35..81   | GM1 percussion map (ch10, 47 keys 35..81); 27..34/82..87 are Roland GS extras |
| controllers allowed           | CC1,7,10,11,64 + pitch bend    | editable-MIDI rule: only these controllers; CC numbers per MIDI 1.0 controller table |
| bank/sample select (CC0/32)   | <= 2 events per part (1 bank set) | MIDI 1.0 CC table: CC0/32 = bank select MSB/LSB, sent before a program change |
| zero-length notes             | 0                              | note = note-on/note-off pair; 0 ticks = no sound (A.3) |
| velocity-1 or lower notes     | 0                              | A.3 no silent notes (vel 0 = note-off by MIDI 1.0 convention) |
| stacked identical onsets      | 0 same pitch+channel+tick dups | A.1 one note = one played note |
Measured bands (per family, per track; values in norms.json, p1..p99)
  max_poly, p95_poly, frac_poly6     polyphony (time-weighted over sounding time)
  short30_share, long4s_share        notes < 30 ms, notes > 4 s
  notes_per_bar                      notes / bars spanned
  vel_min, vel_range, vel_distinct   velocity floor, range, variety
  same_pitch_overlap_share           note-on while same pitch still held
  dup_onset_share                    same pitch, same onset tick
  out_of_range_share                 notes outside the family's physical playable range (physical_ranges.json)
  cc_per_bar.<n>, pb_per_bar         controller and pitch-bend density
  modal_pattern_share                share of notes with the single most common (dur,vel)
  modal_ioi_share                    share of inter-onset gaps equal to the most common gap
Sources of the bands: Groove MIDI Dataset (Gillick et al. 2019, CC BY 4.0), POP909
(Wang et al. 2020, MIT), MAESTRO v3 (Hawthorne et al. 2019, CC BY-NC-SA 4.0),
Lakh MIDI clean_midi random sample (Raffel 2016, CC BY 4.0). Exact numbers: NORMS.md.
"""
import json
import os
import random
import sys
from collections import Counter, defaultdict

import mido

HERE = os.path.dirname(os.path.abspath(__file__))
FAMILIES = ["drums", "bass", "guitar", "keys", "synth", "strings", "lead"]
PHYSICAL = os.path.join(HERE, "physical_ranges.json")


def playable_range(fam):
    """(low, high) MIDI notes a family's instruments can physically play: union of its instruments, widen-only
    against the measured norms.json band. Every reader of a family pitch range uses this."""
    with open(PHYSICAL) as fh:
        r = json.load(fh)[fam]
    return r["low"], r["high"]


ALIASES = {"percussion": "drums", "woodwind": "lead", "fx": "synth", "vocal": "lead", "piano": "keys"}
ALLOWED_CC = {1, 7, 10, 11, 64}
NAME_HINTS = [("드럼", "drums"), ("퍼커션", "drums"), ("베이스", "bass"), ("기타", "guitar"),
              ("키보드", "keys"), ("신스", "synth"), ("스트링", "strings"), ("보컬", "lead"),
              ("코러스", "lead"), ("목관", "lead"), ("효과음", "synth"),
              ("drum", "drums"), ("perc", "drums"), ("bass", "bass"), ("guitar", "guitar"),
              ("key", "keys"), ("piano", "keys"), ("synth", "synth"), ("pad", "synth"),
              ("string", "strings"), ("vocal", "lead"), ("melody", "lead"), ("lead", "lead"),
              ("wood", "lead"), ("fx", "synth")]
PCTS = [1, 5, 50, 95, 99]
MIN_NOTES = 8  # norms only include parts with >= 8 notes; smaller parts get hard rules only


def program_family(prog, ch):
    if ch == 9:
        return "drums"
    if prog < 24:
        return "keys"
    if prog < 32:
        return "guitar"
    if prog < 40:
        return "bass"
    if prog < 56:
        return "strings"
    if prog < 88:
        return "lead"
    if prog < 104:
        return "synth"
    return None


def pct(vals, p):
    if not vals:
        return None
    s = sorted(vals)
    k = (len(s) - 1) * p / 100.0
    i = int(k)
    j = min(i + 1, len(s) - 1)
    return s[i] + (s[j] - s[i]) * (k - i)


def parse(path):
    """Return list of parts: dict(name, ch, program, notes[(s_tick,e_tick,s_sec,e_sec,pitch,vel)], ccs, pb, flags)."""
    mf = mido.MidiFile(path, clip=True)
    tpb = mf.ticks_per_beat
    tempos, ts = [], None
    for tr in mf.tracks:
        t = 0
        for m in tr:
            t += m.time
            if m.type == "set_tempo":
                tempos.append((t, m.tempo))
            elif m.type == "time_signature" and ts is None:
                ts = (m.numerator, m.denominator)
    tempos.sort()
    if not tempos or tempos[0][0] != 0:
        tempos.insert(0, (0, 500000))
    segs, sec = [], 0.0
    for i, (t, tp) in enumerate(tempos):
        if i:
            pt, ptp = segs[-1][0], segs[-1][2]
            sec += (t - pt) * ptp / 1e6 / tpb
        segs.append((t, sec, tp))
    starts = [s[0] for s in segs]

    import bisect

    def t2s(t):
        i = bisect.bisect_right(starts, t) - 1
        st, ss, tp = segs[i]
        return ss + (t - st) * tp / 1e6 / tpb

    num, den = ts or (4, 4)
    tick_per_bar = tpb * 4 * num / den
    parts = {}
    for ti, tr in enumerate(mf.tracks):
        t = 0
        name = ""
        held = defaultdict(list)
        prog = {}
        for m in tr:
            t += m.time
            if m.type == "track_name":
                name = m.name
            if not hasattr(m, "channel"):
                continue
            key = (ti, m.channel)
            p = parts.setdefault(key, {"name": name, "ch": m.channel, "program": 0, "notes": [],
                                       "ccs": Counter(), "pb": 0, "overlap": 0, "dangling": 0})
            if name and not p["name"]:
                p["name"] = name
            if m.type == "program_change":
                p["program"] = m.program
            elif m.type == "note_on" and m.velocity > 0:
                if held[(m.channel, m.note)]:
                    p["overlap"] += 1
                held[(m.channel, m.note)].append((t, m.velocity))
            elif m.type in ("note_off", "note_on"):
                h = held[(m.channel, m.note)]
                if h:
                    st, v = h.pop(0)
                    p["notes"].append((st, t, m.note, v))
            elif m.type == "control_change":
                p["ccs"][m.control] += 1
            elif m.type == "pitchwheel":
                p["pb"] += 1
        for (ch, n), h in held.items():
            for st, v in h:
                parts[(ti, ch)]["dangling"] += 1
                parts[(ti, ch)]["notes"].append((st, t, n, v))
    out = []
    for key, p in parts.items():
        if not p["notes"] and not p["ccs"]:
            continue
        p["notes"] = [(s, e, t2s(s), t2s(e), n, v) for s, e, n, v in sorted(p["notes"])]
        p["tick_per_bar"] = tick_per_bar
        p["file"] = path
        out.append(p)
    return out


def metrics(p, family, prange=None):
    notes = p["notes"]
    n = len(notes)
    r = {"n_notes": n}
    if n == 0:
        return r
    ev = []
    for s, e, ss, es, _, _ in notes:
        if es > ss:
            ev.append((ss, 1))
            ev.append((es, -1))
    ev.sort(key=lambda x: (x[0], x[1]))
    hist = Counter()
    cur, last, mx = 0, None, 0
    for t, d in ev:
        if last is not None and cur > 0 and t > last:
            hist[cur] += t - last
        cur += d
        mx = max(mx, cur)
        last = t
    tot = sum(hist.values())
    r["max_poly"] = mx
    if tot > 0:
        acc, p95 = 0, 0
        for k in sorted(hist):
            acc += hist[k]
            if acc >= 0.95 * tot:
                p95 = k
                break
        r["p95_poly"] = p95
        r["frac_poly6"] = sum(v for k, v in hist.items() if k >= 6) / tot
    durs = [es - ss for _, _, ss, es, _, _ in notes]
    r["short30_share"] = sum(d < 0.030 for d in durs) / n
    r["long4s_share"] = sum(d > 4.0 for d in durs) / n
    r["zero_len"] = sum(e <= s for s, e, *_ in notes)
    span_ticks = max(e for _, e, *_ in notes) - notes[0][0]
    bars = max(1.0, span_ticks / p["tick_per_bar"])
    r["bars"] = bars
    r["notes_per_bar"] = n / bars
    vels = [v for *_, v in notes]
    r["vel_min"] = min(vels)
    r["vel_range"] = max(vels) - min(vels)
    r["vel_distinct"] = len(set(vels))
    r["low_vel_notes"] = sum(v <= 1 for v in vels)
    r["same_pitch_overlap_share"] = p["overlap"] / n
    on = Counter((s, pi) for s, _, _, _, pi, _ in notes)
    dups = sum(c - 1 for c in on.values())
    r["dup_onsets"] = dups
    r["dup_onset_share"] = dups / n
    if prange:
        lo, hi = prange
        r["out_of_range_share"] = sum(not (lo <= pi <= hi) for *_, pi, _ in notes) / n
    if family == "drums":
        r["drum_out_gm1_share"] = sum(not (35 <= pi <= 81) for *_, pi, _ in notes) / n
        r["drum_out_gm2_share"] = sum(not (27 <= pi <= 87) for *_, pi, _ in notes) / n
    r["cc_types"] = sorted(p["ccs"])
    r["cc_per_bar"] = {str(c): k / bars for c, k in p["ccs"].items()}
    r["pb_per_bar"] = p["pb"] / bars
    r["bank_select_events"] = p["ccs"].get(0, 0) + p["ccs"].get(32, 0)
    r["disallowed_cc_events"] = sum(k for c, k in p["ccs"].items() if c not in ALLOWED_CC)
    pat = Counter((e - s, v) for s, e, _, _, _, v in notes)
    r["modal_pattern_share"] = pat.most_common(1)[0][1] / n
    onsets = sorted(set(s for s, *_ in notes))
    iois = [b - a for a, b in zip(onsets, onsets[1:])]
    r["modal_ioi_share"] = Counter(iois).most_common(1)[0][1] / len(iois) if iois else 0.0
    return r


BAND_METRICS = ["max_poly", "p95_poly", "frac_poly6", "short30_share", "long4s_share",
                "notes_per_bar", "vel_min", "vel_range", "vel_distinct", "same_pitch_overlap_share",
                "dup_onset_share", "out_of_range_share", "pb_per_bar", "modal_pattern_share",
                "modal_ioi_share", "drum_out_gm1_share"]


# ---------------- norms building ----------------
def _corpus(data):
    """(path, family_or_auto, part_filter) list. Lakh sample is random but seeded."""
    items = []
    for root, _, fs in os.walk(os.path.join(data, "groove")):
        items += [(os.path.join(root, f), "drums", "groove") for f in fs if f.endswith(".mid")]
    pop = os.path.join(data, "pop909", "POP909-Dataset-master", "POP909")
    if os.path.isdir(pop):
        for d in sorted(os.listdir(pop)):
            f = os.path.join(pop, d, d + ".mid")
            if os.path.exists(f):
                items.append((f, "pop909", "pop909"))
    ms = []
    for root, _, fs in os.walk(os.path.join(data, "maestro")):
        ms += [os.path.join(root, f) for f in fs if f.endswith((".mid", ".midi"))]
    rnd = random.Random(1749)
    items += [(f, "keys", "maestro") for f in rnd.sample(sorted(ms), min(150, len(ms)))]
    lk = []
    for root, _, fs in os.walk(os.path.join(data, "lakh")):
        lk += [os.path.join(root, f) for f in fs if f.lower().endswith(".mid")]
    items += [(f, "auto", "lakh") for f in rnd.sample(sorted(lk), min(1200, len(lk)))]
    return items


def _measure(item):
    path, fam, src = item
    try:
        parts = parse(path)
    except Exception:
        return []
    out = []
    for p in parts:
        if len(p["notes"]) < MIN_NOTES:
            continue
        if fam == "pop909":
            nm = p["name"].upper()
            f = "keys" if "PIANO" in nm else "lead"
        elif fam == "auto":
            f = program_family(p["program"], p["ch"])
        else:
            f = fam
        if f is None:
            continue
        out.append((f, src, p))
    return out


def build_norms(data, out_path):
    from multiprocessing import Pool
    items = _corpus(data)
    with Pool(4) as pool:
        res = pool.map(_measure, items, chunksize=8)
    parts = [x for r in res for x in r]
    pitches = defaultdict(list)
    for f, _, p in parts:
        pitches[f] += [n[4] for n in p["notes"]]
    prange = {f: (pct(v, 0.5), pct(v, 99.5)) for f, v in pitches.items()}
    vals = defaultdict(lambda: defaultdict(list))
    srcs = defaultdict(Counter)
    cc_use = defaultdict(Counter)
    for f, src, p in parts:
        m = metrics(p, f, prange[f])
        srcs[f][src] += 1
        for k in BAND_METRICS:
            if k in m:
                vals[f][k].append(m[k])
        for c in m["cc_types"]:
            cc_use[f][c] += 1
        for c in ALLOWED_CC | {0, 32}:
            vals[f]["cc_per_bar.%d" % c].append(m["cc_per_bar"].get(str(c), 0.0))
    norms = {"pitch_range": prange, "families": {}}
    for f in vals:
        n = sum(srcs[f].values())
        norms["families"][f] = {
            "n_tracks": n, "sources": dict(srcs[f]),
            "cc_track_share": {str(c): k / n for c, k in cc_use[f].most_common(12)},
            "bands": {k: {"p%d" % q: pct(v, q) for q in PCTS} for k, v in vals[f].items()},
        }
    with open(out_path, "w") as fh:
        json.dump(norms, fh, indent=1)
    print("wrote", out_path, {f: norms["families"][f]["n_tracks"] for f in norms["families"]})


# ---------------- checking ----------------
def guess_family(path, maps):
    base = os.path.basename(path).lower()
    for sub, fam in maps:
        if sub.lower() in base:
            return fam
    for sub, fam in NAME_HINTS:
        if sub in base:
            return fam
    return "auto"


def check_part(p, fam, norms):
    if p["ch"] == 9:
        fam = "drums"  # GM1: channel 10 is the percussion channel
    elif fam == "auto":
        fam = guess_family(p["name"], []) if p["name"] else "auto"
        if fam == "auto":
            fam = program_family(p["program"], p["ch"]) or "synth"
    fam = ALIASES.get(fam, fam)
    fn = norms["families"][fam]
    m = metrics(p, fam, playable_range(fam))
    fails = []
    if m["n_notes"] == 0:
        fails.append("no_notes")
    hard = [("zero_len", m.get("zero_len", 0), 0), ("low_vel_notes", m.get("low_vel_notes", 0), 0),
            ("dup_onsets", m.get("dup_onsets", 0), 0),
            ("disallowed_cc_events", m.get("disallowed_cc_events", 0), 0),
            ("bank_select_events", m.get("bank_select_events", 0), 2)]
    if fam == "drums":
        hard.append(("drum_notes_outside_gm1", round(m.get("drum_out_gm1_share", 0) * m["n_notes"]), 0))
    for k, v, lim in hard:
        if v > lim:
            fails.append("%s=%s (hard max %s)" % (k, v, lim))
    for k in BAND_METRICS + ["cc_per_bar.%d" % c for c in ALLOWED_CC]:
        if k.startswith("cc_per_bar."):
            v = m.get("cc_per_bar", {}).get(k.split(".")[1], 0.0)
        else:
            v = m.get(k)
        b = fn["bands"].get(k)
        if v is None or not b or k == "drum_out_gm1_share" or m["n_notes"] < MIN_NOTES:
            continue
        if not (b["p1"] - 1e-9 <= v <= b["p99"] + 1e-9):
            fails.append("%s=%.3g (human %s p1..p99 %.3g..%.3g)" % (k, v, fam, b["p1"], b["p99"]))
    sig = []
    if m["n_notes"] < MIN_NOTES:
        return fam, m, fails, ["fewer than %d notes: bands not applied" % MIN_NOTES] if not fails else []
    if m.get("bank_select_events", 0) > 2:
        sig.append("bank/sample-select burst")
    if m.get("disallowed_cc_events", 0) > 0:
        sig.append("non-standard CCs %s" % [c for c in m["cc_types"] if c not in ALLOWED_CC])
    if m.get("out_of_range_share", 0) > fn["bands"]["out_of_range_share"]["p99"]:
        sig.append("notes outside playable range")
    if m.get("zero_len", 0) or m.get("short30_share", 0) > fn["bands"]["short30_share"]["p99"]:
        sig.append("zero-length/ultra-short note flood")
    if m.get("dup_onsets", 0) or m.get("same_pitch_overlap_share", 0) > fn["bands"]["same_pitch_overlap_share"]["p99"]:
        sig.append("stacked identical onsets/overlaps")
    if m.get("modal_pattern_share", 0) > fn["bands"]["modal_pattern_share"]["p99"] or \
            m.get("modal_ioi_share", 0) > fn["bands"]["modal_ioi_share"]["p99"]:
        sig.append("regular non-musical pattern")
    return fam, m, fails, sig


def main(argv):
    if "--build-norms" in argv:
        i = argv.index("--build-norms")
        out = argv[argv.index("--out") + 1] if "--out" in argv else os.path.join(HERE, "norms.json")
        build_norms(argv[i + 1], out)
        return 0
    maps, files, fam_all, as_json = [], [], None, "--json" in argv
    it = iter(a for a in argv if a != "--json")
    for a in it:
        if a == "--map":
            s, f = next(it).split("=", 1)
            maps.append((s, f))
        elif a == "--family":
            fam_all = next(it)
        elif os.path.isdir(a):
            files += sorted(os.path.join(a, f) for f in os.listdir(a) if f.lower().endswith((".mid", ".midi")))
        else:
            files.append(a)
    with open(os.path.join(HERE, "norms.json")) as fh:
        norms = json.load(fh)
    results, bad = [], 0
    for f in files:
        fam = fam_all or guess_family(f, maps)
        for p in parse(f):
            pf, m, fails, sig = check_part(p, fam, norms)
            ok = not fails
            bad += not ok
            results.append({"file": os.path.basename(f), "part": p["name"] or "ch%d" % (p["ch"] + 1),
                            "family": pf, "pass": ok, "fails": fails, "trigger_signatures": sig,
                            "n_notes": m["n_notes"]})
            if not as_json:
                print("%s %s [%s | %s] notes=%d" % ("PASS" if ok else "FAIL", os.path.basename(f),
                                                    results[-1]["part"], pf, m["n_notes"]))
                for x in fails:
                    print("    -", x)
                if sig:
                    print("    ! trigger signatures:", "; ".join(sig))
    if as_json:
        print(json.dumps(results, ensure_ascii=False, indent=1))
    return 1 if bad else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
