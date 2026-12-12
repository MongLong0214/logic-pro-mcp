"""Read the absolute wire times even when a MIDI decoder loses a delta."""
from io import BytesIO

import mido

from . import insist


def _wire_track(chunk, messages):
    """Keep SMF deltas independently of Mido's unknown-meta time field."""
    pos = tick_sum = 0
    status = None

    def vlq():
        nonlocal pos
        value = 0
        for _ in range(4):
            insist(pos < len(chunk), "invalid_smf")
            byte = chunk[pos]
            pos += 1
            value = (value << 7) | (byte & 127)
            if byte < 128:
                return value
        insist(False, "invalid_smf")

    for msg in messages:
        delta = vlq()
        insist(msg.type == "unknown_meta" or delta == msg.time, "invalid_smf")
        tick_sum += delta
        insist(pos < len(chunk), "invalid_smf")
        start = pos
        if chunk[pos] >= 128:
            status = chunk[pos]
            pos += 1
        insist(status is not None, "invalid_smf")
        if status in (240, 247, 255):
            pos += int(status == 255)
            length = vlq()
            pos += length
            raw = list(chunk[start:pos])
            status = None
        else:
            insist(128 <= status < 240, "invalid_smf")
            length = 1 if 192 <= status < 224 else 2
            raw = [status, *chunk[pos:pos+length]]
            pos += length
        insist(pos <= len(chunk), "invalid_smf")
        if not msg.is_meta and msg.type != "sysex":
            insist(raw == msg.bytes(), "invalid_smf")
        yield dict(tick=tick_sum, bytes=raw)
    insist(pos == len(chunk), "invalid_smf")


def read_song(data):
    """Cross-check the message stream and retain absolute wire times."""
    stream = BytesIO(data)
    song = mido.MidiFile(file=stream)
    insist(stream.tell() == len(data) and song.type in (0, 1) and song.ticks_per_beat > 0
            and song.tracks and (song.type or len(song.tracks) == 1), "invalid_smf")
    tracks = []
    pos = 8 + int.from_bytes(data[4:8], "big")
    for lane in song.tracks:
        insist(data[pos:pos+4] == b"MTrk", "invalid_smf")
        stop = pos + 8 + int.from_bytes(data[pos+4:pos+8], "big")
        insist(stop <= len(data), "invalid_smf")
        tracks.append(list(_wire_track(memoryview(data)[pos+8:stop], lane)))
        pos = stop
    insist(pos == len(data), "invalid_smf")
    return song, dict(format=song.type, ticksPerQuarter=song.ticks_per_beat, tracks=tracks)


def inspect_song(data):
    return read_song(data)[1]


def source_tracks(source):
    """A decoded unknown event alone has lost its delta. Require the original bytes."""
    if isinstance(source, (bytes, bytearray, memoryview)):
        song, raw = read_song(bytes(source))
        tracks = [[(event["tick"], msg) for event, msg in zip(events, lane)]
                  for events, lane in zip(raw["tracks"], song.tracks)]
        return song.ticks_per_beat, tracks

    insist(source.type in (0, 1) and source.ticks_per_beat > 0, "unsupported_clock")
    tracks = []
    for lane in source.tracks:
        at = 0
        events = []
        for message in lane:
            insist(message.type != "unknown_meta", "raw_smf_required")
            insist(type(message.time) is int and message.time >= 0, "invalid_smf")
            at += message.time
            events.append((at, message))
        tracks.append(events)
    return source.ticks_per_beat, tracks


def payload(raw):
    """Parse the length before accessing fields of a meta event."""
    size = 0
    for index in range(2, min(len(raw), 6)):
        byte = raw[index]
        size = (size << 7) | (byte & 127)
        if byte < 128:
            insist(size == len(raw) - index - 1, "invalid_smf")
            return raw[index+1:]
    insist(False, "invalid_smf")


def conductor_value(raw):
    data = payload(raw)
    if raw[1] == 81:
        insist(len(data) == 3 and any(data), "invalid_tempo")
        return data
    insist(raw[1] == 88 and len(data) == 4 and data[0] and data[1] <= 7, "invalid_meter")
    # Ignore only MIDI clocks per metronome click.
    return [data[0], data[1], data[3]]
