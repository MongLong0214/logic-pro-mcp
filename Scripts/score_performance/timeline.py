"""Exact clocks for native WAV frames, SMF quarters and changing meters."""
from bisect import bisect_right
from collections import Counter
from fractions import Fraction as Q
from math import isfinite


class InvalidScore(ValueError):
    def __init__(self, code, **detail):
        super().__init__(code)
        self.code = code
        self.detail = detail


def insist(ok, code, **detail):
    if not ok:
        raise InvalidScore(code, **detail)


def rat(value):
    return Q(str(value)) if isinstance(value, float) else Q(value)


def tick(q, ppq=480):
    return int(rat(q) * ppq + Q(1, 2))


class Tempo:
    """Tempo changes are in absolute quarters. Keep elapsed time rational."""
    def __init__(self, changes=()):
        events = {}
        for q, us in changes:
            q = rat(q)
            insist(q >= 0 and type(us) is int and 1 <= us <= 0xffffff, "invalid_tempo")
            insist(q not in events, "ambiguous_tempo")
            events[q] = us
        events.setdefault(Q(0), 500000)
        self.qs = sorted(events)
        self.us = [events[q] for q in self.qs]
        self.times = [Q(0)]
        for i, q in enumerate(self.qs[1:]):
            self.times.append(self.times[-1] + (q - self.qs[i]) * self.us[i] / 1000000)

    def seconds(self, q):
        q = rat(q)
        i = bisect_right(self.qs, q) - 1
        insist(i >= 0, "negative_time")
        return self.times[i] + (q - self.qs[i]) * self.us[i] / 1000000

    def quarters(self, time):
        time = rat(time)
        i = bisect_right(self.times, time) - 1
        insist(i >= 0, "negative_time")
        return self.qs[i] + (time - self.times[i]) * 1000000 / self.us[i]

    @classmethod
    def source(cls, song):
        insist(song.type in (0, 1) and song.ticks_per_beat > 0, "unsupported_clock")
        changes = {}
        for track in song.tracks:
            at = 0
            for message in track:
                at += message.time
                if message.type == "set_tempo":
                    insist(at not in changes or changes[at] == message.tempo, "ambiguous_tempo")
                    changes[at] = message.tempo
        return cls((Q(t, song.ticks_per_beat), us) for t, us in changes.items())


class Timeline:
    def __init__(self, rate, frames, tempos, meters, origin=0, sections=()):
        insist(type(rate) is int and rate > 0 and type(frames) is int and frames > 0,
                "invalid_audio_clock")
        self.rate, self.frames, self.origin = rate, frames, rat(origin)
        self.tempo = Tempo(tempos)
        self.zero = self.tempo.seconds(self.origin)
        self.end = self.quarter(frames)
        self.meters = [(rat(q), n, d) for q, n, d in meters]
        insist(self.meters and self.meters[0][0] == 0, "missing_meter")
        self.meter_q = []
        self.meter_bar = []
        self.bar_width = []
        for q, n, d in self.meters:
            insist(type(n) is type(d) is int and 0 < n < 256 and d in (1, 2, 4, 8, 16, 32, 64, 128)
                    and 0 <= q < self.end, "invalid_meter")
            bar = 1
            if self.meter_q:
                count = (q - self.meter_q[-1]) / self.bar_width[-1]
                insist(count > 0 and count.denominator == 1, "meter_mid_bar")
                bar = self.meter_bar[-1] + int(count)
            self.meter_q.append(q)
            self.meter_bar.append(bar)
            self.bar_width.append(Q(4 * n, d))
        insist(0 <= self.origin < self.bar_width[0], "invalid_pickup")
        self.sections = []
        seen = Counter()
        for label, frame, *position in sections:
            insist(isinstance(label, str) and label and 0 <= frame < frames and
                    (not self.sections or frame > self.sections[-1]["frame"]), "invalid_section")
            seen[label] += 1
            # MIDI markers have an exact quarter, even when their frame
            # falls just before a bar boundary after rounding.
            q = rat(position[0]) if position else self.quarter(frame)
            insist(len(position) <= 1 and self.origin <= q < self.end and self.frame(q) == frame,
                    "invalid_section")
            bar, _ = self.position(q)
            self.sections.append(dict(id=f"{label}_{seen[label]:02d}", frame=frame, bar=bar))
        self.grid_evidence = {}

    def quarter(self, frame):
        insist(0 <= frame <= self.frames, "frame_out_of_bounds")
        return self.tempo.quarters(self.zero + Q(frame, self.rate))

    def frame(self, q):
        return round((self.tempo.seconds(q) - self.zero) * self.rate)

    def position(self, q):
        q = rat(q)
        i = bisect_right(self.meter_q, q) - 1
        insist(i >= 0, "invalid_position")
        bars, remainder = divmod(q - self.meter_q[i], self.bar_width[i])
        return (self.meter_bar[i] + bars, 1 + remainder * self.meters[i][2] / 4)

    def at(self, bar, beat=1):
        i = bisect_right(self.meter_bar, bar) - 1
        insist(i >= 0 and type(bar) is int and 1 <= beat < self.meters[i][1] + 1,
                "invalid_position")
        return (self.meter_q[i] + (bar - self.meter_bar[i]) * self.bar_width[i]
                + (rat(beat) - 1) * 4 / self.meters[i][2])

    def manifest(self):
        final_bar = self.position(self.end)[0]
        insist(final_bar <= 100000, "invalid_position")
        marks = sorted(set([self.origin, self.end] + self.tempo.qs +
                           [self.at(i) for i in range(1, final_bar + 1)]))
        section = None
        events = []
        for q in marks:
            if not self.origin <= q <= self.end:
                continue
            i = bisect_right(self.meter_q, q) - 1
            bar, beat = self.position(q)
            frame = self.frame(q)
            for entry in self.sections:
                if entry["frame"] <= frame:
                    section = entry["id"]
            events.append(dict(q=str(q), frame=frame, bar=bar, beat=str(beat),
                               meter=list(self.meters[i][1:]), section=section))
        return dict(rate=self.rate, frames=self.frames, origin=str(self.origin), anchors=events,
                    tempi=[[str(q), us] for q, us in zip(self.tempo.qs, self.tempo.us)],
                    meters=[[str(q), n, d] for q, n, d in self.meters], sections=self.sections,
                    evidence=self.grid_evidence)

    @classmethod
    def recover(cls, rate, frames, grid, beats, attacks, sections=()):
        """Check fixed and beat-derived clocks against independent attack positions.

        A downbeat before one complete bar supplies a pickup. A time signature
        denominator must come from a grid or another explicit observation.
        """
        n, d = grid.get("meter", (None, None))
        bpm = grid.get("tempo")
        insist(n and d and bpm and isfinite(bpm) and bpm > 0, "missing_meter")
        base = round(60000000 / bpm)
        pulse = Q(4, d)
        width = pulse * n
        anchors = sorted((round(t * rate), p) for t, p in beats
                         if 0 <= t * rate < frames and int(p) == p and 1 <= p <= n)
        hits = sorted(set(attacks))

        def supported(frame):
            i = bisect_right(hits, frame)
            return any(abs(x - frame) <= .04 * rate for x in hits[max(0, i-1):i+1])

        strong = [x for x, p in anchors if p == 1 and supported(x)]
        first = grid.get("first_downbeat_frame", strong[0] if strong else 0)
        insist(type(first) is int and 0 <= first < frames, "invalid_downbeat")
        origin = Q(0)
        if 0 < first and first * 1000000 < rate * base * width and first > .04 * rate:
            origin = width - Q(first * 1000000, rate * base)
        fixed = cls(rate, frames, [(0, base)], [(0, n, d)], origin, sections)
        fixed.grid_evidence = dict(beat_count=len(anchors), confirmed_downbeats=len(strong),
                                   chosen="fixed")
        if len(strong) < 3 or len(anchors) < n * 2:
            return fixed
        # Do not stretch the whole grid over a missing or repeated beat.
        start = next(i for i, row in enumerate(anchors) if row == (strong[0], 1))
        use = anchors[start:]
        if any(p != 1 + i % n for i, (_, p) in enumerate(use)):
            fixed.grid_evidence["rejected"] = "nonconsecutive_beats"
            return fixed
        q0 = round(fixed.quarter(strong[0]) / width) * width
        down = [x for x, p in use if p == 1]
        if abs(fixed.frame(q0) - down[0]) > .04 * rate:
            return fixed
        changes = {Q(0): base}
        error = Q(0)
        for i, (a, b) in enumerate(zip(down, down[1:])):
            # Carry the integer microsecond quantization error forward.
            duration = Q((b - a) * 1000000, rate) + error
            us = round(duration / width)
            if not 150000 <= us <= 3000000:
                return fixed
            changes[q0 + i*width] = us
            error = duration - us * width
        alt = cls(rate, frames, changes.items(), [(0, n, d)], origin, sections)
        def loss(clock):
            return sum(abs(clock.frame(q0 + i * pulse) - x) * (2 if p == 1 else 1)
                       for i, (x, p) in enumerate(use) if supported(x))
        a, b = loss(fixed), loss(alt)
        winner = alt if b + len(strong) * .005 * rate < a else fixed
        winner.grid_evidence = dict(fixed_error_frames=a, variable_error_frames=b,
                                    confirmed_downbeats=len(strong), beat_count=len(anchors),
                                    chosen="fixed" if winner is fixed else "variable")
        return winner
