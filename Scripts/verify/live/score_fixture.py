"""Generate an original two-part SMF and validate the note deltas exported by Logic."""
from fractions import Fraction
from io import BytesIO
from pathlib import Path
import struct


# Stable protocol values shared with the capture driver.
FIRST = "first"
REPEAT = "repeat"
PITCH = "pitch"
TIMING = "timing"
VELOCITY = "velocity"
INSTRUMENT = "instrument"
MUTE = "mute"
EDITS = (PITCH, TIMING, VELOCITY, INSTRUMENT, MUTE)
STAGES = (FIRST, REPEAT, *EDITS)


def vlq(value):
    assert 0 <= value < 1 << 28
    groups = [value & 127]
    while value > 127:
        value >>= 7
        groups.append(128 | (value & 127))
    return bytes(reversed(groups))


def track(events):
    body = bytearray()
    previous = 0
    for tick, data in events:
        body += vlq(tick - previous) + data
        previous = tick
    body += b"\x00\xff\x2f\x00"
    return b"MTrk" + struct.pack(">I", len(body)) + body


def part(name, notes, start_bar, end_bar, channel):
    events = [(0, b"\xff\x03" + vlq(len(name)) + name),
              (start_bar * 3840, bytes([176 + channel, 11, 110]))]
    for start, key, velocity, length in notes:
        events.extend([(start, bytes([144 + channel, key, velocity])),
                       (start + length, bytes([128 + channel, key, 0]))])
    events.append((end_bar * 3840 - 2, bytes([176 + channel, 11, 110])))
    return track(events)


def generate(path):
    # At 125 BPM, 60 ticks at 960 PPQ are exactly 30 ms.
    conductor = track([(0, b"\xff\x51\x03" + (480000).to_bytes(3, "big")),
                       (0, b"\xff\x58\x04\x04\x02\x18\x08")])
    # The importer coalesces same-channel tracks. Keep the two channels distinct.
    # All lead events occupy just bar 2. Muting that strip removes one bar.
    # The bass covers the session from its first tick to the end of bar 4.
    lead = part(b"QA1750Lead", [(4320, 69, 96, 1440)], 1, 2, 0)
    bass = part(b"QA1750Bass", [(480, 43, 82, 1080), (2160, 48, 88, 960),
                               (8160, 45, 92, 1200), (10080, 48, 80, 960)], 0, 4, 1)
    with Path(path).open("xb") as stream:
        stream.write(struct.pack(">4sIHHH", b"MThd", 6, 1, 3, 960) + conductor + lead + bass)


def verify_midi(path, change, *, exported=False):
    """Independent qualification parser, used only with generated exports."""
    import mido
    data = path if isinstance(path, bytes) else Path(path).read_bytes()
    document = mido.MidiFile(file=BytesIO(data))
    if document.ticks_per_beat != (480 if exported else 960):
        raise ValueError("unexpected MIDI resolution")
    scale = Fraction(960, document.ticks_per_beat)
    sounding = {}
    tempo = set()
    metre = set()
    for lane in document.tracks:
        active = {}
        tick = 0
        notes = []
        expression = []
        channels = set()
        for event in lane:
            tick += event.time
            frame = tick * scale
            if event.type == "control_change" and event.control == 11:
                expression.append((frame, event.value, event.channel))
            elif event.type == "set_tempo":
                tempo.add((frame, event.tempo))
            elif event.type == "time_signature":
                metre.add((frame, event.numerator, event.denominator))
            elif event.type == "note_on" and event.velocity:
                channels.add(event.channel)
                key = event.channel, event.note
                if key in active:
                    raise ValueError("duplicate Note On")
                active[key] = (frame, event.velocity)
            elif event.type in ("note_off", "note_on"):
                key = event.channel, event.note
                if key not in active:
                    raise ValueError("unmatched MIDI release")
                start, velocity = active.pop(key)
                notes.append((start, event.note, velocity, frame - start))
        if active:
            raise ValueError("hanging note")
        if notes or expression:
            if lane.name not in ("QA1750Lead", "QA1750Bass") or lane.name in sounding:
                raise ValueError("part assignment changed")
            lead = lane.name == "QA1750Lead"
            if exported:
                lead_patch = "Solid Soul Electric Bass" if change == INSTRUMENT else "Studio Grand"
                names = [message.name for message in lane if message.type == "instrument_name"]
                if names != [lead_patch if lead else "Epic Cloud Formation"]:
                    raise ValueError("instrument assignment changed")
            first, end = (3840, 7680) if lead else (0, 15360)
            if len(channels) != 1 or (not exported and channels != {0 if lead else 1}):
                raise ValueError("part channel changed")
            channel, = channels
            if any(cc != channel for _, _, cc in expression):
                raise ValueError("expression channel changed")
            if expression != [(first, 110, channel), (end - 2, 110, channel)]:
                raise ValueError("part boundaries changed")
            sounding[lane.name] = sorted(notes)
    if tempo != {(0, 480000)} or metre != {(0, 4, 4)}:
        raise ValueError("unexpected tempo map")
    expected = {
        "QA1750Bass": [(480, 43, 82, 1080), (2160, 48, 88, 960),
                       (8160, 45, 92, 1200), (10080, 48, 80, 960)],
        "QA1750Lead": [(4380 if change == TIMING else 4320, 70 if change == PITCH else 69,
                       76 if change == VELOCITY else 96, 1440)],
    }
    if sounding != expected:
        raise ValueError("unexpected note export by lane")
    return sounding
