"""Offline cross-check for a future track-colour reader. No host access or writes.

The caller must independently bind the semantic reading to the track, locate
the header colour strip by accessibility geometry and convert both inputs to
8-bit sRGB. Rectangles are absolute device pixels in the same screen space.
These checks cannot establish the provenance of an alleged AX reading.
"""
from dataclasses import dataclass
from statistics import median_low


@dataclass(frozen=True)
class Binding:
    project: str
    launch: str
    track: str
    kind: str
    header: tuple  # x, y, width, height


@dataclass(frozen=True)
class Reading:
    owner: Binding
    source: str
    rgb: tuple
    start_ns: int
    end_ns: int


@dataclass(frozen=True)
class Capture:
    owner: Binding
    time_ns: int
    strip: tuple
    pixels: bytes  # packed RGB, header crop only


@dataclass(frozen=True)
class Pair:
    target: Reading
    control: Reading
    target_image: Capture
    control_image: Capture
    selected: str


def require(condition, reason):
    if not condition:
        raise ValueError(reason)


def distance(a, b):
    return max(abs(x - y) for x, y in zip(a, b))


def rectangle(rect):
    require(type(rect) is tuple and len(rect) == 4 and all(type(v) is int for v in rect)
            and min(rect[2:]) > 0, "invalid geometry")
    return rect


def compare(reading, image):
    owner = reading.owner
    require(owner == image.owner and all(type(v) is str and v.strip() for v in
            (owner.project, owner.launch, owner.track, owner.kind)), "unbound header")
    require(reading.source == "track-ax", "not a track reading")
    rgb = reading.rgb
    require(type(rgb) is tuple and len(rgb) == 3 and
            all(type(v) is int and 0 <= v <= 255 for v in rgb), "invalid sRGB")
    require(all(type(t) is int for t in (reading.start_ns, image.time_ns, reading.end_ns))
            and 0 <= reading.start_ns <= image.time_ns <= reading.end_ns
            and reading.end_ns - reading.start_ns <= 250_000_000, "stale capture")
    x, y, width, height = rectangle(owner.header)
    left, top, w, h = rectangle(image.strip)
    require(x <= left and y <= top and left + w <= x + width and top + h <= y + height
            and min(w, h) >= 5 and w * h <= 65536, "invalid strip")
    require(type(image.pixels) is bytes and len(image.pixels) == 3 * width * height, "invalid crop")
    # Exclude the border. Fixture tolerances are provisional until calibrated on Logic.
    samples = []
    for row in range(top - y + 1, top - y + h - 1):
        for col in range(left - x + 1, left - x + w - 1):
            offset = 3 * (row * width + col)
            samples.append(image.pixels[offset:offset + 3])
    centre = tuple(median_low(channel) for channel in zip(*samples))
    require(sum(distance(pixel, centre) <= 3 for pixel in samples) * 10 >= 9 * len(samples),
            "mixed strip")
    require(distance(rgb, centre) <= 3, "semantic and sampled colours disagree")
    return centre


def verify(before, after, reselected):
    """Return independent target samples only after a controlled differential."""
    a, b = before.target.owner, before.control.owner
    require((a.project, a.launch, a.kind) == (b.project, b.launch, b.kind)
            and a.track != b.track, "invalid control")
    ax, ay, aw, ah = rectangle(a.header)
    bx, by, bw, bh = rectangle(b.header)
    require(ax + aw <= bx or bx + bw <= ax or ay + ah <= by or by + bh <= ay,
            "overlapping headers")
    require((before.selected, after.selected, reselected.selected) == (a.track, a.track, b.track),
            "missing selection control")
    previous_end = -1
    samples = []
    for pair in (before, after, reselected):
        require((pair.target.owner, pair.control.owner) == (a, b), "binding changed")
        require((pair.target_image.strip, pair.control_image.strip)
                == (before.target_image.strip, before.control_image.strip), "strip moved")
        target = compare(pair.target, pair.target_image)
        control = compare(pair.control, pair.control_image)
        require(pair.target_image.time_ns == pair.control_image.time_ns
                and min(pair.target.start_ns, pair.control.start_ns) > previous_end, "capture order")
        previous_end = max(pair.target.end_ns, pair.control.end_ns)
        require(pair.control.rgb == before.control.rgb and distance(target, control) > 6
                and distance(pair.target.rgb, pair.control.rgb) > 6
                and all(distance(control, prior) <= 3 for _, prior in samples),
                "changed or indistinguishable control")
        samples.append((target, control))
    require(after.target.rgb == reselected.target.rgb
            and all(distance(samples[0][0], target) > 6 for target, _ in samples[1:])
            and distance(before.target.rgb, after.target.rgb) > 6
            and distance(samples[1][0], samples[2][0]) <= 3, "no stable colour change")
    return samples[0][0], samples[1][0]
