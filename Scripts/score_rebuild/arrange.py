"""One line per playable voice, with stable, human-readable instrument and region names."""
from collections import Counter
from dataclasses import dataclass
import re

import numpy as np

from .beat import Clock, INPUT_RATE
from .notes import KIT, UNPITCHED, polyphony
from .storage import require

# A version number belongs to the project, never the performance or the patch.
LABELS = {
    "bass": ("Bass", "Bass Line", "Rhythm"),
    "drums": ("Drums (Kit)", "Drum Groove", "Rhythm"),
    "percussion": ("Percussion", "Percussion Pattern", "Rhythm"),
    "guitar": ("Guitar", "Guitar Part", "Guitars"),
    "keyboard": ("Keys", "Keyboard Part", "Keys and Synths"),
    "synth": ("Synth", "Synth Part", "Keys and Synths"),
    "effects": ("FX", "Texture", "Effects"),
    "woodwinds": ("Woodwinds", "Woodwind Melody", "Orchestra"),
    "brass": ("Brass", "Horn Part", "Orchestra"),
    "strings": ("Strings", "String Part", "Orchestra"),
    "instrument": ("Instrument", "Instrumental Part", "Ensemble")
}

DESCRIPTORS = (
    ("finger", "Fingerstyle"), ("swell", "Swells"), ("rhodes", "Electric"),
    ("fuzz", "Fuzz"), ("bend", "Bends"), ("reverse", "Reverse"), ("upright", "Upright"),
    ("acoustic", "Acoustic"), ("electric", "Electric"), ("muted", "Muted"),
    ("piano", "Piano"), ("organ", "Organ"), ("shaker", "Shaker"),
    ("clap", "Claps"), ("electric piano", "Electric"), ("delay", "Delay"),
    ("orbit", "Orbit"), ("tape", "Tape"), ("ambience", "Ambience"),
    ("flute", "Flute"), ("trumpet", "Trumpet"), ("sax", "Sax"),
    ("violin", "Violin"), ("cello", "Cello"), ("distorted", "Distorted")
)
VOICES = 16     # Logic's Sampler plays 16 at once (LB-15); no other limit: which notes sound together is for the stem to say
RANGES = {"bass": (21, 67), "guitar": (28, 100), "keyboard": (21, 108),
          "synth": (21, 108), "brass": (28, 105), "strings": (24, 108)}
STACKS = tuple(dict.fromkeys(v[2] for v in LABELS.values()))


@dataclass(frozen=True)
class Line:
    part: int
    role: str
    voice: str
    name: str
    region: str
    stack: str
    channel: int
    rows: tuple
    cc: tuple
    muted: bool = False
    compressed: bool = False


@dataclass(frozen=True)
class Score:
    clock: Clock
    lines: tuple
    markers: tuple


def legal(role, k):
    if role in UNPITCHED:
        return k in KIT
    lo, hi = RANGES.get(role, (21, 108))
    return lo <= k <= hi


def sections(clock, mix):
    """Use energy contrasts close to phrase boundaries. Avoid an invented verse/chorus analysis."""
    length = len(clock.tempi)
    if length < 6:
        return ((0, "Opening"),)
    samples = np.minimum(len(mix), np.rint(np.array(clock.starts) * INPUT_RATE).astype(int))
    bar_energy = np.array([np.mean(mix[a:b] ** 2) if b > a else 0.
                           for a, b in zip(samples, samples[1:])])
    level = 10 * np.log10(np.maximum(bar_energy, 1.e-9))
    split = [0]
    lead = clock.bars[1] < clock.bars[2] - clock.bars[1]      # phrases count from the first whole bar after a pickup
    while length - split[-1] >= 12:
        base = split[-1]
        def contrast(k):
            strength = abs(np.median(level[k - 3:k]) - np.median(level[k:k + 3]))
            return min(16., strength) + 3 * ((k - lead) % 4 == 0) - abs(k - base - 8) * .60
        split.append(max(range(base + 4, min(length - 3, base + 13)), key=contrast))
    if len(split) == 1 or length - split[-1] >= 7:
        split.append(length - min(4, (length - split[-1]) // 2))
    return tuple((clock.bars[v], "Opening" if i == 0 else "Ending" if i == len(split) - 1
                  else "Section " + str(i)) for i, v in enumerate(split))


def _names(label, role, voice):
    instrument, region, stack = LABELS[role]
    descriptor = next((desc for word, desc in DESCRIPTORS
                       if re.search(r"\b" + word + r"\w*\b", label.casefold())), "")
    if voice:
        instrument += " " + voice
        region = "Lead Melody" if voice == "Lead" else "Pad Harmony"
    elif descriptor and role != "drums":
        instrument = instrument + (" - " + descriptor if role == "effects" else " (" + descriptor + ")")
        region = descriptor + " " + region
    return instrument, region, stack


def make(clock, parts, markers):
    require(parts and 1 <= len(parts) <= 64, "unsupported_track_count")
    require(all(type(i) is int and 0 <= i < clock.end and name.isascii() and name.strip()
                for i, name in markers) and list(markers) == sorted(markers)
            and len({i for i, _ in markers}) == len(markers)
            and len({s for _, s in markers}) == len(markers), "invalid_markers")
    prepared = []
    for i, role, label, voice, notes in parts:
        require(role in LABELS and notes and voice in ("", "Lead", "Pad"), "no_performance")
        name, region, stack = _names(label, role, voice)
        prepared.append((STACKS.index(stack), i, name, region, role, voice, notes))
    names, regions = Counter(), Counter()
    other = (i % 16 for i in range(128) if i % 16 != 9)
    result = []
    for stack, index, name, region, role, voice, notes in sorted(prepared, key=lambda v: v[:2]):
        names[name] += 1
        regions[region] += 1
        if names[name] > 1:
            name += " " + str(names[name])
        if regions[region] > 1:
            region += " " + str(regions[region])
        rows = tuple(sorted((clock.tick(n.start), clock.tick(n.stop), n.key, n.velocity) for n in notes))
        latest = {}
        for a, b, k, v in rows:
            require(legal(role, k) and a >= latest.get(k, 0), "invalid_performance")
            latest[k] = b
        stats = polyphony(rows, clock.end, clock.seconds)
        if voice == "Lead":
            require(stats["maximum"] == 1, "monophonic_voice_overlap")
        require(stats["maximum"] <= VOICES, "more_than_16_voices")
        # Fixed expression anchors bound a full-length region in host exports.
        # They are independent of note positions, velocities and sample count.
        control = ((0, 11, 127), (clock.end - 2, 11, 127))
        channel = 9 if role in UNPITCHED else next(other)
        result.append(Line(index, role, voice, name, region, STACKS[stack], channel, rows, control))
    require(len({line.name for line in result}) == len({line.region for line in result}) == len(result),
            "ambiguous_line")
    return Score(clock, tuple(result), tuple(markers))
