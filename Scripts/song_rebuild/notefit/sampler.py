"""Logic's Sampler and note clock, computed. No template, no fitted curve, no per-song number.

Each law was read from Logic 13 bounces and is proved by subtraction (docs/logic-sampler-laws.md): 66 parts of eight songs
leave only the rounding of the 24-bit file. The generated tracks fix the settings the laws belong to: Env 1 (Amp) velocity 30 dB,
Amp Velocity Curve -10, attack 0 ms, sustain 100 %, Poly 16, one forward loop or none per zone, no crossfade, 44.1 kHz."""
from bisect import bisect_right
import numpy as np
from scipy.signal import resample_poly
from stock_trials import bar_ticks, portion, RATE as SR

HR = 44100
UNIT = 1 / 65536      # tick: Logic keeps time in ticks (960 per beat) with 16 binary places, rounded up
ORIGIN = 40           # beats Logic counts before bar 1, at the first tempo
GRID = 128            # samples between two readings of the release table
STEPS = 66            # the release table: one step per dB, then silence
POLYPHONY = 16
STRIKES = 8           # strikes of one one-shot key that sound at once


def beat_us(us):
    """Microseconds per beat as Logic keeps them: bpm with 4 decimals; within 0.0001 of a whole hundredth it is that hundredth."""
    k = round(6e11 / us); whole = 100 * round(k / 100)
    return 6e11 / (whole if abs(k - whole) <= 1 else k)


class Clock:
    """Tick -> output sample. A note starts and ends on a whole sample, rounded down; so does every change of tempo."""

    def __init__(self, tempi, meter):
        self.bars = bar_ticks(meter, len(tempi)); self.bar = self.bars[1]
        self.tick = [beat_us(u) * HR / 1e6 / 960 for u in tempi]
        self.start = [(ORIGIN * 960 * self.tick[0]) % 1]
        for a, b, t0, t1 in zip(self.tick, self.tick[1:], self.bars, self.bars[1:]):
            end = self.start[-1] + (t1 - t0) * a
            self.start.append(end if a == b else float(np.floor(end + UNIT * a)))   # equal tempi in a row are one tempo

    def seconds(self, tick):
        return self.sample(tick) / HR

    def tick_at(self, seconds):
        i = max(int(np.searchsorted(self.start, seconds * HR, side='right')) - 1, 0)
        return int(round(self.bars[i] + (seconds * HR - self.start[i]) / self.tick[i]))

    def sample(self, tick):
        i = min(bisect_right(self.bars, tick), len(self.tick)) - 1
        return int(np.floor(self.start[i] + (tick - self.bars[i] + UNIT) * self.tick[i]))


def gain(velocity):
    return 10 ** (-1.5 * (127 - velocity) / (127 + velocity))   # -30 dB x (127 - v) / (127 + v)


def release_samples(seconds):
    """Note-off to silence: 66 dB at 20 dB per release time. Release never gets shorter than 4 ms, also when it shows 0 ms."""
    return int(STEPS / 20 * int(max(seconds, .004) * HR + 1e-6))


def level(t, length):
    """Release gain t samples after note-off: a table of 1 dB steps with straight lines between them."""
    return np.where(t < length, np.interp(t * STEPS / length, np.arange(STEPS + 1), 10 ** (-np.arange(STEPS + 1) / 20)), 0.)


def envelope(on, off, length, phase=0):
    """Gain of the samples on .. off+length-1. The table is read where the bounce sample is phase (mod 128), straight lines between."""
    at = np.arange(((off - phase) // GRID + 1) * GRID + phase, off + length, GRID)
    return np.interp(np.arange(on, off + length), np.r_[off, at, off + length], np.r_[1., level(at - off, length), 0.])


def sample(zone, wave, key, frames):
    """The zone's recording from its start; a loop repeats exactly while the note sounds, also through the release."""
    if key != zone.root:raise ValueError('transposed note: not measured')   # every key of a generated bank has its own recording
    i = np.arange(frames)
    if zone.loop:
        a, b = zone.loop; i = np.where(i >= b, a + (i - a) % (b - a), i)
    out = np.zeros((frames,) + wave.shape[1:]); ok = i < len(wave) - 1; out[ok] = wave[i[ok]]
    return out


def key_ups(clock, rows, zones, layout, phase=0):
    """Sample where each note (rows sorted) starts its release. A one-shot zone ignores the note's end and plays its recording out. A hit of
    another key with the same exclusive number ends it, and so does the ninth strike of its own key: at the last table reading before that
    hit, never before its own start (docs/logic-sampler-laws.md)."""
    ends, starts, choked, strikes = [], [], {}, {}
    for a, b, key, velocity in sorted(rows):
        zone = zones[int(layout[0, key, velocity])]; on = clock.sample(a); i = len(ends); shot = getattr(zone, 'oneshot', False)
        ends.append(on + len(zone.wave) if shot else clock.sample(b)); starts.append(on); group = getattr(zone, 'choke', 0); ended = []
        if group:
            ended += [n for k, n in choked.get(group, ()) if k != key]
            choked[group] = [(k, n) for k, n in choked.get(group, ()) if k == key] + [(key, i)]
        if shot:
            live = strikes[key] = [n for n in strikes.get(key, ()) if ends[n] > on]; ended += live[:max(0, len(live) + 1 - STRIKES)]; live.append(i)
        for n in ended:ends[n] = min(ends[n], max(starts[n], (on - phase) // GRID * GRID + phase))
    return ends


def voice_stops(clock, rows, zones, layout, ends, length):
    """Allocate before mixing so stealing also cuts a voice already in the buffer.
    Equal ranks use onset order. Quietest means velocity for equal-level samples.
    The probe identifies the victim, not a possible de-click fade.
    """
    live, stops = [], []
    for i, (a, _, key, velocity) in enumerate(rows):
        on = clock.sample(a)
        live = [n for n in live if stops[n] > on]
        if len(live) == POLYPHONY:
            # Logic 13.0.1 dropped the lowest velocity at equal sample levels.
            victim = min(live, key=lambda n: rows[n][3])
            stops[victim] = on
            live.remove(victim)
        zone = zones[int(layout[0, key, velocity])]
        end = ends[i] + length
        stops.append(end if zone.loop else min(end, on + len(zone.wave)))
        live.append(i)
    return stops


def render(clock, rows, zones, layout, size, release=0., phase=0, window=None, mono=False):
    """rows (start tick, end tick, key, velocity) -> what Logic bounces for this part, before the file's rounding."""
    waves = {}; out = np.zeros(size if mono else (size, 2)); length = release_samples(release)
    rows = sorted(rows)
    ends = key_ups(clock, rows, zones, layout, phase)
    stops = voice_stops(clock, rows, zones, layout, ends, length)
    for (a, b, key, velocity), off, stop in zip(rows, ends, stops):
        on = clock.sample(a)
        z = int(layout[0, key, velocity])
        if window and not any(on < w1 and off + length > w0 for w0, w1 in window):continue
        wave = waves.get(z)
        if wave is None:wave = waves[z] = (zones[z].wave.mean(1) if mono else zones[z].wave).astype('float64')
        env = envelope(on, off, length, phase) * gain(velocity)
        y = sample(zones[z], wave, key, len(env)); y = y * (env if mono else env[:, None]); n = min(len(y), size - on, stop - on)
        if n > 0:out[on:on + n] += y[:n]
    return out


class Part:
    """One part of a build for the note fit: bars of its original notes, play(rows, release) at the scorer's rate."""

    def __init__(self, folder, line, lj, sj, nb):
        from Scripts.score_rebuild import instruments
        from Scripts.score_rebuild.dynamics import layout
        from notefit.core import program_files
        self.line, self.lj, self.sj, self.nb = line, lj, sj, nb
        self.clock = Clock(sj['clock']['tempi'], sj['clock']['meter'])
        self.zones, _ = instruments.load(*program_files(folder, line)); self.map = layout(self.zones)
        if len(self.map) != 1:raise ValueError('round robin: not measured')
        self.bar = self.clock.bar; self.bars = [portion(lj, sj, j) for j in range(nb)]
        self.size = round(sum(u * (b - a) for u, a, b in zip(sj['clock']['tempi'], self.clock.bars, self.clock.bars[1:])) / 960 / 1e6 * HR)

    def play(self, rows, release=0., window=None):
        """window: [(t0, t1), ...] seconds; only notes sounding in one of them are rendered."""
        w = [(int(a * HR), int(b * HR) + 1) for a, b in window] if window else None
        return resample_poly(render(self.clock, rows, self.zones, self.map, self.size, release, window=w, mono=True), 1, HR // SR).astype('f')

    def held(self, row, start, stop):
        """One note alone, held on without an end, start..stop seconds, at the scorer's rate."""
        a, b, key, velocity = row; i = int(start * SR) * (HR // SR); out = np.zeros(int(stop * SR) * (HR // SR) + 64 - i); on = self.clock.sample(a) - i
        z = self.zones[int(self.map[0, key, velocity])]; y = sample(z, z.wave.mean(1), key, len(out) - on) * gain(velocity)
        out[max(on, 0):] = y[max(-on, 0):]
        return resample_poly(out, 1, HR // SR)
