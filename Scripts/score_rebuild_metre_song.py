"""A generated band whose tempo, metre and bar lines are known: what the metre detector and the aligner are tested on."""
import numpy as np

from .score_rebuild.beat import Clock, PPQ

# One beat of pickup, a verse at 120, a chorus at 100, an episode in 6/8, the chorus again.
BARS = [((1, 4), 500000, "pickup")] + [((4, 4), 500000, "verse")] * 8 + [((4, 4), 600000, "chorus")] * 8 \
    + [((6, 8), 600000, "episode")] * 8 + [((4, 4), 600000, "chorus")] * 8


def clock(bars=BARS):
    return Clock.make([us for _, us, _ in bars], [m for m, _, _ in bars])


def score(bars=BARS):
    """(role, tick, ticks, key, velocity), as a player would write them down."""
    c, out = clock(bars), []
    roots = dict(pickup=(43,), verse=(36, 33, 41, 43), chorus=(41, 43, 40, 45), episode=(38, 43, 36, 45), waltz=(36, 45, 41, 43))
    place = {}
    for i, (metre, _, name) in enumerate(bars):
        first = c.bars[i]
        n = place[name] = place.get(name, -1) + 1 if i and bars[i - 1][2] == name else 0
        root = roots[name][n % 4]
        third = 3 if root in (33, 38, 40, 45) else 4

        def add(role, at, beats, key, velocity, first=first):
            out.append((role, first + round(at * PPQ), round(beats * PPQ), key, velocity))

        if name == "pickup":
            for at, key in ((0, 67), (.5, 69)):
                add("keyboard", at, .45, key, 84)
            continue
        if metre == (6, 8):
            for at in range(6):
                add("drums", at / 2, .2, 42, 92 if at % 3 == 0 else 62)
            add("drums", 0, .3, 36, 108)
            add("drums", 1.5, .3, 38, 98)
            if n % 4 == 3:
                add("drums", 2.5, .3, 36, 80)
            for at, step in ((0, 0), (1.5, 7), (2.5, 12)):
                add("bass", at, .9 if at < 2 else .4, root + step, 96)
            for at, step in enumerate((0, third, 7, 12, 7, third)):
                add("keyboard", at / 2, .45, root + 24 + step, 90 if at % 3 == 0 else 70)
        elif metre == (3, 4):
            for at in range(6):
                add("drums", at / 2, .2, 42, 86 if at % 2 == 0 else 60)
            add("drums", 0, .3, 36, 108)
            for at in (1, 2):
                add("drums", at, .3, 38, 84)
                for step in (0, third, 7):
                    add("keyboard", at, .8, root + 24 + step, 72)
            add("bass", 0, 2.8, root, 98)
        else:
            for at in range(8):
                add("drums", at / 2, .2, 42, 86 if at % 2 == 0 else 64)
            for at in (0, 2) if name == "verse" else (0, 1.5, 2):
                add("drums", at, .3, 36, 108)
            for at in (1, 3):
                add("drums", at, .3, 38, 100)
            if n == 0:
                add("drums", 0, 1.5, 49, 96)
            for at, step in ((0, 0), (1, 0), (2, 7), (3, 12)) if name == "verse" else ((0, 0), (1.5, 7), (2, 12), (3.5, third)):
                add("bass", at, .8 if at == int(at) else .4, root + step, 98)
            for step in (0, third, 7):
                add("keyboard", 0, 1.9 if name == "verse" else 3.9, root + 24 + step, 88)
                if name == "verse":
                    add("keyboard", 2, 1.9, root + 24 + step, 76)
    return sorted(out, key=lambda e: e[1])


def tone(key, seconds, rate, partials):
    f = 440 * 2 ** ((key - 69) / 12)
    t = np.arange(round((seconds + .12) * rate)) / rate
    out = sum(np.sin(2 * np.pi * f * h * t) * a for h, a in enumerate(partials, 1) if f * h < rate / 2)
    return out * np.clip(t / .004, 0, 1) * np.exp(-1.6 * t) * np.clip((seconds + .12 - t) / .12, 0, 1)


def hit(key, rate, rng):
    t = np.arange(round((1.2 if key == 49 else .3) * rate)) / rate
    noise = rng.standard_normal(len(t))
    bright = np.diff(noise, prepend=0.)
    if key == 36:
        return np.sin(2 * np.pi * (48 * t + 3.2 * (1 - np.exp(-30 * t)))) * np.exp(-14 * t)
    if key == 38:
        return .5 * np.sin(2 * np.pi * 190 * t) * np.exp(-24 * t) + .35 * noise * np.exp(-17 * t)
    return bright * (.22 * np.exp(-4 * t) if key == 49 else .16 * np.exp(-60 * t))


def render(bars=BARS, rate=44100, seed=3):
    """{role: stereo stem}; the mix is their sum."""
    c, rng = clock(bars), np.random.default_rng(seed)
    size = round(c.starts[-1] * rate)
    stems = {}
    for role, tick, length, key, velocity in score(bars):
        a = c.seconds(tick)
        x = (hit(key, rate, rng) if role == "drums" else
             tone(key, c.seconds(min(c.end, tick + length)) - a, rate, (1, .5, .3, .15) if role == "bass" else (1, .4, .2, .1, .05)))
        x = x * (velocity / 127) ** 1.6 * dict(drums=.30, bass=.20, keyboard=.10)[role]
        track = stems.setdefault(role, np.zeros((size, 2), "f"))
        at = round(a * rate)
        x = x[:size - at]
        track[at:at + len(x)] += np.outer(x, (1, .8) if role == "keyboard" else (1, 1)).astype("f")
    return stems
