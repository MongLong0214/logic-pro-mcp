#!/usr/bin/env python3
"""Logic 13, no documents open. Run under LIVE.lock with a fresh output directory."""
import argparse
from contextlib import ExitStack, contextmanager, nullcontext
import json
import os
import plistlib
from itertools import zip_longest
import re
import shutil
import signal
import struct
import subprocess
import traceback
from uuid import UUID
import threading
import time
from pathlib import Path

from probe_1516 import bring_typist, pump_events, typist_state
from recipe_runner import logic_major, HERE, TABLE, LEDGER, fixture_files, sha256, FIXTURE, Live, RowTiming, TYPIST, read_table, smf, tone

POINTS = """
transport.play transport.stop transport.toggle_cycle transport.toggle_metronome
tracks.mute tracks.solo tracks.arm tracks.arm_only tracks.select
mixer.set_volume mixer.set_pan transport.goto_position navigate.goto_bar navigate.goto_marker
transport.record plugins.get_inventory plugins.get_param_verified plugins.set_param_verified
plugins.set_bypass_verified plugins.plan_parameter_changes plugins.set_eq_band_verified
plugins.get_channel_eq_state_verified mixer.set_send_level_verified
logic://transport/state logic://mixer logic://mixer/0
tracks.list_library tracks.scan_library tracks.scan_plugin_presets
""".split()


OFFLINE = {
    "project.offline_edit": [dict(field="track_name", channel="Audio 1", value="Back1906")],
    "file.track_color": [dict(field="track_color", channel="Audio 1", value=12)],
    "file.input": [dict(field="input", channel="Audio 1", value="none")],
    "file.send_add": [dict(field="send_add", channel="Audio 1", value=1)],
    "file.send_level": [dict(field="send_level", channel="Audio 1", slot=1, value=0)],
    "file.send_mode": [dict(field="send_mode", channel="Audio 1", slot=1, value="pre fader")],
    "file.send_destination": [dict(field="send_destination", channel="Audio 1", slot=1, value=2)],
    "file.send_remove": [dict(field="send_remove", channel="Audio 1", slot=1)],
    "file.output": [dict(field="output", channel="Audio 1", value="Bus 1")],
    "file.third_send": [dict(field="send_add", channel="Audio 1", value=i) for i in (1, 2, 3)],
    "file.summing": [dict(field="track_stack", stack="summing", members=["Audio 1", "Audio 2"], value="Drums")],
    "file.save_as": [],
    "file.session_repair": [],
    "file.offline_read": [],
    "file.export_midi": [],
    "file.new": [],
    "file.sort": [dict(field="track_sort", channel="Audio 2", before="Audio 1")],
    "file.create_audio": [dict(field="track_create", after="Audio 1", value="audio", name="Back1906")],
    "file.create_instrument": [dict(field="track_create", after="Audio 1", value="instrument", name="Back1906")],
    "file.create_external_midi": [dict(field="track_create", after="Audio 1", value="external_midi", name="Back1906")],
    "file.create_drummer": [dict(field="track_create", after="Audio 1", value="drummer", name="Back1906")],
    "file.plugin_insert": [dict(field="plugin_insert", channel="Audio 1", value="Compressor")],
    "file.plugin_remove": [dict(field="plugin_remove", channel="Audio 1", slot=1)],
    "file.instrument": [dict(field="instrument", channel="Inst 1", value="Piano", donor_channel="Inst 2", donor_slot=1)],
    "file.tempo": [dict(field="tempo", value=113)],
    "file.marker_create": [dict(field="marker_create", tick=42240, value="Back1906")],
    "file.marker_name": [dict(field="marker_name", marker="#1", value="Back1906")],
    "file.marker_delete": [dict(field="marker_delete", marker="#1")],
    "file.region_name": [dict(field="region_name", region="#1", value="Back1906")],
    "file.region_tick": [dict(field="region_tick", region="#1", value=53760)],
    "file.region_duplicate": [dict(field="region_duplicate", region="#1", value=53760)],
    "file.quantize": [dict(field="quantize", region="#1", value=1200)],
    "file.record_sequence": [dict(field="import_midi", region="#1")],
    "file.import_midi": [dict(field="import_midi", region="#1", tick=53760)],
    "file.track_delete": [dict(field="track_delete", channel="Inst 1")],
}


BATCHES = {"files": list(OFFLINE), "controls": POINTS[:15], "plugins": POINTS[15:26], "disk": POINTS[26:]}


WATCH_ROWS = {"file.send_remove", "file.create_external_midi"}


def file_part(part):
    points = list(OFFLINE)
    split = (len(points) + 1) // 2
    return points[:split] if part == "1/2" else points[split:]


def pidkey():
    # The original paired measurements, without posting keys during qualification.
    root = Path.home() / ".hermes/cache/logic-cto/pidkey"
    for file, line in (("run.log", "RESULT PIDKEY FAIL cycle_c=0->0 front=com.apple.finder mixer_x=1->1 front=com.apple.finder"),
                       ("run-control.log", "RESULT PIDKEY-CONTROL PASS cycle_c=0->1 front=com.apple.logic10 mixer_x=1->0 front=com.apple.logic10")):
        if line not in (root / file).read_text().splitlines():
            raise ValueError(f"missing paired PIDKEY evidence in {file}")


class BudgetExpired(SystemExit):
    pass


def run_identity(it):
    app = it.AppKit.NSRunningApplication.runningApplicationWithProcessIdentifier_(it.L.logic_pid())
    info = plistlib.loads((Path(app.bundleURL().path()) / "Contents/Info.plist").read_bytes())
    readers = [__file__, TABLE, LEDGER, HERE / "recipe_runner.py", HERE / "logic_live_ax.py",
               HERE / "probe_1516.py", HERE / "probe_1921.py", HERE / "probe_slot_kinds.py"]
    return dict(binary=sha256(it.binary), build=info["CFBundleVersion"], language=it.locale(),
                readers=list(map(sha256, readers)), fixture=[list(pair) for pair in fixture_files(FIXTURE)])


def resume_passes(results, previous, identity):
    if identity and previous.get("identity") == identity:
        passed = previous.get("passed")
        if isinstance(passed, list) and all(isinstance(k, str) and k in results for k in passed):
            results.update(dict.fromkeys(passed, ""))


def layout_changes(reply):
    expected = reply.get("expected", {}).get("send_layout")
    for round_ in reply.get("rounds", []):
        saved = round_.get("readback", {}).get("send_layout")
        if expected and saved and saved != expected:
            return [(a, b) for a, b in zip_longest(expected.split("|"), saved.split("|")) if a != b]
    return []


def records(project, with_slot=False):
    data = (project / "Alternatives/000/ProjectData").read_bytes()
    if int.from_bytes(data[4:6], "little") != 2514 or len(data) != 24 + int.from_bytes(data[16:20], "little"):
        raise ValueError("unexpected Logic file")
    pos = 24
    while pos < len(data):
        tag, owner, key, size = struct.unpack_from("<4s10xH2xH8xI", data, pos)
        pos += 36
        if pos + size > len(data):
            raise ValueError("truncated record")
        record = tag, owner, key, data[pos:pos+size]
        yield record + (struct.unpack_from("<H", data, pos-26)[0],) if with_slot else record
        pos += size


def word(p, offset):
    return struct.unpack_from("<I", p, offset)[0]


def mixer_layout(project):
    rows = list(records(project))
    strips = []
    for tag, owner, key, body in rows:
        if tag != b"OCuA" or key != 65535 or len(body) < 201:
            continue
        count, base = struct.unpack_from("<HH", body, 26)
        keys = [(k, len(p)) for t, o, k, p in rows if t == b"UCuA" and o == owner and k != 65535]
        if count or keys:
            strips.append(dict(owner=owner, label=body[60:92].split(b"\0")[0].decode(errors="replace").strip(),
                               base=base, keys=keys, flags=list(struct.unpack_from(f"<{count}I", body, 132))))
    return strips


def sequences(project):
    notes, positions, markers, texts, tempos = {}, [], [], {}, []
    for tag, _, _, p, slot in records(project, with_slot=True):
        if tag == b"qeSM":
            name = p[18:18+struct.unpack_from("<H", p, 16)[0]].decode()
            seq = slot
        if tag == b"qSxT":
            texts[slot] = p[98:]
        if tag != b"qSvE":
            continue
        for off in range(0, len(p)-15, 16):
            if p[off+7] & 128:
                continue
            kind = struct.unpack_from("<H", p, off)[0]
            if kind == 241:
                break
            tick = word(p, off+4)
            if kind == 32 and off+48 <= len(p):
                positions.append((word(p, off+32), tick+3840, struct.unpack_from("<H", p, off+16)[0]))
            if kind & 240 == 144 and off+32 <= len(p) and p[off+23] == 137:
                notes.setdefault(seq, (name, []))[1].append((tick, p[off+12], p[off+11], word(p, off+28)))
            if kind == 18 and off+32 <= len(p):
                markers.append((tick, word(p, off+16)))
            if kind == 96 and off+32 <= len(p):
                tempos.append((tick, word(p, off+16)/10000))
    midi = sorted((start, obj, *notes[slot]) for slot, start, obj in positions if slot in notes)
    return midi, [(tick, texts[slot]) for tick, slot in markers], tempos


def inserts(project, label):
    rows = list(records(project))
    (owner, strip), = [(o, p) for t, o, _, p in rows if t == b"OCuA" and len(p) >= 201
                       and p[60:92].split(b"\0")[0].strip() == label.encode() and p[24:26] == b"\1\1"]
    base = strip[28]
    return [p for t, o, k, p in rows if o == owner and t == b"UCuA" and len(p) >= 136
            and p[4:6] == b"\1\0" and k == base + p[6]]


def slot_name(p):
    return p[120:132].split(b"\0")[0].decode()


def piano(project):
    # The instrument payload and patch record are separate from the Arrange name.
    slots = inserts(project, "Inst 1")
    owner, = [o for t, o, _, p in records(project) if t == b"OCuA" and p[60:68] == b" Inst 1\0"]
    return (slots and slot_name(slots[0]) == "Piano" and b"Studio Grand" in slots[0]
            and any(t == b"UCuA" and o == owner and p[4:6] == b"\5\0" and p[16:28] == b"Studio Grand"
                    for t, o, _, p in records(project)))


def check_sequence(project, point):
    old, markers, tempo = sequences(FIXTURE)
    new, current, bpm = sequences(project)
    if point in ("file.save_as", "file.new"):
        return bool(old and markers and tempo) and (old, markers, tempo) == (new, current, bpm)
    if point == "file.tempo":
        return bpm == [(tempo[0][0], 113)] and bpm != tempo
    if point == "file.marker_delete":
        return current == markers[1:]
    if point.startswith("file.marker_"):
        marked = [tick for tick, text in current if b"Back1906" in text]
        return (marked == [42240] and len(current) == len(markers)+1 if point.endswith("create")
                else marked == [markers[0][0]] and len(current) == len(markers))
    (start, obj, name, events), = old
    if point == "file.region_name":
        return new == [(start, obj, "Back1906", events)]
    if point == "file.region_tick":
        return new == [(53760, obj, name, events)]
    if point == "file.region_duplicate":
        return len(new) == 2 and new[0] == old[0] and new[1][:2] == (53760, obj) and new[1][3] == events
    if point == "file.record_sequence":
        return new == [(start, obj, name, [(38400, 60, 100, 960)])] and new != old
    if point == "file.import_midi":
        return len(new) == 2 and new[0] == old[0] and new[1][:2] == (53760, obj) and new[1][3] == [(38400, 60, 100, 960)]
    if point == "file.quantize":
        expected = [((tick+600)//1200*1200, *rest) for tick, *rest in events]
        return events != expected and new == [(start, obj, name, expected)]
    raise ValueError(point)


def marker_name(raw):
    raw = raw.split(b"\0", 1)[0]
    if not raw.startswith(b"{\\rtf"):
        return raw.decode()
    from AppKit import NSAttributedString
    from Foundation import NSData
    text, _ = NSAttributedString.alloc().initWithRTF_documentAttributes_(NSData.dataWithBytes_length_(raw, len(raw)), None)
    return str(text.string()).strip()


def check_read(project, point, reply, out):
    data = sequences(project)
    if data != sequences(FIXTURE):
        return False
    regions, markers, tempos = data
    (start, obj, name, events), = regions
    if point == "file.export_midi":
        return bool(events) and smf(out / "offline.mid") == sorted(
            [round((tick-38400)/960, 3), pitch, velocity, round(length/960, 3)]
            for tick, pitch, velocity, length in events)
    report = reply["project"]
    region, = report["regions"]
    track, = report["midi_regions"]
    return (region["name"] == track["region"] == name and region["start_tick"] == start
            and region["track_object"] == obj and len(report["channels"]) == sum(
                t == b"OCuA" and len(p) >= 201 and p[24:26] == b"\1\1" for t, _, _, p in records(project))
            and report["tempo"]["bpm"] == tempos[0][1]
            and [(t["tick"], t["bpm"]) for t in report["tempo_map"]] == tempos
            and markers and [(m["tick"], m["name"]) for m in report["markers"]]
            == [(t, marker_name(raw)) for t, raw in markers]
            and [(n["tick"], n["pitch"], n["velocity"], n["length"]) for n in track["notes"]] == events)


def drummer_refusal(reply):
    return (reply.get("state") == "C" and reply.get("error") == "invalid_params"
            and reply.get("success") is False and reply.get("verified") is False
            and reply.get("write_attempted") is False
            and reply.get("hint") == "Session Player kit and generated region need Logic; use tracks.create_drummer in open Logic")


def saved_kind(rows, index, kind):
    # Logic 13.0 (7801). Resolve the new Arrange row, never a similarly named peer.
    track = [p for t, _, _, p in rows if t == b"karT" and len(p) >= 52 and p[51]][index]
    def objects(number):
        return [p for t, _, _, p in rows if t == b"ivnE" and len(p) > 176 and word(p, 16) == number]
    obj, = objects(word(track, 8))
    if kind == "external_midi":
        if len(obj) < 244 or word(obj, 0) != 468 or obj[-84:-82] != b"\0\0":
            return False
        parents = objects(word(obj, len(obj) - 6))
        return len(parents) == 1 and word(parents[0], 0) == 496
    strips = [p for t, _, _, p in rows if t == b"OCuA" and len(p) >= 201 and p[-48:-32] == obj[-16:]]
    if len(strips) != 1:
        return False
    strip = strips[0]
    prefix = b"Audio " if kind == "audio" else b"Inst "
    if strip[24:26] != b"\1\1" or not strip[60:92].strip().startswith(prefix):
        return False
    if kind != "drummer":
        return kind in ("audio", "instrument")
    uid = str(UUID(bytes=bytes(track[24:40]))).upper()
    return any(json.loads(p[36:]).get("genInstDrummerBaseModel.state", {})
               .get("drummerModelTrackStates", {}).get(uid, {}).get("selectedCharacterIdentifier")
               for t, _, _, p in rows if t == b"MneG" and p[36:].startswith(b'{"genInstDrummerBaseModel.state"'))


def saved(project, point):
    """Read Logic's saved records independently of the server's edit report."""
    rows = list(records(project))
    def strip(name):
        row, = [(owner, p) for tag, owner, key, p in rows if tag == b"OCuA" and key == 65535 and len(p) >= 201
                and p[60:92].split(b"\0")[0].strip() == name.encode()]
        return row
    def track(channel):
        body, = [p for tag, _, _, p in rows if tag == b"ivnE" and len(p) >= 176 and p[-16:] == channel[-48:-32]]
        return body[160:160+int.from_bytes(body[158:160], "little")].decode(), body[155]
    owner, audio = strip("Audio 1")
    if point.startswith("file.create_"):
        kind = point.removeprefix("file.create_")
        prefix = {"audio": b"Audio ", "instrument": b"Inst "}.get(kind)
        if kind == "external_midi":
            new = [p for t, _, _, p in rows if t == b"karT" and len(p) >= 52 and p[51]][1]
            obj, = [p for t, _, _, p in rows if t == b"ivnE" and word(p, 16) == word(new, 8)]
            device, = [p for t, _, _, p in rows if t == b"ivnE" and word(p, 16) == word(obj, len(obj)-6)]
            return (saved_kind(rows, 1, kind) and obj[158:168] == b"\x08\x00Back1906"
                    and device[158:181] == b"\x15\x00Logic Pro Virtual Out")
        if not prefix:
            return saved_kind(rows, 1, kind) and sum(
                t == b"ivnE" and body[160:168] == b"Back1906" for t, _, _, body in rows) == 1
        return any(t == b"OCuA" and len(p) >= 201 and p[24:26] == b"\1\1" and p[60:92].strip().startswith(prefix)
                   and any(tag == b"ivnE" and body[-16:] == p[-48:-32] and body[160:168] == b"Back1906"
                           for tag, _, _, body in rows) for t, _, _, p in rows)
    if point == "file.sort":
        ids = [word(p, 8) for t, _, _, p in rows if t == b"karT" and len(p) > 51 and p[51] != 0]
        return ids[:4] == [92, 88, 96, 232]
    if point == "file.instrument":
        return slot_name(inserts(project, "Inst 1")[0]) == "Piano"
    if point.startswith("file.plugin_"):
        names = list(map(slot_name, inserts(project, "Audio 1")))
        return names == (["Channel EQ", "Compressor"] if point.endswith("insert") else [])
    if point == "file.input":
        return audio[-16:] == bytes(16)
    if point.startswith("file.send_"):
        sends = [(key, p) for tag, o, key, p in rows if tag == b"UCuA" and o == owner and len(p) == 76]
        if point == "file.send_remove":
            return not sends and word(audio, 132) == 0
        (key, send), = sends
        bus = strip("Bus 2" if point.endswith("destination") else "Bus 1")[1][-48:-32]
        return (key == 0 and any(bus) and send[60:] == bus and word(audio, 132) == 1
                and (point != "file.send_level" or (send[17] == 90 and word(send, 24) == (90 << 24) + 256))
                and (point != "file.send_mode" or (send[16], send[18]) == (0, 1)))
    if point not in ("file.session_repair", "file.track_delete", "project.offline_edit", "file.track_color", "file.output", "file.summing", "file.third_send"):
        return check_sequence(project, point)
    if point == "file.track_delete":
        # The measured instrument deletion retains the channel, its instrument,
        # and its Mixer row, while removing only its Arrange row.
        channel = strip("Inst 1")[1]
        obj, = [word(p, 16) for t, _, _, p in rows if t == b"ivnE" and p[-16:] == channel[-48:-32]]
        return (obj == 96 and [p[51] for t, _, _, p in rows if t == b"karT" and len(p)>51 and word(p, 8) == obj] == [0]
                and list(map(slot_name, inserts(project, "Inst 1"))) == list(map(slot_name, inserts(FIXTURE, "Inst 1"))))
    if point in ("project.offline_edit", "file.session_repair"):
        return track(audio)[0] == "Back1906"
    if point == "file.track_color":
        return track(audio)[1] == 12
    output = strip("Output 1-2")[1][-48:-32]
    buses = []
    for i in range(1, 4 if point == "file.third_send" else 2):
        aux = strip(f"Aux {i}")[1]
        bus = strip(f"Bus {i}")[1][-48:-32]
        if not any(bus) or bus in buses or aux[24:26] != bytes([1, 1]) or aux[-16:] != bus or aux[-32:-16] != output:
            return False
        if aux[85] != 90 or word(aux, 116) != 90 << 24:
            return False
        buses.append(bus)
    if point == "file.output":
        return audio[-32:-16] == buses[0]
    if point == "file.summing":
        return audio[-32:-16] == strip("Audio 2")[1][-32:-16] == buses[0] and track(aux)[0] == "Drums"
    slots = [(key, p) for tag, o, key, p in rows if tag == b"UCuA" and o == owner]
    counts = [p[60] for tag, _, _, p in rows if tag == b"nCuA" and len(p) > 132]
    flags = [word(audio, offset) for offset in range(132, 152, 4)]
    return (counts == [4] and flags == [1, 1, 1, 0, 1] and all(p[28:30] == bytes([4, 0]) for tag, _, _, p in rows if tag == b"OCuA" and len(p) >= 201)
            and [(k, p[60:]) for k, p in slots if len(p) == 76] == list(enumerate(buses))
            and [(k, len(p)) for k, p in slots if k == 4] == [(4, 432)])


def db(text):
    if text.strip().replace("−", "-") == "-∞":
        return float("-inf")
    match = re.fullmatch(r"([+-]?\d+(?:[.,]\d+)?)\s*(?:dB)?", text.strip().replace("−", "-"), re.I)
    if not match:
        raise ValueError(f"unknown level {text!r}")
    return float(match.group(1).replace(",", "."))


def level(text):
    clean = str(text).replace("−", "-").replace(",", ".").replace("dB", "").strip()
    return float("-inf") if clean in ("-oo", "-∞") else float(clean)


def fresh(item, key):
    field = item.get(key)
    if (not isinstance(field, dict) or field.get("stale") is not False
            or field.get("age_ms", -1) < 0 or field.get("value") is None):
        raise ValueError(f"missing or stale {key}")
    return field["value"]


def resource_echo(reply):
    echo = reply.get("osc_echo")
    if not isinstance(echo, dict):
        raise ValueError(f"no osc_echo, source={reply.get('data_source', reply.get('source'))}, "
                         f"MCU age_ms={reply.get('mcu_last_feedback_age_ms')}")
    return echo


def current_poll(reply, source):
    age = reply.get("cache_age_sec")
    return (isinstance(age, (float, int)) and 0 <= age <= 5 and not reply.get("ax_occluded")
            and reply.get("data_source", reply.get("source")) == source)


def transport_matches(before, after, reply):
    if before != after or not current_poll(reply, "ax_live") or reply["data"]["state"]["isPlaying"] is not after:
        return False
    return "osc_echo" not in reply or fresh(resource_echo(reply), "playing") is after


def mixer_matches(before, after, reply, indexed):
    if "osc_echo" not in reply:
        if reply.get("data_source") == "cache_stale":
            resource_echo(reply)
        if before != after or not current_poll(reply, "ax_poll"):
            return False
        name, index, volume, pan, sends = after
        rows = [reply["strip"]] if indexed else reply["strips"]
        strip, = [row for row in rows if row.get("trackIndex") == index and row.get("name") == name]
        occupied = [slot for slot in strip["send_slots"] if slot["state"].startswith("occupied_")]
        return (bool(name) and level(strip["level_db"]) == volume and strip["pan"] == pan / (64 if pan < 0 else 63)
                and len(occupied) == len(sends) == 1 and level(occupied[0]["level_db"]) == sends[0])
    echo = resource_echo(reply)
    item = echo["strip"] if indexed else echo["selected_strip"]
    name, index, volume, pan, sends = after
    return (before == after and name and fresh(item, "name") == name
            and fresh(item, "track_number") == index + 1
            and level(fresh(item, "volume_display")) == volume
            and level(fresh(item, "pan_display")) == pan
            and len(sends) == len(item["sends"]) == 1 and item["sends"][0]["ordinal"] == 0
            and level(fresh(item["sends"][0], "level_display")) == sends[0])


def error_frame(exc):
    frames = traceback.extract_tb(exc.__traceback__)
    if isinstance(exc, (KeyboardInterrupt, SystemExit)):
        return next((f for f in reversed(frames) if Path(f.filename).name == "probe_1906.py"
                     and f.name != "stop"), frames[-1])
    return frames[-1]


def receipt_gap(log, start, previous, expected):
    """The text view timestamps edits independently of HID sender completion."""
    if not log.exists():
        return None
    samples = []
    for line in log.read_text().splitlines():
        fields = line.split()
        if len(fields) == 2 and float(fields[0]) >= start:
            samples.append((float(fields[0]), int(fields[1])))
    if len(samples) < 2 or [n for _, n in samples] != list(range(previous + 1, expected + 1)):
        return None
    return max(b[0] - a[0] for a, b in zip(samples, samples[1:]))


def gap_phases(start, end, phases):
    return [phase for (a, phase), (b, _) in zip(phases, phases[1:])
            if phase != "closed" and a < end and b > start]


class Background(Live):
    def read_document_count(self):
        return int(self.osa("get count of documents"))

    def other(self):
        if self.typist is not None and self.typist.poll() is not None:
            self.typist = None
        if self.typist is None:
            self.typed = ""
            # Keep the child observer for interruptions shorter than our samples.
            hook = """
from Foundation import NSNotificationCenter
import time
receipts = open(sys.argv[3], "a", buffering=1)
def received(notification):
    print(time.monotonic(), view.textStorage().length(), file=receipts)
receipt_observer = NSNotificationCenter.defaultCenter().addObserverForName_object_queue_usingBlock_(
    AppKit.NSTextDidChangeNotification, view, None, received)
def resigned(notification):
    with open(sys.argv[2], "a") as file:
        file.write("!")
observer = NSNotificationCenter.defaultCenter().addObserverForName_object_queue_usingBlock_(
    AppKit.NSApplicationDidResignActiveNotification, app, None, resigned)
"""
            self.losses = self.out / "focus-loss"
            self.losses.touch()
            program = TYPIST.replace("save(); AppHelper.runEventLoop()", hook + "save(); AppHelper.runEventLoop()")
            if program == TYPIST:
                raise RuntimeError("cannot observe typing interruptions")
            self.typist = subprocess.Popen(["/usr/bin/python3", "-c", program, str(self.out / "typed.txt"),
                                             str(self.losses), str(self.out / "receipts")])
        bring_typist(self, limit=3)

    def stayed(self):
        app = self.ax.f["AXUIElementCreateApplication"](self.typist.pid)
        return (self.typist.poll() is None and self.front_pid() == self.typist.pid
                and bool(self.get(app, "AXFrontmost")))

    def front_pid(self):
        # Read the Window Server directly, including during a blocking MCP call.
        import Quartz
        windows = Quartz.CGWindowListCopyWindowInfo(Quartz.kCGWindowListOptionOnScreenOnly |
                                                    Quartz.kCGWindowListExcludeDesktopElements, 0)
        return next((int(w["kCGWindowOwnerPID"]) for w in windows
                     if w["kCGWindowLayer"] == 0 and w.get("kCGWindowAlpha", 1) > 0), None)

    def failure(self, exc):
        frame = error_frame(exc)
        where = f"{Path(frame.filename).name}:{frame.lineno}"
        seen = {}
        try:
            pump_events()
            front = self.AppKit.NSWorkspace.sharedWorkspace().frontmostApplication()
            seen["pid"] = front.processIdentifier() if front else None
            seen["bundle"] = front.bundleIdentifier() if front else None
            seen["front"] = self.front()
            seen["layer0"] = self.front_pid()
            if self.typist:
                seen["helper"] = self.typist.pid
                seen["typist"] = typist_state(self)
                app = self.ax.f["AXUIElementCreateApplication"](self.typist.pid)
                seen["AXFrontmost"] = self.get(app, "AXFrontmost")
                seen["workspace"] = self.AppKit.NSWorkspace.sharedWorkspace().frontmostApplication().processIdentifier()
        except Exception as error:
            seen["focus_unread"] = repr(error)
        try:
            if self.read_logic_running():
                windows = self.get(self.app(), "AXWindows") or []
                seen["windows"] = [(self.get(w, "AXTitle"), self.get(w, "AXSubrole")) for w in windows]
                seen["messages"] = [self.get(e, "AXValue") for w in windows for e, _ in self.ax.walk(w, 3)
                                    if self.get(e, "AXRole") == "AXStaticText"][:8]
                if self.read_document_count():
                    seen["logic"] = self.window_evidence()
        except Exception as error:
            seen["unread"] = repr(error)
        self.note(point=getattr(self, "point", "setup"), error=repr(exc), where=where, observed=seen,
                  traceback=traceback.format_exc())
        return (f"{where} pid={seen.get('pid')} bundle={seen.get('bundle') or seen.get('front')} "
                f"front_window={seen.get('typist', {}).get('title') if seen.get('helper') == seen.get('pid') else None} "
                f"logic_windows={seen.get('windows')} selected={seen.get('logic', {}).get('selected')} "
                f"{exc!r} text={seen.get('messages')}")

    def close_own(self):
        if not self.read_document_count():
            return
        paths = self.osa("get path of every document").split(", ")
        if "missing value" in paths and paths != [getattr(self, "created_document", None)]:
            raise RuntimeError("cannot prove ownership of an untitled document")
        super().close_own()

    def read_tracks_armed(self):
        return self.checked("armed")

    def checked(self, key):
        snapshot = self.snapshot()
        flags = [row[key] for row in snapshot["tracks"]]
        if key == "armed" and self.point in ("tracks.arm", "tracks.arm_only"):
            # Read both surfaces without opening or selecting anything. A failed
            # observation must not substitute for the independent header check.
            try:
                def buttons(owner):
                    return [[self.get(e, k) for k in ("AXIdentifier", "AXDescription", "AXValue",
                                                     "AXValueDescription", "AXEnabled")]
                            for e in self.ax.children(owner) if self.get(e, "AXRole") in ("AXButton", "AXCheckBox")]
                strips = [(name, buttons(strip)) for area in self.project_mixers(self.window())
                          for name, strip in self.named_strips(area) if name == snapshot["tracks"][3]["name"]]
                self.note(point=self.point, selected=snapshot["tracks_selected"], armed=flags,
                          header_buttons=buttons(self.headers()[3]), mixer_buttons=strips)
            except Exception as exc:
                self.note(point=self.point, arm_evidence_unread=self.failure(exc))
        if not flags or any(v not in (0, 1) for v in flags):
            raise ValueError(f"unreadable {key} {flags}")
        return [i for i, v in enumerate(flags) if v]

    def toolbar_controls(self, role):
        # Transport and view buttons occupy sibling groups on Logic 13.
        return [(self.get(e, "AXIdentifier"), self.get(e, "AXDescription"), self.get(e, "AXValue"))
                for bar in self.ax.children(self.window()) if self.get(bar, "AXRole") == "AXToolbar"
                for e, _ in self.ax.walk(bar, 9) if self.get(e, "AXRole") == role]

    def button(self, name):
        controls = self.toolbar_controls("AXCheckBox")
        matches = [value for identifier, _, value in controls if identifier == f"controlBar/{name.lower()}Button"]
        if len(matches) != 1 or matches[0] not in (0, 1):
            self.note(point=self.point, toolbar=controls)
            raise ValueError(f"unknown {name} {matches}")
        return bool(matches[0])

    def read_recording(self):
        return self.button("Record")

    def record_landed(self):
        end = time.monotonic() + 2
        previous = False
        while time.monotonic() < end:
            current = self.read_recording()
            if previous and current:
                return True
            previous = current
            time.sleep(.08)
        raise ValueError("Record did not stay on")

    def eq_controls(self, editor, phase):
        tables = [e for e, _ in self.ax.walk(editor, 12) if self.get(e, "AXRole") == "AXTable"]
        rows = []
        for table in tables:
            for row in self.get(table, "AXRows") or []:
                for cell in self.ax.children(row):
                    rows.append([(depth, self.get(e, "AXRole"), self.get(e, "AXDescription"), self.get(e, "AXValue"))
                                 for e, depth in self.ax.walk(cell, 5)])
        self.note(point=self.point, phase=phase, eq_controls=rows, tables=len(tables))

    def slider(self, key):
        try:
            if key in ("barSliderLabel", "beatSliderLabel"):
                return self.position_part(key)
            value, = [v for _, description, v in self.toolbar_controls("AXSlider") if self.L.matches(description, key)]
            return float(value)
        except (ValueError, TypeError):
            self.note(point=self.point, toolbar=self.toolbar_controls("AXSlider"), requested_slider=key)
            raise

    def read_bar(self):
        return self.slider("barSliderLabel")

    def typing_ok(self):
        return self.focus_ok and self.delivery_ok and self.sender_ok

    def type_while(self, work):
        result, row = self._typing_interval(work)
        control = None
        if row["gap"] > .25 and row["front"] and row["delivered"] and not row["sender_errors"]:
            # Adjacent, equal-length idle sample. Same Mac, helper and HID path.
            _, control = self._typing_interval(None, row["duration"])
        self.sent = row["sent"]
        self.focus_ok = row["front"]
        self.delivery_ok = row["delivered"]
        self.sender_ok = not row["sender_errors"] and row["sent"] >= 3
        self.typing_errors = list(row["sender_errors"])
        if control is not None:
            valid = (control["front"] and control["delivered"] and not control["sender_errors"]
                     and control["sent"] >= 3 and abs(control["duration"] - row["duration"]) <= .06)
            # The same interruption threshold applies in both intervals.
            if not valid or control["gap"] <= .25:
                self.sender_ok = False
                self.typing_errors.append(f"gap={row['gap']:.3f}s idle={control['gap']:.3f}s "
                                          f"valid={valid} sender={row.get('blocked')} phase={row.get('phases')} receipt={row.get('receipt_gap')}")
        self.note(point=self.point, front_ok=self.focus_ok, delivery_ok=self.delivery_ok,
                  sender_ok=self.sender_ok, operation=row, control=control)
        return result

    def _typing_interval(self, work, duration=None):
        # Sample throughout the call. A hand-back before the reply still fails.
        state = typist_state(self)
        if not state["ready"] or not self.stayed():
            raise RuntimeError(f"typing window lost focus before the call {state}")
        losses = self.losses.stat().st_size
        stop, changes, errors = threading.Event(), [], []
        focus_errors, stages = [], []

        def sample():
            try:
                while True:
                    pid = self.front_pid()
                    if not changes or changes[-1][1] != pid:
                        changes.append((time.monotonic() - start, pid))
                    if stop.wait(.01):
                        break
            except Exception as exc:
                focus_errors.append(str(exc))

        import Quartz
        import objc
        from Foundation import NSBundle
        if "AXUIElementCreateSystemWide" not in self.ax.f or "AXUIElementGetPid" not in self.ax.f:
            objc.loadBundleFunctions(NSBundle.bundleWithPath_(self.L.HISERVICES), self.ax.f,
                                     [("AXUIElementCreateSystemWide", b"@"), ("AXUIElementGetPid", b"i@o^i")])
        system = self.ax.f["AXUIElementCreateSystemWide"]()
        def keyboard_owner():
            app = self.get(system, "AXFocusedApplication")
            if app is None:
                return None
            status, pid = self.ax.f["AXUIElementGetPid"](app, None)
            return pid if status == 0 else None

        # Share the HID source across the interval instead of requesting a
        # default source from WindowServer separately for every key edge.
        source = Quartz.CGEventSourceCreate(Quartz.kCGEventSourceStateHIDSystemState)
        if source is None:
            raise RuntimeError("HID event source unavailable")
        sent, times, ready = [], [], threading.Event()

        enough = threading.Event()
        def type_keys():
            try:
                while not stop.is_set():
                    # Keep the window census on the independent sampler. On the
                    # HID path ask the system who owns the keyboard on each edge.
                    due = time.monotonic() + .06
                    stages.append((time.monotonic(), "wake"))
                    letter = "abcdefghijklmnopqrstuvwxyz"[(len(self.typed) + len(sent)) % 26]
                    for down in (True, False):
                        edge = "down" if down else "up"
                        stages.append((time.monotonic(), "create " + edge))
                        event = Quartz.CGEventCreateKeyboardEvent(source, 0, down)
                        stages.append((time.monotonic(), "unicode " + edge))
                        Quartz.CGEventKeyboardSetUnicodeString(event, 1, letter)
                        stages.append((time.monotonic(), "keyboard ownership"))
                        owner = keyboard_owner()
                        if self.losses.stat().st_size != losses or owner != self.typist.pid:
                            lost = time.monotonic()
                            while keyboard_owner() != self.typist.pid and not stop.is_set():
                                time.sleep(.005)
                            focus_errors.append(f"lost foreground while typing: pid {owner} at {lost - start:.2f} s "
                                                f"for {(time.monotonic() - lost) * 1000:.0f} ms")
                            return
                        stages.append((time.monotonic(), "post " + edge))
                        Quartz.CGEventPost(Quartz.kCGHIDEventTap, event)
                    times.append(time.monotonic())
                    sent.append(letter)
                    if len(sent) >= 3:
                        enough.set()
                    ready.set()
                    stages.append((time.monotonic(), "sender wait"))
                    if stop.wait(max(0, due - time.monotonic())):
                        break
            except Exception as exc:
                errors.append(str(exc))

        keys = threading.Thread(target=type_keys, daemon=True)
        thread = threading.Thread(target=sample, daemon=True)
        start = time.monotonic()
        wall = time.time()
        thread.start()
        try:
            keys.start()
            if not ready.wait(1) or errors or focus_errors:
                raise RuntimeError(f"typing did not start {focus_errors + errors}")
            if duration is None:
                result = work()
            else:
                time.sleep(max(0, start + duration - time.monotonic()))
                result = None
            if not enough.wait(1):
                errors.append("fewer than three keys")
        finally:
            end = time.monotonic()
            stop.set()
            thread.join(1)
            keys.join(1)
            if times:
                end = max(end, times[-1])
            if keys.is_alive():
                errors.append("typing thread did not stop")
            if self.losses.stat().st_size != losses:
                focus_errors.append("typing window resigned active")
            self.typed += "".join(sent)
            self.sent = len(sent)
            self.note(point=self.point, idle=duration is not None, foreground=changes,
                      typist=self.typist.pid, sent=self.sent, focus_errors=focus_errors, sender_errors=errors)
        front = (not focus_errors and not thread.is_alive() and len(changes) == 1
                 and changes[0][1] == self.typist.pid and typist_state(self)["ready"] and self.stayed())
        expected = len(self.typed)
        delivered = self.arrived()
        received_gap = receipt_gap(self.losses.with_name("receipts"), start, expected - len(sent), expected)
        span = [start, *times, end]
        a, b = max(zip(span, span[1:]), key=lambda pair: pair[1]-pair[0])
        stages.append((end, "end"))
        stalls = [(min(t, b)-max(s, a), stage) for (s, stage), (t, _) in zip(stages, stages[1:])]
        phases = []
        if b-a > .25 and duration is None and self.point in OFFLINE:
            log = (self.out / "server.stderr").read_text(errors="replace")
            events = [(float(at), phase) for phase, at in re.findall(r"verification_phase=(\w+) at=([0-9.]+)", log)
                      if float(at) >= wall]
            phases = gap_phases(wall + a-start, wall + b-start, events)
        return result, dict(front=front, delivered=delivered, sender_errors=errors, sent=len(sent),
                            expected=expected, received=len(self.typed), duration=end-start,
                            gap=b-a, receipt_gap=received_gap, gap_start=a-start, blocked=max(stalls, default=(0, "unknown")), phases=phases)

    def wait_resource(self, uri, matches):
        deadline = time.monotonic() + 5
        while True:
            response = self.send("resources/read", {"uri": uri}, limit=max(.01, deadline-time.monotonic()))
            reply = json.loads(response["result"]["contents"][0]["text"])
            self.note(point=uri, resource_sample=reply)
            try:
                if matches(reply):
                    return reply
            except (KeyError, ValueError, TypeError) as exc:
                self.note(point=uri, pending=str(exc))
            if time.monotonic() + .15 >= deadline or (reply.get("error") not in (None, "stale_snapshot") and not reply.get("retryable")):
                return reply
            time.sleep(.15)

    def measure(self, op, params, read, expected, *, uri=None):
        before = read()
        osc_off = False
        if uri:
            health, _ = self.call("system.health")
            osc = [c for c in health.get("channels", []) if c["channel"] == "OSC"]
            osc_off = len(osc) == 1 and osc[0].get("detail", "").startswith("OSC surface not set up")
        self.other()
        if op == "plugins.get_channel_eq_state_verified":
            self.eq_controls(self.eq_editor, "background_before")

        def work():
            if uri:
                return self.wait_resource(uri, lambda r: (osc_off or "osc_echo" in r) and expected(before, before, r)), False
            return self.call(op, params)
        reply, refused = self.type_while(work)
        typed = self.delivery_ok
        if op == "plugins.get_channel_eq_state_verified":
            read()  # finds the window again when the server opened it anew
            self.eq_controls(self.eq_editor, "background_after")
        after = self.record_landed() if op == "transport.record" and not refused else read()
        self.note(point=op, before=before, after=after, typed=typed, resource=reply if uri else None)
        if uri and not osc_off:
            resource_echo(reply)
        if refused or reply.get("state") in ("B", "C") or not self.typing_ok() or not expected(before, after, reply):
            raise ValueError(f"{before!r} -> {after!r}, front={self.focus_ok}, typed={typed}, sender={self.typing_errors}, error={reply.get('error') or reply.get('partial_reasons') or reply.get('reason')}")

    @contextmanager
    def parameter_editor(self, op):
        if op in ("plugins.get_param_verified", "plugins.set_param_verified", "plugins.plan_parameter_changes"):
            plugin, label = "Compressor", "Threshold"
        elif op in ("plugins.set_eq_band_verified", "plugins.get_channel_eq_state_verified"):
            plugin, label = "Channel EQ", "Peak 1 Gain"
        else:
            yield
            return
        from probe_1921 import first_strip, owned, parameter
        with self.mixer_for_read():
            def windows():
                self.close_load_notice()
                # Logic lists a tooltip among its windows.
                return [w for w in self.get(self.app(), "AXWindows") or [] if self.get(w, "AXRole") != "AXHelpTag"]
            before = windows()
            if not before:
                raise ValueError("unreadable window baseline")
            editor = None
            def current_view():
                if editor not in windows():
                    raise ValueError("plugin window changed")
                nodes = [e for e, _ in self.ax.walk(editor, 12)]
                tables = [e for e in nodes if self.get(e, "AXRole") == "AXTable"]
                if len(tables) == 1 and self.get(tables[0], "AXRows"):
                    return "Controls"
                if not tables and any(self.get(e, "AXRole") == "AXSlider" for e in nodes):
                    return "Editor"
                raise ValueError("unsettled plugin view")
            def switch(kind):
                owned(self)
                switcher, = [e for e, _ in self.ax.walk(editor, 8)
                             if self.get(e, "AXRole") == "AXMenuButton" and
                             self.L.matches(self.get(e, "AXDescription") or "", "pluginWindowViewSwitcher")]
                self.ax.perform(switcher, "AXPress")
                def menu_item():
                    item, = [e for e, _ in self.ax.walk(switcher, 5) if self.get(e, "AXRole") == "AXMenuItem"
                             and self.L.matches(self.get(e, "AXTitle") or "", "pluginWindow" + kind + "ViewMenuItem")
                             and self.get(e, "AXEnabled") == 1]
                    return item
                item = self.settle_parameter(menu_item)
                if self.front() != self.L.LOGIC_BUNDLE or editor not in windows() or item != menu_item():
                    raise ValueError("plugin view menu changed")
                self.ax.perform(item, "AXPick")
                def confirmed():
                    if current_view() != kind:
                        raise ValueError(f"expected {kind} view")
                self.settle_parameter(confirmed)
            restore = None
            controls = op == "plugins.get_channel_eq_state_verified"
            try:
                for attempt in range(2):
                    owned(self)
                    button, = [b for g in self.ax.children(first_strip(self)) if self.get(g, "AXDescription") == plugin
                               for b in self.ax.children(g) if self.L.matches(self.get(b, "AXDescription"), "pluginSlotOpenControl")]
                    def unchanged():        # one reading can miss the windows while Logic redraws; only a lasting change counts
                        now = windows()
                        if not now or any(w not in before for w in now):
                            raise ValueError("window changed before slot press: " + ", ".join(str(self.get(w, "AXTitle")) for w in now))
                    self.settle_parameter(unchanged)
                    status = self.ax.perform(button, "AXPress")
                    end = time.monotonic() + 2
                    while time.monotonic() < end and not any(w not in before for w in windows()):
                        time.sleep(.08)
                    new = [w for w in windows() if w not in before]
                    self.note(point=op, attempt=attempt, press=status, windows=[self.get(w, "AXTitle") for w in windows()])
                    if new:
                        candidate, = new
                        if self.get(candidate, "AXModal") or self.get(candidate, "AXDocument"):
                            raise ValueError("unexpected window after slot press")
                        editor = candidate
                        break
                if editor is None:
                    raise ValueError(f"{plugin} editor did not open")
                def place():
                    return self.get(editor, "AXTitle"), self.ax.frame(editor)[:2], current_view()

                def renew():
                    """The server may close this window and open it again behind the front application (LB-226): then it
                    has to be the one new window, with the title, the place and the view of the old one."""
                    nonlocal editor
                    if editor in windows():
                        return
                    fresh = [w for w in windows() if w not in before]
                    if len(fresh) != 1 or self.get(fresh[0], "AXModal") or self.get(fresh[0], "AXDocument"):
                        raise ValueError(f"{plugin} editor closed")
                    editor, = fresh
                    if self.settle_parameter(place) != stands:
                        raise ValueError(f"{plugin} editor came back otherwise {place()} {stands}")
                    self.eq_editor = editor
                    self.note(point=op, editor_reopened=True)

                def again():
                    """A window that was opened in front and was behind once shows no state on its switches any more, also
                    in front (LB-226): close it and open it again, with Logic in front."""
                    nonlocal editor
                    owned(self)
                    self.ax.perform(self.get(editor, "AXCloseButton"), "AXPress")
                    def closed():
                        if editor in windows():
                            raise ValueError(f"{plugin} editor did not close")
                    self.settle_parameter(closed)
                    button, = [b for g in self.ax.children(first_strip(self)) if self.get(g, "AXDescription") == plugin
                               for b in self.ax.children(g) if self.L.matches(self.get(b, "AXDescription"), "pluginSlotOpenControl")]
                    self.ax.perform(button, "AXPress")
                    def opened():
                        fresh, = [w for w in windows() if w not in before and not self.get(w, "AXDocument")]
                        return fresh
                    editor = self.eq_editor = self.settle_parameter(opened)
                    if self.settle_parameter(current_view) != "Controls":
                        raise ValueError(f"{plugin} editor opened in another view")
                    self.note(point=op, editor_opened_again=True)

                def read():
                    renew()
                    if controls:
                        try:
                            return self.eq_gain(editor)  # all 32 fields, as the recipes of both EQ commands compare them
                        except ValueError as error:
                            if "On/Off" not in str(error) or self.front() != self.L.LOGIC_BUNDLE:
                                raise
                        again()
                        return self.eq_gain(editor)
                    slider = parameter(self, editor, {"role": "AXSlider", "description": label}, None)
                    if plugin == "Channel EQ":
                        return db(self.get(slider, "AXValueDescription"))
                    value = float(self.get(slider, "AXValue"))
                    if not 0 <= value <= 100:
                        raise ValueError(f"invalid Threshold {value}")
                    return value
                initial = self.settle_parameter(current_view)
                required = "Controls" if controls else "Editor"
                if initial != required:
                    switch(required)
                    restore = initial
                stands = self.settle_parameter(place)
                self.read_parameter = read
                self.settle_parameter(read)
                if controls and hasattr(self, "eq_controls"):       # the recipes borrow this editor without the probe's own notes
                    self.eq_editor = editor
                    self.eq_controls(editor, "foreground")
                yield
            finally:
                if editor is not None and editor not in windows():
                    editor = next((w for w in windows() if w not in before and not self.get(w, "AXDocument")), editor)
                if editor is not None and editor in windows():
                    self.bring(self.L.LOGIC_BUNDLE)
                    owned(self)
                    try:
                        if restore:
                            switch(restore)
                    finally:
                        self.ax.perform(self.get(editor, "AXCloseButton"), "AXPress")
                    end = time.monotonic() + 3
                    while editor in windows():
                        if time.monotonic() >= end:
                            raise ValueError(f"{plugin} editor did not close")
                        time.sleep(.05)

    def settle_parameter(self, read):
        end = time.monotonic() + 3
        while True:
            try:
                return read()
            except (ValueError, TypeError):
                if time.monotonic() >= end:
                    raise
                time.sleep(.1)

    def read_threshold(self):
        return self.read_parameter()

    def disk(self, op):
        app = self.AppKit.NSRunningApplication.runningApplicationWithProcessIdentifier_(self.L.logic_pid())
        resources = Path(app.bundleURL().path()) / "Contents/Resources"
        if op == "tracks.scan_plugin_presets":
            roots = [resources / "Plug-In Settings", resources / "Plug-In Settings Internal",
                     Path("/Library/Application Support/Logic/Plug-In Settings"),
                     Path.home() / "Music/Audio Music Apps/Plug-In Settings"]

            def presets():
                return sorted(str(path) for root in roots for path in (root / "Channel EQ").rglob("*.pst")
                              if path.is_file() and not any(p.startswith(".") for p in path.relative_to(root).parts))

            def matches(a, b, r):
                rows = r["factory_presets"] + r["user_presets"]
                found = sorted(str(Path(row["folder"]) / (row["category"] or "") / (row["name"] + ".pst")) for row in rows)
                return a and a == b == found and r["complete"]
            self.measure(op, dict(mode="disk", plugin="Channel EQ"), presets, matches)
        else:
            roots = [Path.home() / "Music/Logic Pro Library.bundle/Patches/Instrument",
                     resources / "Library.bundle/Patches/Instrument"]

            def patches():
                return len({path.relative_to(root) for root in roots for path in root.rglob("*.patch")
                            if path.is_dir() and not any(p.startswith(".") for p in path.relative_to(root).parts)})
            self.measure(op, dict(mode="disk"), patches, lambda a, b, r: a > 0 and a == b == r["root"]["candidatePatchCount"]
                         and r["root"]["skippedDirectoryCount"] == 0)

    def direct(self, op):
        if op == "transport.record":
            self.steps([{"use": "track_3"}], read_table()["states"])
            if self.read_recording() or self.button("Play"):
                raise ValueError("expected stopped fixture")
            try:
                self.measure(op, {}, self.read_recording, lambda a, b, _: not a and b)
            finally:
                self.call("transport.stop")
        elif op == "navigate.goto_marker":
            markers = sequences(self.copy)[1]
            if len(markers) < 2 or markers[1][0] != 49920:
                raise ValueError("expected second R11 marker at bar 4")
            self.steps([{"call": "transport.goto_position", "params": {"position": "3.1.1.1"}}], {})
            self.measure(op, dict(index=1), lambda: (self.read_bar(), self.slider("beatSliderLabel")),
                         lambda a, b, _: a == (3, 1) and b == (4, 1))
        elif op in ("transport.play", "transport.stop"):
            play = op.endswith("play")
            if not play and not self.button("Play"):
                self.steps([{"call": "transport.play"}], {})
            try:
                self.measure(op, {}, lambda: self.button("Play"), lambda a, b, _: a != b and b == play)
            finally:
                if self.button("Play"):
                    self.call("transport.stop")
        elif op.startswith("transport.toggle_"):
            name = "Cycle" if op.endswith("cycle") else "Metronome"
            old = self.button(name)
            try:
                self.measure(op, {}, lambda: self.button(name), lambda a, b, _: a != b)
            finally:
                if self.button(name) != old:
                    self.call(op)
        elif op in ("tracks.mute", "tracks.solo", "tracks.arm"):
            key = "armed" if op.endswith("arm") else op.split(".")[1]
            index = 3 if key == "armed" else 0
            old = self.checked(key)
            params = dict(index=index, enabled=index not in old)
            try:
                self.measure(op, params, lambda: self.checked(key),
                             lambda a, b, _: set(b) == set(a) ^ {index})
            finally:
                if self.checked(key) != old:
                    self.call(op, dict(index=index, enabled=index in old))
        elif op in ("mixer.set_volume", "mixer.set_pan"):
            volume = op.endswith("volume")
            params = dict(level_db=-6) if volume else dict(value=-0.5)
            def read():
                with self.mixer_for_read():
                    text = self.read_strip(0, "volume" if volume else "pan")
                    return float(text.split()[0].replace(",", ".").replace("−", "-"))
            self.measure(op, dict(track=0, **params), read, lambda a, b, _: a != b and b == (-6 if volume else -32))
        elif op in ("transport.goto_position", "navigate.goto_bar"):
            bar = 7 if op.startswith("transport") else 9
            self.measure(op, dict(bar=bar), lambda: (self.read_bar(), self.slider("beatSliderLabel")),
                         lambda a, b, _: a != b == (bar, 1))
        elif op in ("tracks.list_library", "tracks.scan_library", "tracks.scan_plugin_presets"):
            self.disk(op)
        elif op == "plugins.plan_parameter_changes":
            params = dict(target_ref=self.names["insert1"](), changes=[dict(param="threshold", unit="osc_control", value=.4)])
            def agrees(a, b, r):
                entry, = r["entries"]
                return (r["complete"] and a == b and entry["param"] == "threshold"
                        and abs(entry["observed_before"] * 100 - b) < .01)
            self.measure(op, params, self.read_threshold, agrees)
        elif op == "logic://transport/state":
            self.measure(op, {}, lambda: self.button("Play"), transport_matches, uri=op)
        elif op.startswith("logic://mixer"):
            self.steps([{"call": "tracks.select", "params": {"index": 0}}], read_table()["states"])

            def identity():
                index, = self.read_tracks_selected()
                if index != 0:
                    raise ValueError("strip zero not selected")
                with self.mixer_for_read():
                    return (self.read_tracks()[index], index, level(self.read_strip(index, "volume")),
                            level(self.read_strip(index, "pan")), list(map(level, self.read_strip(index, "levels"))))
            with self.mixer_for_read():
                self.call("system.refresh_cache")
                self.measure(op, {}, identity, lambda a, b, r: mixer_matches(a, b, r, op.endswith("/0")), uri=op)
        else:
            raise ValueError("no independent fixture reading")

    def check_kind(self, index, kind):
        self.save_owned()
        if not saved_kind(list(records(self.copy)), index, kind):
            raise ValueError(f"wrong saved channel type for {kind} at {index}")

    def live_fixture(self, kind):
        # Never use live insert or routing menus, even as recipe setup.
        if kind is None:
            self.fixture = FIXTURE
            return
        point = "file.plugin_insert" if kind == "compressor" else "file.send_add"
        target = self.out / (kind + ".logicx")
        if not target.exists():
            self.close_own()
            source = self.out / (kind + f"-{time.monotonic_ns()}-source.logicx")
            shutil.copytree(FIXTURE, source)
            _, failed = self.call("project.offline_edit", dict(source=str(source), destination=str(target),
                                  confirmed=True, edits=OFFLINE[point]))
            if failed:
                raise ValueError(f"could not prepare {kind}")
        if not saved(target, point):
            raise ValueError(f"wrong saved {kind} fixture")
        self.fixture = target

    def run_points(self, results, points=POINTS):
        table = read_table()
        recipes = {r["op"]: r for r in table["recipes"] if "case" not in r}
        states = dict(table["states"], compressor=[], send=[])
        active = None
        self.apart = False
        self.prepared, self.share_next = None, False
        self.sent = 0
        reset, first = False, True
        for op in sorted(points, key=lambda k: k not in self.priority):
            if results.get(op) != "not run":
                continue
            self.point = op
            if time.monotonic() >= self.last_start:
                raise BudgetExpired("before next point")
            self.apart = False
            self.focus_ok = self.delivery_ok = self.sender_ok = False
            self.typing_errors = []
            started = time.monotonic()
            original = None
            self.adjustments = ExitStack()  # what a recipe opens for its row, as recipe_runner.main does
            self.timing = RowTiming(time.monotonic(), op)
            try:
                row = None if op in ("transport.record", "navigate.goto_marker") else recipes.get(op)
                kind = (row or {}).get("state")
                if op.startswith("logic://mixer"):
                    kind = "send"
                if kind not in ("send", "compressor"):
                    kind = None
                if kind != active:
                    self.live_fixture(kind)
                    active, reset = kind, True
                if reset:
                    self.recover()
                    reset = False
                elif first:
                    if not self.read_document_count():
                        self.open_copy()
                    if self.osa("get path of front document") != str(self.copy):
                        raise RuntimeError("lost fixture before setup")
                    self.call("navigate.capture_markers")
                    self.learn()
                first = False
                self.bring(self.L.LOGIC_BUNDLE)
                if self.osa("get path of front document") != str(self.copy):
                    raise RuntimeError("lost fixture identity")
                original = self.overlays()
                self.note(point=op, target=str(self.copy), tracks=self.read_tracks())
                # A recipe that reads the EQ or host rows opens the plug-in editor itself.
                own = row and row["read"] in ("eq_gain", "eq_controls", "host_rows")
                with nullcontext() if own else self.parameter_editor(op):
                    if row:
                        wrong, lost, before, after = self.row(row, states)
                        self.note(point=op, before=before, after=after, wrong=wrong, lost=lost)
                        reset = bool(lost)
                        if row.get("answers") in ("B", "C"):
                            wrong.append("recipe confirms only a partial or refused result")
                        if op == "mixer.set_send_level_verified" and db(after) != -6:
                            wrong.append("send did not land at -6 dB")
                        if wrong or lost or not self.typing_ok():
                            raise ValueError(f"{wrong + lost}, {before!r} -> {after!r}, front={self.focus_ok}, delivered={self.delivery_ok}, sender={self.typing_errors}")
                    else:
                        self.direct(op)
                        reset = op in ("mixer.set_pan", "plugins.set_eq_band_verified")
                results[op] = ""
            except Exception as exc:
                results[op] = self.failure(exc)
                if op in ("tracks.arm", "tracks.arm_only"):
                    try:
                        trace = getattr(self, "trace", None)
                        if trace and trace[1] == op:
                            self.call("system.get_trace", {"trace_id": trace[0]})
                        self.call("system.health")
                        self.note(point=op, late_armed=self.checked("armed"))
                    except Exception as error:
                        self.note(point=op, arm_trace_unread=self.failure(error))
                reset = True
            finally:
                self.timing = None
                if original is not None:
                    try:
                        try:
                            self.cleanup(original)
                        finally:
                            self.adjustments.close()
                    except Exception as exc:
                        results[op] += " " + self.failure(exc)
                        reset = True
                self.note(point=op, elapsed=time.monotonic()-started)
        self.close_own()

    def rename_plan(self, name):
        report, refused = self.call("project.inspect_session", dict(scope="whole_project", domains=["tracks"], allow_ui_navigation=False))
        if refused:
            raise ValueError(f"session inspection refused {report}")
        track, = [t for t in report["tracks"]["rows"] if t["name"] == name]
        policy = dict(schema="logic_pro_mcp_repair_policy.v1", roles=[], outputs=[],
                      targets=[dict(handle="track", track_ref=track["track_ref"])])
        plan, refused = self.call("project.plan_session_repair", dict(snapshot_id=report["snapshot_id"], policy=policy,
                                                                      names=[dict(target="track", name="Back1906")]))
        if refused or len(plan["steps"]) != 1:
            raise ValueError("no single rename plan")
        return plan

    def offline(self, results):
        self.apart = False
        original = self.copy
        tracks = self.read_tracks()
        self.close_own()
        seed = None
        for point, edits in OFFLINE.items():
            if results.get(point) != "not run":
                continue
            self.point = point
            if time.monotonic() >= self.last_start:
                raise BudgetExpired("before next point")
            started = time.monotonic()
            target = self.out / (point + ".logicx")
            try:
                if self.read_document_count():
                    raise RuntimeError("document open before file edit")
                source = self.out / (point + "-source.logicx")
                needs_send = point.startswith("file.send_") and point != "file.send_add"
                if needs_send and seed is None:
                    seeded = self.out / (point + "-seed.logicx")
                    shutil.copytree(self.fixture, seeded)
                    seed = self.out / (point + "-bus.logicx")
                    _, failed = self.call("project.offline_edit", dict(source=str(seeded), destination=str(seed),
                                          confirmed=True, edits=OFFLINE["file.send_add"]))
                    if failed or not saved(seed, "file.send_add"):
                        seed = None
                        raise ValueError("cannot establish a saved Bus 1 send")
                shutil.copytree(seed if needs_send else self.fixture, source)
                params = dict(source=str(source), destination=str(target), confirmed=True)
                operation = "project.offline_edit"
                if point == "file.third_send":
                    # Keep the unedited save as a control. Compare property keys
                    # before and after Logic first loads this version of R11.
                    self.copy = self.out / "plain-save.logicx"
                    shutil.copytree(source, self.copy)
                    self.open_copy()
                    self.save_owned()
                    self.close_own()
                    # Compare the two native track examples against an unedited Logic save.
                    shutil.copyfile(self.copy / "Alternatives/000/ProjectData", self.out / "plain-save.ProjectData")
                    self.note(point=point, fixture_layout=mixer_layout(source), plain_save_layout=mixer_layout(self.copy))
                    params["edits"] = edits
                elif point == "file.session_repair":
                    self.copy = source
                    self.open_copy()
                    plan = self.rename_plan(self.read_tracks()[0])
                    self.close_own()
                    params.update(mode="session_repair", repair_plan=plan)
                elif point in ("file.offline_read", "file.export_midi"):
                    operation = "project.offline_read"
                    target = source
                    params = dict(path=str(source))
                    if point == "file.export_midi":
                        params.update(midi_region=sequences(source)[0][0][2], midi_destination=str(self.out / "offline.mid"))
                elif point in ("file.save_as", "file.new"):
                    params["mode"] = point.split(".")[1]
                elif point == "file.instrument":
                    params["edits"] = [dict(edits[0], donor_project=str(source))]
                elif point in ("file.import_midi", "file.record_sequence"):
                    params["edits"] = [dict(edits[0], value=str(self.out / "single.mid"))]
                else:
                    params["edits"] = edits
                drummer = point == "file.create_drummer"
                if drummer:
                    original_files = fixture_files(source)
                self.other()
                app = self.app()
                windows = self.get(app, "AXWindows")
                self.note(point=point, before_file_call=dict(logic_pid=self.L.logic_pid(),
                          hidden=self.get(app, "AXHidden"), minimized=None if windows is None else
                          [self.get(w, "AXMinimized") for w in windows]))
                reply, refused = self.type_while(lambda: self.call(operation, params))
                typed = self.delivery_ok
                if drummer and refused:
                    if (not drummer_refusal(reply) or self.read_document_count() or target.exists()
                            or fixture_files(source) != original_files or not self.typing_ok()):
                        raise ValueError(f"unverified drummer refusal {reply!r}, typed={typed}, front={self.focus_ok}, sender={self.typing_errors}")
                    self.note(point=point, unchanged=True, typed=typed, refusal=reply["hint"])
                    results[point] = ""
                    continue
                if self.read_document_count() or refused or not target.is_dir():
                    changes = layout_changes(reply)
                    if point == "file.third_send" and changes and not self.read_document_count():
                        # Repeat on the saved control to isolate first-open normalization.
                        # This result never replaces the original verdict.
                        control = self.out / "control-rebase.logicx"
                        repeat, failed = self.call(operation, dict(params, source=str(self.copy), destination=str(control)))
                        self.note(point=point, control_changes=layout_changes(repeat), refused=failed,
                                  control_layout=mixer_layout(control) if not failed and control.is_dir() else None)
                    why = changes or reply.get("hint") or reply.get("reason")
                    raise ValueError(f"file edit failed {reply.get('error')} {why}")
                self.copy = target
                self.open_copy()
                after = self.read_tracks()
                if point.startswith("file.create_"):
                    self.check_kind(1, point.split("create_")[1])
                data_file = target / "Alternatives/000/ProjectData"
                before_save = data_file.stat().st_mtime_ns
                self.save_owned()
                self.close_own()
                if data_file.stat().st_mtime_ns <= before_save:
                    raise ValueError("Logic did not rewrite ProjectData on independent save")
                if point in ("file.offline_read", "file.export_midi"):
                    observed = check_read(target, point, reply, self.out)
                else:
                    observed = saved(target, point)
                if point in ("file.third_send", "file.send_add"):
                    self.note(point=point, independent_layout=mixer_layout(target))
                self.note(point=point, reopened=str(target), after=after, typed=typed, saved=observed)
                if point == "file.summing":
                    matches = after in (["Drums"] + tracks, ["Drums"] + tracks[2:])
                elif point.startswith("file.create_"):
                    matches = after == tracks[:1] + ["Back1906"] + tracks[1:]
                elif point == "file.sort":
                    matches = after == tracks[1::-1] + tracks[2:]
                elif point == "file.track_delete":
                    matches = after == tracks[:2] + tracks[3:]
                elif point in ("project.offline_edit", "file.session_repair"):
                    matches = after == ["Back1906"] + tracks[1:]
                else:
                    matches = after == tracks
                if not (self.typing_ok() and observed and matches):
                    raise ValueError(f"front={self.focus_ok}, sender={self.typing_errors}, front_taken_ms={reply.get('front_taken_ms')}, "
                                     f"typed={typed}, saved={observed}, reopened={after}")
                results[point] = ""
                if point == "file.send_add":
                    seed = target
            except Exception as exc:
                results[point] = self.failure(exc)
            finally:
                try:
                    self.close_own()
                except Exception as exc:
                    results[point] += " " + self.failure(exc)
                self.copy = original
                self.note(point=point, elapsed=time.monotonic()-started)

    def save_owned(self):
        if self.read_document_count() != 1 or self.osa("get path of front document") != str(self.copy):
            raise RuntimeError("cannot prove save target")
        script = ('tell application id "com.apple.logic10"\nset doc to front document\n'
                  'if (path of doc as text) is not ' + json.dumps(str(self.copy), ensure_ascii=False)
                  + ' then error "unexpected project"\nsave doc\nend tell')
        subprocess.run(["osascript", "-e", script], check=True, capture_output=True, timeout=25)

    def open_copy(self):
        self.held = None
        subprocess.run(["open", "-b", self.L.LOGIC_BUNDLE, str(self.copy)], check=True, timeout=15)
        self.bring(self.L.LOGIC_BUNDLE)
        self.ready()
        if self.osa("get path of front document") != str(self.copy) or logic_major(self.read_logic_version()) != 13:
            raise RuntimeError("expected owned copy in Logic 13")


def run(args, results, *, deadline=None, watch=True):
    deadline = deadline or time.monotonic() + 535
    out = args.out.resolve()
    out.mkdir(parents=True)
    it = Background(args.binary, out, True, typing=True)
    it.fixture, it.copy = FIXTURE, out / "Recipes.logicx"
    opened = False
    it.last_start = deadline - 85  # reserve 35 s for the last row before the work alarm
    cache = out.with_name(out.name + ".resume.json") if not args.only and not args.batch else None
    identity = None
    it.priority = set()
    it.point = "setup"
    try:
        if it.read_logic_running() and it.read_document_count():
            raise RuntimeError("close existing documents first")
        shutil.copytree(FIXTURE, it.copy)
        note = bytes.fromhex("00903c648360803c00")
        parts = [b"\0\xff\x03\x05" + name + note * n + b"\0\xff\x2f\0" for name, n in ((b"First", 1), (b"Other", 2))]
        (out / "in.mid").write_bytes(b"MThd" + struct.pack(">IHHH", 6, 1, 2, 480) +
                                     b"".join(b"MTrk" + struct.pack(">I", len(p)) + p for p in parts))
        (out / "single.mid").write_bytes(b"MThd" + struct.pack(">IHHH", 6, 0, 1, 480)
                                         + b"MTrk" + struct.pack(">I", len(parts[0])) + parts[0])
        it.names.update(copy=str(it.copy), saved=str(out / "Saved.logicx"), second=str(out / "Second.logicx"), midi_in=str(out / "in.mid"),
                        midi_out=str(out / "out.mid"), tone=tone(out / "tone.wav", (1000, 16000)))
        opened = True
        it.open_copy()
        if cache:
            try:
                identity = run_identity(it)
                if cache.is_file():
                    previous = json.loads(cache.read_text())
                    # A different build may inherit order, never verdicts.
                    it.priority = set(previous.get("pending", [])) & set(POINTS)
                    if previous.get("identity") == identity:
                        it.record.write(previous["records"])
                        resume_passes(results, previous, identity)
                it.note(identity=identity, resumed=[k for k, v in results.items() if not v])
            except Exception as exc:
                it.note(resume_unavailable=it.failure(exc))
        watch_key = "LOGIC_MCP_1906_NO_WATCH"
        previous_watch = os.environ.pop(watch_key, None)
        old_level = os.environ.get("LOG_LEVEL")
        try:
            if any(k in OFFLINE for k in results):
                os.environ["LOG_LEVEL"] = "debug"
            if not watch:
                os.environ[watch_key] = "1"
            it.start()
        finally:
            if previous_watch is None:
                os.environ.pop(watch_key, None)
            else:
                os.environ[watch_key] = previous_watch
            if old_level is None:
                os.environ.pop("LOG_LEVEL", None)
            else:
                os.environ["LOG_LEVEL"] = old_level
        if any(results.get(k) == "not run" for k in OFFLINE):
            it.point = "file fixture"
            try:
                it.offline(results)
            except Exception as exc:
                detail = it.failure(exc)
                for point in results.keys() & OFFLINE.keys():
                    if results[point] == "not run":
                        results[point] = detail
        if any(results.get(k) == "not run" for k in POINTS):
            it.run_points(results)
        if cache:
            cache.unlink(missing_ok=True)
    except (Exception, SystemExit, KeyboardInterrupt) as exc:
        detail = it.failure(exc)
        if isinstance(exc, (BudgetExpired, KeyboardInterrupt)) and cache and identity:
            # liveq preserves this sibling between jobs. Only completed passes count.
            if it.point in results and results[it.point] == "":
                results[it.point] = "not run"
            passed = [k for k, v in results.items() if not v]
            pending = [k for k, v in results.items() if v == "not run"]
            temp = cache.with_suffix(".json.tmp")
            temp.write_text(json.dumps(dict(identity=identity, passed=passed, pending=pending,
                                            records=(out / "records.jsonl").read_text())))
            temp.replace(cache)
        for point, status in results.items():
            if status == "not run":
                results[point] = f"not run ({it.point}) {detail}"
        if not any(status.endswith(detail) for status in results.values()):
            results["cleanup"] = detail
    finally:
        signal.alarm(max(1, min(50, int(deadline - time.monotonic()))))
        try:
            if it.typist:
                it.typist.terminate()
                try:
                    it.typist.wait(2)
                except subprocess.TimeoutExpired:
                    it.typist.kill()
                    it.typist.wait()
            if it.server:
                it.server.stdin.close()
                try:
                    it.server.wait(10)
                except subprocess.TimeoutExpired:
                    it.server.kill()
                    it.server.wait()
            if opened and it.read_logic_running():
                it.close_own()
            for scratch in ("offline.mid", "in.mid", "out.mid", "single.mid", "tone.wav"):
                (out / scratch).unlink(missing_ok=True)
            for bundle in out.glob("*.logicx"):
                if bundle.is_dir() and not bundle.is_symlink():
                    shutil.rmtree(bundle)
        finally:
            it.record.close()
            signal.alarm(0)


def watch_sample(directory, point):
    rows = [json.loads(line) for line in (directory / "records.jsonl").read_text().splitlines()]
    sample, = [r for r in rows if r.get("point") == point and "sender_ok" in r]
    reply, = [r["reply"] for r in rows if r.get("call") == "project.offline_edit"
              and Path(r["params"]["destination"]).name == point + ".logicx"]
    return dict(gap_ms=round(sample["operation"]["gap"] * 1000, 2), duration=sample["operation"]["duration"],
                receipt_gap=sample["operation"].get("receipt_gap"),
                blocked=sample["operation"]["blocked"], phases=sample["operation"]["phases"],
                front=sample["front_ok"], delivered=sample["delivery_ok"],
                watched=reply.get("front_taken_ms") is not None, verified=reply.get("verified"))


def compare_watch(args, results, deadline):
    point, = WATCH_ROWS.intersection(results)
    if time.monotonic() >= deadline - 85 or "cleanup" in results:
        raise RuntimeError("no clean interval for watch comparison")
    control = argparse.Namespace(**vars(args))
    control.out = args.out / "without-watch"
    control.only = [point]
    verdict = {point: "not run"}
    signal.alarm(max(1, int(deadline - time.monotonic() - 50)))
    run(control, verdict, deadline=deadline, watch=False)
    if "cleanup" in verdict:
        raise RuntimeError(verdict["cleanup"])
    on = watch_sample(args.out, point)
    off = watch_sample(control.out, point)
    valid = (on["watched"] and not off["watched"] and
             all(r["front"] and r["delivered"] and r["verified"] for r in (on, off)))
    with (args.out / "records.jsonl").open("a") as log:
        print(json.dumps(dict(point=point, watch_comparison_valid=valid, with_watch=on,
                              without_watch=off, control_status=verdict[point])), file=log)


def run_file_parts(args, results):
    # The queue supplies only --binary and --out. Each part owns its fixture,
    # server and time budget. Preserve the queue's combined evidence paths.
    args.out.mkdir(parents=True)
    for part in ("1/2", "2/2"):
        job = argparse.Namespace(**vars(args))
        job.only = file_part(part)
        job.out = args.out / ("part-" + part[0])
        rows = dict.fromkeys(job.only, "not run")
        deadline = time.monotonic() + 535
        signal.alarm(485)
        try:
            run(job, rows, deadline=deadline)
            if "cleanup" not in rows:
                point, = WATCH_ROWS.intersection(rows)
                try:
                    compare_watch(job, rows, deadline)
                except Exception as exc:
                    frame = error_frame(exc)
                    rows[point] += f" watch comparison {Path(frame.filename).name}:{frame.lineno} {exc!r}"
        finally:
            signal.alarm(0)
            results.update(rows)
            for name in ("records.jsonl", "server.stderr"):
                path = job.out / name
                if path.exists():
                    with path.open("rb") as source, (args.out / name).open("ab") as combined:
                        shutil.copyfileobj(source, combined)
        if "cleanup" in rows:
            raise RuntimeError(f"part {part} cleanup failed: {rows['cleanup']}")


def main(files=False):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--binary", required=True)
    parser.add_argument("--out", required=True, type=Path)
    points = list(OFFLINE) if files else POINTS + ["phase4.pidkey"]
    group = parser.add_mutually_exclusive_group()
    group.add_argument("--only", nargs="+", choices=points)
    group.add_argument("--batch", choices=["files"] if files else ["controls", "plugins", "disk"], help="Run one part within nine minutes")
    if files:
        group.add_argument("--part", choices=["1/2", "2/2"])
    args = parser.parse_args()
    part = files and args.part
    if part:
        args.only = file_part(part)  # always fresh, including the comparison

    results = dict.fromkeys(args.only or BATCHES.get(args.batch, points), "not run")
    if "phase4.pidkey" in results:
        try:
            pidkey()
            results["phase4.pidkey"] = ""
        except Exception as exc:
            frame = error_frame(exc)
            results["phase4.pidkey"] = f"{Path(frame.filename).name}:{frame.lineno} {exc!r}"
    def stop(number, _frame):
        signal.alarm(45)
        if number == signal.SIGALRM:
            raise BudgetExpired("485 s work limit")
        raise SystemExit("SIGTERM")
    signal.signal(signal.SIGALRM, stop)
    signal.signal(signal.SIGTERM, stop)
    signal.alarm(485)
    try:
        if files and not args.only:
            run_file_parts(args, results)
        elif set(results) != {"phase4.pidkey"}:
            deadline = time.monotonic() + 535
            run(args, results, deadline=deadline)
            if part:
                compare_watch(args, results, deadline)
    except (Exception, SystemExit, KeyboardInterrupt) as exc:
        frame = error_frame(exc)
        detail = f"{Path(frame.filename).name}:{frame.lineno} {exc!r}"
        pending = [point for point, status in results.items() if status == "not run"]
        for point in pending:
            results[point] = "not run " + detail
        if not pending:
            results["cleanup"] = detail
    finally:
        signal.alarm(0)
    for op, reason in results.items():
        print(f"FAIL {op} {' '.join(reason.split())[:250]}" if reason else f"PASS {op}")
    passed = sum(not reason for reason in results.values())
    print(f"RESULT {passed}/{len(results)}")
    return int(passed != len(results))


if __name__ == "__main__":
    raise SystemExit(main())
