"""Named, independent Logic strips. The Swift writer owns the SMF wire format."""
from collections import defaultdict
from fractions import Fraction as Q
from hashlib import sha256
from io import BytesIO
import json
import subprocess

import mido

from .performance import validate_coverage
from .timeline import insist, tick


def allocate(clock, notes):
    """Split independent controller streams and overlapping retriggers of a key."""
    lanes = []
    streams = defaultdict(list)
    for note in sorted(notes, key=lambda n: (n.start, n.key, n.end)):
        start = tick(clock.quarter(note.start))
        end = max(start+1, tick(clock.quarter(note.end)))
        signature = (note.layer, note.channel, note.controls)
        choices = streams[signature]
        lane = next((candidate for candidate in choices if candidate["ends"].get(note.key, 0) <= start), None)
        if lane is None:
            lane = dict(ends={}, channel=note.channel, controls=note.controls, notes=[])
            choices.append(lane)
            lanes.append(lane)
        lane["notes"].append((note, start, end))
        lane["ends"][note.key] = end
    return lanes


def document(clock, performances, ppq=960):
    insist(ppq in (480, 960), "unsupported_ppq")
    scale = ppq // 480
    last = tick(clock.end)
    final = last
    tracks, mapping = [[]], {}

    def event(at, data):
        return dict(tick=at*scale, bytes=list(data))

    def name_event(name):
        raw = name.encode("ascii")
        insist(len(raw) <= 127, "name_too_long")
        return event(0, [255, 3, len(raw), *raw])

    conductor = tracks[0]
    for q, us in zip(clock.tempo.qs, clock.tempo.us):
        insist(q < clock.end, "tempo_out_of_range")
        conductor.append(event(tick(q), [255, 81, 3, *us.to_bytes(3, "big")]))
    for q, n, d in clock.meters:
        conductor.append(event(tick(q), [255, 88, 4, n, d.bit_length()-1, 24, 8]))
    conductor.sort(key=lambda entry: entry["tick"])
    insist(len(set((e["tick"], e["bytes"][1]) for e in conductor)) == len(conductor),
            "collapsed_conductor")
    for part_number, (part, notes) in enumerate(sorted(performances.items()), 1):
        for index, lane in enumerate(allocate(clock, notes), 1):
            name = f"P{part_number:03d}V{index:03d}"
            events = []
            channel = lane["channel"]
            insist(type(channel) is int and 0 <= channel < 16, "invalid_channel")
            expression = 127
            end = max(last, max(lane["ends"].values()))
            final = max(final, end)
            initial = False
            for point in sorted(lane["controls"], key=lambda p: (p.frame, p.order)):
                at = tick(clock.quarter(point.frame))
                number, value = point.number, point.value
                if number == -1:
                    insist(-8192 <= value < 8192, "invalid_bend")
                    unsigned = value + 8192
                    wire = [224 | channel, unsigned & 127, unsigned >> 7]
                else:
                    insist(0 <= number < 120 and 0 <= value < 128, "invalid_controller")
                    wire = [176 | channel, number, value]
                    if number == 11:
                        expression = value
                        initial |= at == 0
                events.append((at, point.order, wire))
            if not initial:
                events.insert(0, (0, -2, [176 | channel, 11, 127]))
            for note, start, stop in lane["notes"]:
                insist(note.uid not in mapping and (not note.zero_off or note.release == 0),
                        "invalid_identity", event=note.uid)
                # Keep source ordinals across event types. For generated notes
                # use release, controls, attack. The final expression comes last.
                attack = note.attack_order if note.attack_order is not None else float("inf")
                release = note.release_order if note.release_order is not None else -1
                events.extend([(start, attack, [144 | channel, note.key, note.velocity]),
                               (stop, release, [(144 if note.zero_off else 128) | channel, note.key, note.release])])
                mapping[note.uid] = dict(part=part, track=name, slot=len(tracks), channel=channel+1,
                                         key=note.key, start=start*scale, end=stop*scale,
                                         parent=note.parent or note.uid, layer=note.layer,
                                         confidence=note.confidence, origin=note.origin,
                                         witnesses=list(note.witnesses))
            events.append((end, float("inf"), [176 | channel, 11, expression]))
            track = [name_event(name)]
            track.extend(event(at, data) for at, _, data in sorted(events, key=lambda row: row[:2]))
            track.append(event(end, [255, 47, 0]))
            tracks.append(track)
    conductor.append(event(final, [255, 47, 0]))
    insist(len(tracks) > 1, "empty_score")
    return dict(format=1, ticksPerQuarter=ppq, tracks=tracks), mapping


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


def inspect_song(data):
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
    return dict(format=song.type, ticksPerQuarter=song.ticks_per_beat, tracks=tracks)


def split_layout(document):
    """Separate shared metadata while retaining the original zero-based file slots."""
    lanes = document["tracks"]
    insist(document["format"] in (0, 1) and lanes and (document["format"] or len(lanes) == 1),
            "changed_layout")
    conductor, music = [], {}
    for slot, events in enumerate(lanes):
        insist(events and events[-1]["bytes"] == [255,47,0], "invalid_smf")
        # A program, controller or opaque message cannot hide inside a conductor.
        # The first type-1 chunk can carry the sequence title. A separate
        # named rest is a real lane even without an instrument-name event.
        named_rest = (slot > 0 and any(e["bytes"][:2] == [255,3] for e in events)
                      and all(e["bytes"][:2] in ([255,3], [255,47]) for e in events))
        if not named_rest and all(e["bytes"][0] == 255 and e["bytes"][1] != 4 for e in events):
            conductor.extend(events[:-1])
            continue
        track = []
        for event in events:
            data = event["bytes"]
            if data[0] == 255 and data[1] in (6, 81, 84, 88, 89):
                conductor.append(event)
            else:
                track.append(event)
        music[slot] = track
    conductor.sort(key=lambda e: e["tick"])
    return conductor, music


def _comparison_tracks(document):
    conductor, music = split_layout(document)
    # A single chunk has one end marker for both the part and the conductor.
    end = max(track[-1]["tick"] for track in document["tracks"])
    conductor.append(dict(tick=end, bytes=[255,47,0]))
    return [conductor, *music.values()]


def compare_export(expected, actual):
    """Report a changed event, voice, duplicate count or displacement over one output tick."""
    a, b = expected["ticksPerQuarter"], actual["ticksPerQuarter"]
    left_tracks, right_tracks = expected["tracks"], actual["tracks"]
    if expected["format"] != 1 or actual["format"] != 1 or len(left_tracks) != len(right_tracks):
        left_tracks, right_tracks = map(_comparison_tracks, (expected, actual))
    insist(a > 0 and b > 0 and len(left_tracks) == len(right_tracks), "changed_layout")
    worst = Q(0)
    for lane, (left, right) in enumerate(zip(left_tracks, right_tracks)):
        insist(len(left) == len(right), "changed_event_count", lane=lane)
        for index, (wanted, found) in enumerate(zip(left, right)):
            before, after = wanted["bytes"], found["bytes"]
            if before[:3] == [255, 88, 4] and after[:3] == before[:3]:
                insist(len(before) == len(after) == 7, "changed_event", lane=lane, event=index)
                before, after = before[:5] + before[6:], after[:5] + after[6:]
            insist(before == after, "changed_event", lane=lane, event=index)
            error = abs(Q(wanted["tick"] * b, a) - found["tick"])
            insist(error <= 1, "event_displaced", lane=lane, event=index, ticks=str(error))
            worst = max(worst, error)
    return worst


def export_score(tool, clock, epoch, required, evidence, performances):
    coverage = validate_coverage(clock, epoch, required, evidence, performances)
    score, voices = document(clock, performances)
    result = subprocess.run([tool, "encode"], input=json.dumps(score).encode(),
                            capture_output=True, check=True, timeout=120)
    decoded = inspect_song(result.stdout)
    insist(score == decoded, "independent_parse_failed")
    return result.stdout, dict(epoch=epoch, timeline=clock.manifest(), coverage=coverage, voices=voices,
                               ppq=960, complete=True, diagnostics=[], sha256=sha256(result.stdout).hexdigest())
