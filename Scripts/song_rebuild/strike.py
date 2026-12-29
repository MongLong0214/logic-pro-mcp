"""Evidence for unpitched MIDI and articulation, one original program at a time.

All comparisons are at fixed gain on the stem clock. The two alternatives include
the same neighbours. Only audible differences above the bleed floor get a vote.
"""
from bisect import bisect_left, insort
from collections import Counter, defaultdict
from copy import copy
from dataclasses import replace

import numpy as np

from notefit import sampler as S
from Scripts.score_rebuild.dynamics import layout
from Scripts.score_rebuild.voices import LIMIT

HOP = S.HR // 100
WINDOW = np.hanning(2 * HOP)
BINS = np.searchsorted(np.fft.rfftfreq(1024, 1/S.HR), [0, 120, 300, 750, 1600, 3200, 6400, 10500])


def bands(x):
    """10 ms spacing, linear amplitude. Bound FFT workspace for long songs."""
    frames = np.lib.stride_tricks.sliding_window_view(np.pad(x, HOP), len(WINDOW))[::HOP]
    def block(f):
        p = abs(np.fft.rfft(f * WINDOW, 1024)) ** 2
        return np.sqrt(np.add.reduceat(p[:, :BINS[-1]], BINS[:-1], axis=1)) / HOP
    return np.vstack([block(frames[i:i+512]) for i in range(0, len(frames), 512)])


def compare(target, floor, old, new):
    """Fraction of the observable change explained, and absolute improvement."""
    # Compress above the bleed floor. A louder layer from a different take
    # should not outweigh an entire sustained decay in the quieter bands.
    x, a, b = (np.sqrt(np.maximum(y, floor)) for y in (target, old, new))
    distance = float(abs(a-b).sum())
    better = float((abs(x-a) - abs(x-b)).sum())
    return better / max(distance, 1e-12), better


def proposals(original, proposed, clock, mates):
    """Match unchanged first, then closest onsets on the same piece, one to one.
    An absent proposal never deletes a note. A remote replacement is ambiguous.
    """
    a, b = Counter(original), Counter(proposed)
    left, right = list((a-b).elements()), list((b-a).elements())
    by_key = defaultdict(list)
    for i,p in enumerate(left):
        by_key[p[2]].append((clock.sample(p[0]),i))
    for strikes in by_key.values():
        strikes.sort()
    pairs = []
    radius = int(.15*S.HR)
    for j,q in enumerate(right):
        t = clock.sample(q[0])
        strikes = by_key[mates.get(q[2],q[2])]
        lo = bisect_left(strikes,(t-radius,))
        hi = bisect_left(strikes,(t+radius+1,))
        pairs.extend((abs(t-on),i,j) for on,i in strikes[lo:hi])
    used, matched = set(), set()
    for _, i, j in sorted(pairs):
        if i in used or j in matched:
            continue
        used.add(i)
        matched.add(j)
        yield left[i], right[j]
    ambiguous = {p[2] for i,p in enumerate(left) if i not in used}
    for j, q in enumerate(right):
        if j not in matched and mates.get(q[2],q[2]) not in ambiguous:
            yield None, q


def window(clock, rows, zones, index, start, end):
    """Include earlier ringing strikes and all intervening chokes. Preserve table phase."""
    offset = max(0, start - LIMIT - S.GRID) // S.GRID * S.GRID
    c = copy(clock)
    c.start = [s-offset for s in clock.start]
    seq = rows[bisect_left(rows, (clock.tick_at(offset/S.HR)-2,)):
               bisect_left(rows, (clock.tick_at(end/S.HR)+3,))]
    seq = [q for q in seq if offset <= clock.sample(q[0]) < end]
    return S.render(c, seq, zones, index, end-offset, mono=True)[start-offset:]


# Existing B thresholds, applied independently to each zone in either direction.
MIN_HITS = 3
MARGIN = .25
AGREEMENT = .75


def paired_zone(clock, rows, current, trial, index, hits, stem, others, gain):
    """Partition the whole layer's counterfactual by note-off, not free gaps.

    A repeat may mask a tail, but both renders contain the repeat. Carry the
    union of tails forward, so no sample can vote twice. Zero differences
    remain in the paired sample. Use no evaluation bars or fitted bar gains.
    """
    from scipy.signal import resample_poly
    from stock_distance import level_features, component, power, bands as spectrum, db
    from stock_meter import uncertainty
    from dv11 import FLOOR_DB, MASK_DB

    pairs = []
    events = sorted((clock.sample(b),clock.sample(a)+len(current[index[0,k,v]].wave),
                     (a,b,k,v)) for (a,b,k,v),_ in hits)
    end = 0
    for j,(off,stop,hit) in enumerate(events):
        end = max(end,stop)
        left = off
        right = min(len(stem),end,events[j+1][0] if j+1<len(events) else end)
        before = after = 0.
        audible = 0
        if right > left:
            def down(x):
                return resample_poly(x,1,S.HR//S.SR)
            x = down(stem[left:right])
            mix = x + down(others[left:right])
            floor = np.maximum(FLOOR_DB,db(spectrum(power(mix),40))-MASK_DB)
            def features(y):
                mag,env = level_features(y,())
                return np.maximum(mag,floor),env
            target = features(x)
            def render(bank):
                return gain*window(clock,rows,bank,index,left,right)
            y0,y1 = render(current),render(trial)
            before,after = (component(target,features(down(y))) for y in (y0,y1))
            # The log residual can differ below the bleed floor. Such a
            # difference may contribute to the interval but cannot be a vote.
            f = np.maximum(1e-5,.10*bands(others[left:right]))
            audible = int((abs(bands(y0)-bands(y1))>2*f).any(axis=1).sum())
        pairs.append(dict(hit=hit,frames=audible,start=left,stop=max(left,right),before=before,
                          after=after,margin=before-after))
    ci = uncertainty([p['after'] for p in pairs],[p['before'] for p in pairs])['gap']
    support = sum(p['margin']>0 and p['frames']>=2 for p in pairs)
    return dict(votes=pairs,support=support,interval=ci,
                margin=float(np.mean([p['margin'] for p in pairs])),
                accepted=support>=MIN_HITS and ci[0]>0)


def keep_report(zones, reason=None):
    report = dict(pieces={}, edits=[], zones=[
        dict(root=int(z.root), soft=int(z.soft), hard=int(z.hard), cycle=int(z.cycle),
             original=bool(z.oneshot), decision='keep', hits=0, passes=[])
        for z in zones])
    if reason:
        report['kept'] = reason
    return report


def choose(clock, original, proposed, zones, stem, others, mates=None):
    """Only an evidenced transition replaces a zone. Keep preserves choke too."""
    rows, bank, report = _choose(clock, original, proposed, zones, stem, others, mates)
    # Key summaries are diagnostic only. The actual decisions are per layer.
    for key in {q[2] for q in (*original,*rows)}:
        group = [r for r in report['zones'] if r['root']==key]
        decisions = {r['decision'] for r in group}
        report['pieces'][int(key)] = dict(
            decision=next(iter(decisions)) if len(decisions)==1 else 'mixed',
            hits=sum(r['hits'] for r in group),
            observed=sum(r.get('observed',0) for r in group),
            support=sum(r.get('support',0) for r in group))
    return rows, bank, report


def _choose(clock, original, proposed, zones, stem, others, mates):
    rows = sorted(original)
    index = layout(zones)
    report = keep_report(zones)
    if len(index) != 1 or any(z.loop for z in zones) or any(
            zones[index[0,k,v]].root != k for _,_,k,v in rows):
        report['kept'] = 'unsupported program'
        return tuple(original), zones, report
    by_zone = defaultdict(list)
    next_on = {}
    for hit in reversed(rows):
        a,b,k,v = hit
        i = int(index[0,k,v])
        by_zone[i].append((hit,next_on.get(k,len(stem))))
        next_on[k] = clock.sample(a)
        report['zones'][i]['hits'] += 1
    size = len(stem)
    target = bands(stem)
    floor = np.maximum(1e-5, .10 * bands(others))
    native = S.render(clock, rows, zones, index, size, mono=True)
    reference = bands(native)
    # Calibrate on attacks only. A longer tail must not turn down the attacks.
    # A frame centred before the onset samples only the fading edge
    # of the analysis window. Compare equal spans inside the attack instead.
    ratios = []
    # An isolated strike can calibrate its own layer without changing the
    # level of any neighbour. Bound occupancy by full sample lengths even
    # for currently gated neighbours. Neither hypothesis chooses its gain.
    solo_ratios = defaultdict(list)
    busy_until = 0
    for j,hit in enumerate(rows):
        a,b,k,v = hit
        i = int(index[0,k,v])
        on = clock.sample(a)
        end = on + len(zones[i].wave)
        following = clock.sample(rows[j+1][0]) if j+1 < len(rows) else size
        free = busy_until <= on and end <= following
        busy_until = max(busy_until,end)
        lo = clock.sample(a)//HOP + 2
        hi = min(lo+3,clock.sample(b)//HOP+1,len(target))
        if hi <= lo:
            continue
        level = np.linalg.norm(reference[lo:hi])
        if level > np.linalg.norm(floor[lo:hi]):
            ratio = float(np.linalg.norm(target[lo:hi])/level)
            ratios.append(ratio)
            # Only full windows ending before note-off can calibrate a
            # decay. No tail or candidate-specific gain enters this ratio.
            if free and hi*HOP <= clock.sample(b) and np.isfinite(ratio) and (
                    np.linalg.norm(target[lo:hi]) > np.linalg.norm(floor[lo:hi])):
                solo_ratios[i].append((hit,ratio))
    gain = float(np.median(ratios)) if ratios else 0.
    if not np.isfinite(gain) or gain <= 0:
        report['kept'] = 'no measurable attacks'
        return tuple(original), zones, report
    report['gain'] = gain
    reference *= gain
    current = list(zones)
    # The exclusive group belongs to the program in both hypotheses. The exact
    # Sampler also handles the same-key strike limit and the release table.
    def assess(i):
        z = zones[i]
        record = report['zones'][i]
        attacks = solo_ratios[i]
        # Repeated strikes can differ in level even at identical velocity.
        # Pool evidence of decay, retaining each isolated hit's attack level.
        calibration = dict(attacks) if len(attacks)>=MIN_HITS else {}
        if calibration:
            record.update(calibration=attacks)
        trial = current.copy()
        trial[i] = replace(z, oneshot=not z.oneshot)
        votes = []
        total = change = 0.
        previous_end = 0
        for hit, next_hit in reversed(by_zone[i]):
            a,b,k,v = hit
            on, off = clock.sample(a), clock.sample(b)
            stop = min(size, on + len(z.wave), next_hit)
            # This toggle changes every strike of this layer. Never count a
            # preceding tail again, or a window extending into the next hit.
            start = max(off, previous_end)
            previous_end = on + len(z.wave)
            if stop-start < 3*HOP:
                continue
            lo, hi = (start+HOP-1)//HOP, stop//HOP
            fixed_gain = calibration.get(hit,gain)
            def tail(bank):
                x = window(clock, rows, bank, index, lo*HOP, hi*HOP)
                return fixed_gain * bands(x)[1:-1]
            a0, a1 = tail(current), tail(trial)
            f = floor[lo+1:hi]
            audible = int((abs(a0-a1) > 2*f).any(axis=1).sum())
            if audible < 2:
                continue
            x, before, after = (np.maximum(y,f) for y in (target[lo+1:hi],a0,a1))
            distance = float(abs(before-after).sum())
            better = float((abs(x-before)-abs(x-after)).sum())
            ratio = better/max(distance,1e-12)
            votes.append(dict(hit=hit, gain=fixed_gain, frames=audible, margin=ratio, strong=ratio>MARGIN))
            total += better
            change += distance
        strong = sum(v['strong'] for v in votes)
        agree = sum(v['margin']>0 for v in votes)
        pooled = total/max(change,1e-12)
        record.update(observed=len(votes), support=strong, margin=pooled)
        record['passes'].append(dict(votes=votes, support=strong, agree=agree, pooled=pooled))
        if (strong >= MIN_HITS and agree >= AGREEMENT*len(votes)
                and (strong >= AGREEMENT*len(votes) or pooled > MARGIN)
                and (calibration or len(votes)==len(by_zone[i]))):
            record['method'] = 'direct'
            record['decision'] = 'gate' if z.oneshot else 'ring'
            return trial[i]

    pending = {i for i,hits in by_zone.items() if len(hits)>=MIN_HITS}
    while pending:
        changes = {}
        for i in sorted(pending):
            candidate = assess(i)
            if candidate is not None:
                changes[i] = candidate
        if not changes:
            break
        for i,z in changes.items():
            current[i] = z
        pending.difference_update(changes)

    # Calibrated isolated hits already have a direct test. In crowded
    # layers the free-tail subset can be systematically unrepresentative.
    # Test once against a common snapshot, then remove unsupported changes
    # with their neighbours present. Never re-admit a rejected layer.
    paired = set()
    for i in sorted(pending):
        record = report['zones'][i]
        if len(solo_ratios[i])>=MIN_HITS:
            continue
        trial = current.copy()
        trial[i] = replace(zones[i],oneshot=not zones[i].oneshot)
        result = paired_zone(clock,rows,current,trial,index,by_zone[i],stem,others,gain)
        record['paired'] = [result]
        if result['accepted']:
            paired.add(i)
    for i in paired:
        current[i] = replace(zones[i],oneshot=not zones[i].oneshot)
    while len(paired)>1:
        rejected = set()
        for i in sorted(paired):
            before = current.copy()
            before[i] = zones[i]
            result = paired_zone(clock,rows,before,current,index,by_zone[i],stem,others,gain)
            report['zones'][i]['paired'].append(result)
            if not result['accepted']:
                rejected.add(i)
        if not rejected:
            break
        for i in rejected:
            current[i] = zones[i]
        paired.difference_update(rejected)
    for i in paired:
        record = report['zones'][i]
        record.update(method='paired',decision='ring' if current[i].oneshot else 'gate',
                      support=record['paired'][-1]['support'],margin=record['paired'][-1]['margin'])

    def evidence(old, new, entry):
        # Score the full footprint, including any tail silenced by a new choke.
        onsets = [clock.sample(q[0]) for q in (old,new) if q]
        lo = max(0, min(onsets)//HOP - 1)
        hi = min(size//HOP, (max(onsets)+LIMIT)//HOP + 2)
        if hi <= lo+2:
            return False
        def sound():
            return gain * bands(window(clock, rows, current, index, lo*HOP, hi*HOP))[1:-1]
        before = sound()
        if old:
            rows.remove(old)
        # Avoid same-key note-off ambiguity when combining two legal performances.
        def overlaps(q):
            return q[2] == new[2] and q[0] < new[1] and q[1] > new[0]
        if any(map(overlaps,rows)) or any(overlaps(q) for q in original if q != old):
            if old:
                insort(rows, old)
            return False
        insort(rows, new)
        after = sound()
        f = floor[lo+1:hi]
        x = target[lo+1:hi]
        ratio, improvement = compare(x, f, before, after)
        _, joint = compare(x, f, reference[lo+1:hi], after)
        entry.update(margin=ratio, improvement=improvement, joint=joint,
                     frames=int((abs(after-before)>2*f).any(axis=1).sum()))
        if (ratio > .35 and improvement > 0 and joint > 0 and
                (abs(after-before) > 2*f).any(axis=1).sum() >= 2):
            return True
        rows.remove(new)
        if old:
            insort(rows, old)
        return False

    accepted = []
    for old, new in proposals(original, proposed, clock, mates or {}):
        if zones[index[0,new[2],new[3]]].root != new[2]:
            continue
        entry = dict(old=old, new=new)
        entry["kept"] = evidence(old, new, entry)
        report['edits'].append(entry)
        if entry['kept']:
            accepted.append(entry)
    # A neighbouring change can remove the support for a previous edit.
    while True:
        rejected = False
        for entry in accepted:
            if not entry['kept']:
                continue
            old, new = entry['old'], entry['new']
            rows.remove(new)
            if old:
                insort(rows, old)
            if not evidence(old, new, entry):
                entry['kept'] = False
                rejected = True
        if not rejected:
            break
    final = bands(S.render(clock, rows, current, index, size, mono=True)) * gain
    ratio, improvement = compare(target, floor, reference, final)
    report.update(improvement=improvement, explained=ratio)
    if improvement <= 0:
        report['kept'] = 'no joint improvement'
        for entry in accepted:
            entry['kept'] = False
        for record in report['zones']:
            record['decision'] = 'keep'
        return tuple(original), zones, report
    return tuple(rows), current, report
