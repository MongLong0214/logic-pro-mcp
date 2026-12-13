"""The complete input vocabulary for a reusable voice. No song state is accepted."""
import json
from functools import lru_cache
from math import ceil, floor, isfinite, sqrt


RATE = 44100
FRAMES = 88200
LOOP = (4410, 83790)


class InvalidInstrument(ValueError):
    pass


def require(ok, reason):
    if not ok:
        raise InvalidInstrument(reason)


def zone(*, root=69, keys=(0,127), velocities=(0,127), articulation="sustain", partials=(1,),
         level=.46, pan=0, width=0, envelope=(.005, .15, 1, .04), sweep=(1, .05),
         stiffness=0, modes=(), noise=(), room=(0,0)):
    return dict(root=root, keys=list(keys), velocities=list(velocities), articulation=articulation,
                partials=list(partials), level=level, pan=pan, width=width, envelope=list(envelope),
                sweep=list(sweep), stiffness=stiffness, modes=[list(row) for row in modes],
                noise=[list(row) for row in noise], room=list(room))


def partials_for(z):
    """Return the same audible, stretched partials for tuning and synthesis."""
    root = 440 * 2**((z["root"] - 69) / 12)
    for k, weight in enumerate(z["partials"], 1):
        hz = root * k * sqrt(1 + z["stiffness"] * k * k)
        if weight and hz < RATE/2:
            yield hz, weight


def cycles_for(hz, length):
    # A tone just below Nyquist must remain below it after rounding.
    return min(round(hz * length / RATE), (length-1)//2)


@lru_cache(maxsize=256)
def _period(frequencies, available):
    # Whole cycles m fit when (1-e)*f*length/RATE <= m <=
    # (1+e)*f*length/RATE. The symmetric bound is under one cent
    # in either direction. Jump to the next possible interval when a
    # partial fails, instead of synthesizing or scanning every frame.
    tolerance = 0.00057
    # Once the lowest partial spans 878 cycles, rounding by half a
    # cycle is within tolerance. The upper bound is always sufficient.
    limit = max(available, ceil(.5 * RATE / (tolerance * frequencies[0])))
    for down in (True, False):
        length = available if down else available+1
        while .75*available <= length <= limit:
            for hz in frequencies:
                exact = hz * length / RATE
                if abs(cycles_for(hz, length)-exact) <= tolerance*exact:
                    continue
                if down:
                    length = min(length-1, floor(floor(exact)*RATE / ((1-tolerance)*hz)))
                else:
                    length = max(length+1, ceil(ceil(exact)*RATE / ((1+tolerance)*hz)))
                break
            else:
                return length
    raise InvalidInstrument("unresolved_tuning")


def loop_for(z):
    """Reserve a one-shot transient and tune every partial to a common period."""
    if z["articulation"] != "sustain":
        return 0, 0
    attack, decay, sustain, _ = z["envelope"]
    ratio, glide = z["sweep"]
    transients = [attack if sustain == 1 else attack + 5*decay]
    if ratio != 1:
        transients.append(4*glide)
    transients.extend(tau*5 for _, _, tau in z["modes"])
    transients.extend(rise + 5*tau for _, _, _, rise, tau in z["noise"])
    # Reserve room for the filter and the transition to periodic reflections.
    earliest = max(LOOP[0], ceil(min(1.5, max(transients))*RATE) + RATE//40)
    available = LOOP[1] - earliest
    frequencies = tuple(hz for hz, _ in partials_for(z))
    require(frequencies, "no_audible_partial")
    if not z["stiffness"]:
        # For a harmonic series, minimising root error also minimises
        # the common detuning. Keep exact periods where possible.
        root = 440 * 2**((z["root"] - 69) / 12)
        longest = int(available * root / RATE)
        candidates = ((n, round(n*RATE/root)) for n in range(longest, ceil(.75*longest)-1, -1))
        _, length = min(candidates, key=lambda pair: abs(pair[0]*RATE/pair[1] - root))
    else:
        length = _period(frequencies, available)
    stop = max(LOOP[1], earliest+length)
    return stop-length, stop


def frames_for(z):
    # Keep the original guard interval. Even frame counts also keep
    # mono 24-bit data on a RIFF word boundary.
    extra = max(0, loop_for(z)[1]-LOOP[1])
    return FRAMES + extra + extra%2


def number(value, low, high):
    return type(value) in (float, int) and low <= value <= high and isfinite(value)


def vector(items, limits):
    require(type(items) is list and len(items) == len(limits) and
            all(number(v, a, b) for v, (a,b) in zip(items, limits)), "invalid_parameter")


def validate(model):
    require(type(model) is dict and set(model) == {"seed", "channels", "zones"}, "unsupported_model")
    require(type(model["seed"]) is int and 0 <= model["seed"] < 2**32, "invalid_seed")
    require(type(model["channels"]) is int and model["channels"] in (1,2), "invalid_channels")
    zones = model["zones"]
    require(type(zones) is list and 1 <= len(zones) <= 128, "invalid_zone_count")
    mapped = bytearray(128*128)
    for z in zones:
        require(type(z) is dict and z.keys() == zone().keys(), "unsupported_zone")
        require(z["articulation"] in ("sustain", "decay"), "invalid_articulation")
        for span in [z["keys"], z["velocities"]]:
            require(type(span) is list and len(span) == 2 and all(type(i) is int for i in span)
                    and 0 <= span[0] <= span[1] <= 127, "invalid_range")
        first, last = z["keys"]
        soft, loud = z["velocities"]
        require(type(z["root"]) is int and first <= z["root"] <= last, "invalid_root")
        for pitch in range(first,last+1):
            start, stop = 128*pitch+soft, 128*pitch+loud+1
            require(not any(mapped[start:stop]), "overlapping_zones")
            mapped[start:stop] = bytes([1])*(stop-start)
        require(number(z["level"], .0001, .92) and number(z["pan"], -1, 1)
                and number(z["width"], 0, 1) and number(z["stiffness"], 0, .01), "invalid_parameter")
        if model["channels"] == 1:
            require(z["pan"] == z["width"] == 0, "mono_space")
        vector(z["envelope"], [(0,.5), (.002,2), (0,1), (.001,1)])
        vector(z["sweep"], [(.125,8), (.001,.5)])
        vector(z["room"], [(0,2), (0,.6)])
        require((z["room"][0] > 0) == (z["room"][1] > 0), "invalid_room")
        require((z["envelope"][2] > 0) == (z["articulation"] == "sustain"), "invalid_sustain")
        partials = z["partials"]
        require(type(partials) is list and len(partials) <= 128 and
                all(number(x, 0, 1) for x in partials), "invalid_partials")
        require(type(z["modes"]) is list and len(z["modes"]) <= 64, "invalid_modes")
        for row in z["modes"]:
            vector(row, [(20,21000), (.00001,1), (.002,2)])
        require(type(z["noise"]) is list and len(z["noise"]) <= 32, "invalid_bands")
        for row in z["noise"]:
            vector(row, [(20,20000), (30,21000), (.00001,1), (0,.5), (.002,2)])
            require(row[0] < row[1], "invalid_band")
        require(any(partials) or z["modes"] or z["noise"], "empty_voice")
        require(z["articulation"] != "sustain" or any(partials), "missing_sustain")
    require(all(mapped), "mapping_gap")


def parameters(model):
    validate(model)
    return json.dumps(model, sort_keys=True, separators=(",",":"), allow_nan=False).encode()


def select(model, key, velocity):
    require(type(key) is type(velocity) is int and 0 <= key <= 127 and 0 <= velocity <= 127,
            "invalid_note")
    for index, z in enumerate(model["zones"]):
        if z["keys"][0] <= key <= z["keys"][1] and z["velocities"][0] <= velocity <= z["velocities"][1]:
            return index
    raise InvalidInstrument("mapping_gap")
