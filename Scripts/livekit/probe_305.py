#!/usr/bin/env python3
"""Run per Desktop locale with Logic running and no documents.
Uses the train-e-live FlexPitch fixture (120 BPM, v030-tone2 at bar 2).
FLEX_305_FIXTURE may point to another copy. Use an empty --out for each run.
"""
import argparse
from contextlib import contextmanager
import traceback
import hashlib
import json
import math
import os
import re
from pathlib import Path
import shutil
import signal
import struct
import stat
import subprocess
import uuid
import tempfile
import time
from urllib.parse import unquote, urlsplit
import wave

from recipe_runner import Live


def require(ok, reason):
    if not ok:
        raise RuntimeError(reason)


def digest(data):
    return hashlib.sha256(data).hexdigest()


def audio_source(bundle):
    """Follow the song placement's slot and piece to the packaged recording."""
    require(bundle.suffix == ".logicx" and not any(p.is_symlink() for p in bundle.rglob("*")),
            "need self-contained .logicx without links")
    path, = (bundle / "Alternatives").glob("*/ProjectData")
    require(path.stat().st_size < 128 << 20, "ProjectData too large")
    data = path.read_bytes()
    require(data[:4] == b"\x23G\xc0\xab", "unexpected ProjectData")
    files, regions, placements, tempos = [], [], [], []
    at = 24
    while at + 36 <= len(data):
        start = at + 36
        end = start + struct.unpack_from("<I", data, at+28)[0]
        require(end <= len(data), "truncated record")
        tag = data[at:at+4]
        slot, owner = struct.unpack_from("<H2xH", data, at+10)
        if tag == b"gnoS":
            tempos.append(struct.unpack_from("<I", data, start+110)[0])
        if tag == b"lFuA":
            n = struct.unpack_from("<H", data, start+8)[0]
            require(start+10+2*n <= end, "truncated filename")
            name = data[start+10:start+10+2*n].decode("utf-16le")
            files.append((slot, name))
        if tag == b"gRuA":
            regions.append((slot, owner, data[start:end]))
        if tag == b"qSvE":
            for head in range(start, end-79, 16):
                if (data[head:head+2] == b"\x24\0" and struct.unpack_from("<I", data, head+4)[0] == 38400
                        and data[head+87:head+88] == b"\xaa" and head+400 <= end):
                    placements.append(head)
        at = end
    require(len(placements) == 1 and tempos == [1200000], f"unexpected analysis or tempo {placements}, {tempos}")
    head, = placements
    require(struct.unpack_from("<H2xH", data, head+16) == (96, 4), "wrong analysed track object or row")
    piece, slot = struct.unpack_from("<H2xI", data, head+40)
    region, = [r for key, owner, r in regions if (key, owner) == (slot, piece)]
    name, = [name for key, name in files if key == slot]
    require(name == "v030-tone2.wav" and struct.unpack_from("<I", region, 6)[0] == 0
            and struct.unpack_from("<I", region, 22)[0] == 88200
            and region[76:76+struct.unpack_from("<H", region, 74)[0]] == b"v030-tone2",
            f"wrong analysed source {slot} {piece} {name}")
    expected = {"v030-tone.wav": "55da228971d921890fd2b4bc84d422ba76c657ee579389a9cfa83fbcb2193dce",
                "v030-tone2.wav": "858387fe628aabab791fc9ef5fdf59d77b01c98552d2b43b586c895da5570a4b"}
    require(sorted(n for _, n in files) == sorted(expected), f"unexpected fixture files {files}")
    for filename, sha in expected.items():
        media = bundle / "Media/Audio Files" / filename
        require(media.is_file() and media.stat().st_size < 8 << 20 and digest(media.read_bytes()) == sha,
                f"missing or changed fixture recording {media}")
    return data, head, expected[name]


def saved(bundle):
    data, head, sha = audio_source(bundle)
    note = head + 80
    frames = [struct.unpack_from("<I", data, note+80*i)[0] for i in range(4)]
    require(frames == [2304, 31024, 59734, 88200] and data[note+246] & 127 == 3
            and all(data[note+80*i+7] == 0xaa for i in range(4))
            and all(data[note+80*i+5] & 64 for i in range(3)), f"wrong analysis {frames}")
    block = data[note:note+80]
    frame, length = (struct.unpack_from("<I", block, k)[0] for k in (0, 16))
    correction, shift = struct.unpack_from("<ff", block, 28)
    detected = struct.unpack_from("<f", block, 40)[0]
    require(length > 0 and correction == 0 and 0 < detected < 128, "invalid length, correction or pitch")
    region = f"flex_{digest(data)}_{head}"
    notes = []
    for i in range(3):
        at = note + 80*i
        start, span = (struct.unpack_from("<I", data, at+k)[0] for k in (0, 16))
        adjust, offset = struct.unpack_from("<ff", data, at+28)
        pitch = struct.unpack_from("<f", data, at+40)[0] + adjust + offset
        require(0 < span <= frames[i+1]-start and 0 <= pitch <= 127 and data[at+6] & 127 == 0
                and all(data[at+k] == 0x88 for k in (23, 39, 55, 71)), f"invalid note {i+1}")
        notes.append((start, span, pitch, f"{region}_{start}_{digest(data[at:at+80])}"))
    identity = (sha, data[head+4:head+8], data[head+16:head+22], data[head+40:head+48],
                block[:6], block[6] & 127, block[7:32], block[36:],
                tuple(data[i:i+6] + bytes([data[i+6] & 127]) + data[i+7:i+80]
                      for i in range(note+80, note+320, 80)))
    return dict(track=struct.unpack_from("<H", data, head+20)[0], region=region, ref=f"{region}_{frame}_{digest(block)}", identity=identity,
                shift=shift, pitch=detected+shift, notes=notes)


def contour(wav, frame, origin=0):
    # The third note has vibrato. Measure local periods over 25 ms, at the
    # same source times in both files, before comparing the two contours.
    rate = wav.getframerate()
    width = rate // 40
    samples = []
    for step in range(4, 20):
        wav.setpos(origin + round(rate * (frame / 44100 + step / 40)))
        try:
            samples.append(estimate(wav.readframes(width + 402), rate, (0,), width, wav.getsampwidth()))
        except RuntimeError as exc:
            samples.append(str(exc))
    return samples


def pending_audio(it, project, target, started, phase):
    """Observe only this press's UUID and inode. Never retry or move Logic's output."""
    records = []
    for path in target.parent.glob("lpmcp-bounce-*.json"):
        intent = json.loads(path.read_text())
        if intent.get("project") == str(project) and intent.get("target") == str(target):
            records.append((path, intent))
    require(len(records) == 1, f"expected one staging intent for {target}, found {len(records)}")
    path, intent = records[0]
    token = intent.get("outputToken", "")
    capture = Path(str(path) + ".source")
    it.note(bounce_phase=phase, target=str(target), token=token, capture_present=capture.is_file())
    require(intent.get("sent") and token == "LPM-" + str(uuid.UUID(token[4:])).upper()
            and capture.is_file(), f"no bound source record for {target}")
    source = json.loads(capture.read_text())
    require(source["token"] == token and source["pid"] == it.L.logic_pid() and len(source["files"]) == 1,
            "ambiguous Logic export or changed process")
    (name, identity), = source["files"].items()
    audio = Path(name)
    info = audio.lstat()
    it.note(bounce_phase=phase, source=name, recorded_identity=identity,
            observed_identity=[info.st_dev, info.st_ino], size=info.st_size)
    require(audio.is_absolute() and audio.name == token + ".wav" and stat.S_ISREG(info.st_mode)
            and info.st_nlink == 1 and [info.st_dev, info.st_ino] == identity
            and started <= info.st_mtime_ns and 0 < info.st_size <= 8_000_000,
            f"unbound Logic output {name}")
    handles = subprocess.run(["/usr/sbin/lsof", "-nP", "-Fa", "--", name],
                             text=True, capture_output=True, timeout=4)
    it.note(bounce_phase=phase, file=name, lsof_status=handles.returncode,
            handles=handles.stdout[:500], error=handles.stderr[:300])
    if phase == "open":
        return None
    require(handles.returncode == 1 and not handles.stdout and not handles.stderr,
            f"export closure unproved {name} {handles.stdout[:180]} {handles.stderr[:180]}")
    def stamp(st):
        return st.st_dev, st.st_ino, st.st_size, st.st_mtime_ns, st.st_ctime_ns
    with os.fdopen(os.open(name, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK), "rb") as stream:
        require(stamp(os.fstat(stream.fileno())) == stamp(info), "export changed before reading")
        raw = stream.read(info.st_size + 1)
        require(len(raw) == info.st_size and stamp(os.fstat(stream.fileno())) == stamp(info)
                and stamp(audio.lstat()) == stamp(info), "export changed while reading")
    local = target.with_name(target.stem + "-observed.wav")
    with local.open("xb") as out:
        out.write(raw)
    it.note(independent_pcm=str(local), sha256=digest(raw), delivery="unverified")
    return local


def frequency(path, source):
    """Locate bar two by its two untouched tones, independent of the bounce reply."""
    with wave.open(str(source), "rb") as original:
        require((original.getframerate(), original.getnchannels(), original.getsampwidth(),
                 original.getnframes()) == (44100, 2, 2, 88200), f"unexpected source {original.getparams()}")
        reference = {frame: contour(original, frame) for frame in (31024, 59734)}
    matches, observations = [], []
    with wave.open(str(path), "rb") as wav:
        rate = wav.getframerate()
        require(wav.getsampwidth() == 3 and wav.getnchannels() == 2 and rate == 48000,
                f"unexpected bounce {wav.getparams()}")
        for origin in (0, 96000):
            if wav.getnframes() < origin + 96000:
                continue
            witnesses = []
            located = True
            for frame, expected in reference.items():
                samples = contour(wav, frame, origin)
                witnesses.append(dict(source=expected, rendered=samples))
                pairs = [(x, y) for x, y in zip(expected, samples)
                         if isinstance(x, float) and isinstance(y, float)]
                located &= len(pairs) >= 6 and all(abs(12*math.log2(x/y)) < .15 for x, y in pairs)
            observations.append((origin, witnesses))
            if located:
                matches.append(origin)
        require(len(matches) == 1, f"cannot locate v030-tone2 {wav.getparams()} {observations}")
        wav.setpos(matches[0] + 7200)
        raw = wav.readframes(16800)
    clip = path.with_name(path.stem + "-note.wav")
    with wave.open(str(clip), "wb") as f:
        f.setparams((2, 3, rate, 0, "NONE", ""))
        f.writeframes(raw)
    return clip, estimate(raw, rate, (0, 5600, 11200)), observations


def estimate(raw, rate, starts, width=5000, size=3):
    scale = 1 << (8*size - 1)
    x = [int.from_bytes(raw[k:k+size], "little", signed=True) / scale for k in range(0, len(raw), 2*size)]
    estimates = []
    for start in starts:
        a = x[start:start+width]
        power = sum(v*v for v in a)
        require(power > .5, "weak or silent render")
        scores = []
        for lag in range(47, 402):
            b = x[start+lag:start+lag+width]
            scores.append(2*sum(v*w for v, w in zip(a, b))/(power+sum(w*w for w in b)))
        peaks = [k for k in range(1, len(scores)-1) if scores[k] > .98 and scores[k-1] < scores[k] >= scores[k+1]]
        require(peaks, f"unclear period at {start}, peak={max(scores):.5f}, "
                f"lag={47+scores.index(max(scores))}, rms={math.sqrt(power/len(a)):.5f}")
        i = peaks[0]
        u, v, w = scores[i-1:i+2]
        estimates.append(rate / (47+i + .5*(u-w)/(u-2*v+w)))
    require(12*math.log2(max(estimates)/min(estimates)) < .1, f"unstable {estimates}")
    return sum(estimates)/len(estimates)


def check_f0(result, base, hz):
    delta = 12*math.log2(hz/base)
    tone = result["isolatedTone"]
    require(abs(tone["deltaSemitones"] - delta) < .05 and
            all(abs(12*math.log2(tone[key]["hz"]/actual)) < .05
                for key, actual in (("before", base), ("after", hz))), f"F0 disagrees with PCM {tone}")


def check_render(reading, before, after):
    require(abs(reading["delta_semitones"] - 12*math.log2(after/before)) < .05 and
            all(abs(12*math.log2(reading[key]/expected)) < .05
                for key, expected in (("before_hz", before), ("after_hz", after))),
            f"edit render disagrees with independent bounces {reading}")


def note_bytes(project, index):
    data, head, _ = audio_source(project)
    at = head + 80
    for _ in range(index):
        at += 80
        if not data[at+5] & 64:  # explicit end marker
            at += 80
    require(data[at+7] == 0xaa and data[at+5] & 64, "missing fixture note")
    start, length = (struct.unpack_from("<I", data, at+k)[0] for k in (0, 16))
    ref = f"flex_{digest(data)}_{head}_{start}_{digest(data[at:at+80])}"

    def position(offset):
        fraction, tick = struct.unpack_from("<Hi", data, offset+10)
        return 25 * (tick + fraction / 65536)

    frames = struct.unpack_from("<I", data, at+80)[0] - start
    lo = position(at)
    hi = lo + (position(at+80)-lo)*length/frames
    return ref, round(lo), round(hi)


def pcm(path):
    with wave.open(str(path), "rb") as wav:
        require((wav.getframerate(), wav.getnchannels(), wav.getsampwidth()) == (48000, 2, 3)
                and wav.getnframes() <= 2880000, "need 48 kHz stereo 24-bit PCM")
        return wav.readframes(wav.getnframes())


def split_point(region_tick, note_tick, lo, hi):
    # The editor uses absolute project ticks. The saved spans start at the region.
    tick = note_tick + round((hi-lo)/50)
    boundary = (tick-region_tick)*25
    require(note_tick < tick and lo < boundary < hi, "split outside saved note")
    return tick, boundary


def quiet_frame(raw, i, steps=1):
    # One quantization step in either 24-bit channel.
    return all(abs(int.from_bytes(raw[j:j+3], "little", signed=True)) <= steps for j in (i, i+3))


def click_off(it):
    """The fixture was saved with the metronome on, and its click fills the silence around the notes."""
    button, = [e for e, _ in it.ax.walk(it.window(), 6) if it.get(e, "AXIdentifier") == "controlBar/metronomeButton"]
    was = it.get(button, "AXValue")
    if was:
        it.ax.perform(button, "AXPress")
        time.sleep(.3)
    now = it.get(button, "AXValue")
    it.note(metronome=[was, now])
    require(now in (0, "0", False), "the metronome stays on")


def audible_edges(raw, origin, span):
    lo, hi = span
    require(0 <= origin + lo < origin + hi <= len(raw)//6, "unread: missing note")

    def edge(step):
        quiet = 0
        i = origin + (lo + hi)//2
        while 0 <= i < len(raw)//6:
            quiet = quiet + 1 if quiet_frame(raw, 6*i) else 0
            if quiet == 48:  # one millisecond silent in both channels
                return i - step*quiet - origin
            i += step
        raise RuntimeError(f"unread: no bounding silence direction={step} origin={origin} span={span}")

    return edge(-1), edge(1)+1


def observe(raw, origin, span, others=()):
    """An independent period estimate from rising zero crossings on the made tones."""
    lo, hi = span
    a, b = audible_edges(raw, origin, span)
    require(not any(u < b and a < v for u, v in others), "unread: another note in island")
    require(7680 <= hi-lo <= 480000 and a <= lo+960 and hi-960 <= b, "unread: incomplete tone")
    start, stop = (origin+a)*6, (origin+b)*6
    s = []
    for i in range(start, stop, 6):
        left = int.from_bytes(raw[i:i+3], "little", signed=True)
        right = int.from_bytes(raw[i+3:i+6], "little", signed=True)
        if i in (start, stop-6):
            require(left and right, "single-channel sample outside note")
        require(abs(left-right) < .0001*8388608, "stereo disagreement")
        s.append(left/8388608)
    level = 10*math.log10(sum(v*v for v in s)/(b-a))
    pitches = []
    for center in range(lo-a+1680, hi-a-1680+1, 240):
        # Count one rising crossing per excursion, ignoring small recrossings near zero.
        threshold = max(map(abs, s[center-720:center+720])) * .1
        crossings = []
        armed = False
        for i in range(center-720, center+719):
            if s[i] < -threshold:
                armed = True
            if armed and s[i] <= 0 < s[i+1]:
                crossings.append(i - s[i]/(s[i+1]-s[i]))
                armed = False
        require(len(crossings) >= 3, "unclear pitch")
        hz = 48000 * (len(crossings)-1) / (crossings[-1]-crossings[0])
        pitches.append(69 + 12*math.log2(hz/440))
    return dict(edges=[a, b], db=level, pitch=pitches)


def check_gain(before, after, expected):
    actual = after["db"] - before["db"]
    require(abs(actual - expected) <= .5, f"gain {actual} dB, expected {expected}")


def check_sound(it, name, raw, changed, origin, spans, inverse, others=((), ()), boundary=None):
    a, b = spans
    x = observe(raw, origin, a, others[0])
    y = observe(changed, origin, b, others[1])
    old, new = [tuple((origin+i)*6 for i in r["edges"]) for r in (x, y)]
    require(len(raw) == len(changed) and len(others[0]) == len(others[1]), "bounce or note count changed")
    it.note(edit=name, inverse=inverse, before=x, after=y, expected_frames=spans)
    pairs = [(old, new)]
    for index, (u, v) in enumerate(zip(*others), 1):
        number = index + (u[0] > a[0]) * (1 + int(name == "split" and inverse))
        left, right = audible_edges(raw, origin, u), audible_edges(changed, origin, v)
        for label, l, r in (("audible", left, right), ("saved", u, v)):
            for edge, start, end in zip(("start", "end"), l, r):
                require(abs(end-start) <= 480, f"note {number} {label} {edge} changed by {end-start} frames")
        # Use the original time grid even if a saved marker also moved.
        prior, current = observe(raw, origin, u), observe(changed, origin, u)
        db = current["db"] - prior["db"]
        delta = max((abs(p-q) for p, q in zip(prior["pitch"], current["pitch"])))
        require(abs(db) <= .5, f"note {number} changed by {db} dB")
        require(delta <= .15, f"note {number} pitch changed by {delta} semitones")
        pairs.append(tuple(tuple((origin+i)*6 for i in edges) for edges in (left, right)))

    prefix = min(old[0], new[0])
    if name in ("gain", "vibrato"):
        require(raw[:prefix] == changed[:prefix], "PCM outside note changed before attack")
    for side in zip(*pairs):
        ordered = sorted(side)
        require(all(l[1] <= r[0] for l, r in zip(ordered, ordered[1:])), "unread: shared island")
    for old_range, new_range in pairs:
        for data, (lo, hi), (u, v) in ((changed, old_range, new_range), (raw, new_range, old_range)):
            require(all(quiet_frame(data, k) for k in range(lo, hi, 6) if not u <= k < v),
                    "occupied destination or sound left behind")

    # Walk the complement of the union. Allow mono differences only within ten milliseconds of a measured
    # edge, where the edge itself may lie, and below one 16-bit step (S02: 83 steps, 161 frames before an attack).
    stop = 0
    for lo, hi in sorted(r for pair in pairs for r in pair) + [(len(raw), len(raw))]:
        if stop < lo and raw[stop:lo] != changed[stop:lo]:
            for k in range(stop, lo, 6):
                if raw[k:k+6] != changed[k:k+6]:
                    near = (stop > 0 and k-stop < 480*6) or (lo < len(raw) and lo-k <= 480*6)
                    require(near and all(quiet_frame(data, k, 256) and data[k:k+3] == data[k+3:k+6]
                                         for data in (raw, changed)), f"PCM outside note changed at {k//6}")
        stop = max(stop, hi)
    if name in ("move", "start", "end"):
        direction = -1 if inverse else 1
        start, end = {"move": (1800, 1800), "start": (1800, 0), "end": (0, -1800)}[name]
        require(abs(y["edges"][0]-x["edges"][0]-direction*start) <= 480 and
                abs(y["edges"][1]-x["edges"][1]-direction*end) <= 480, "wrong audible movement")
        require(b[0]-a[0] == direction*start and abs(b[1]-a[1]-direction*end) <= 480,
                f"unexpected saved movement {spans}")
    for j in (0, 1):
        u, v = x["edges"][j], y["edges"][j]
        require(abs(v-u-(b[j]-a[j])) <= 480,
                f"edge {j} {u}->{v}, expected {a[j]}->{b[j]}")
    base, effect = (y, x) if inverse else (x, y)
    p, q = base["pitch"], effect["pitch"]
    if name == "gain":
        check_gain(base, effect, -6)
    elif name == "vibrato":
        # Logic subtracts its own pitch curve, which runs 7.5 ms behind the sound (R5z02b: 0.203 semitones are left
        # of 0.58, a quarter turn late; 0.085 once that is allowed for). As far as an edge may be off, so may the curve.
        center = sum(p)/len(p)

        def left(late):
            def curve(i):
                x = min(max(i - late/240, 0), len(p)-1)
                j = min(int(x), len(p)-2)
                return p[j] + (x-j)*(p[j+1]-p[j])
            return max(abs(v - (p[i]-curve(i)+center)) for i, v in enumerate(q))

        require(len(p) == len(q), "unread: pitch courses differ in length")
        deviation = min(map(left, range(-480, 481, 60)))
        require(max(p)-min(p) > .3 and deviation <= .15, f"vibrato deviation {deviation} semitones")
    elif name.startswith("drift"):
        delta = [v-u for u, v in zip(p, q)]
        if name == "drift_out":
            delta.reverse()
        require(abs(delta[0]-.6) <= .15 and abs(delta[-1]) <= .15 and
                all(-.15 <= d <= min([.6]+delta[:i])+.15 for i, d in enumerate(delta)), f"drift {delta}")
    elif name == "split":
        require(max(p)-min(p) <= .15 and abs(q[-1]-q[0]) > .3, "no audible change of boundary")
        idx = next(i for i, v in enumerate(q) if abs(v-q[-1]) < abs(v-q[0]))
        cut = a[0] + 1680 + idx*240
        require(abs(cut - boundary) <= 480, f"boundary at {cut}")


SOUND = {
    "gain": (0, dict(change=dict(gain_db=-6)), dict(change=dict(gain_db=0))),
    "move": (0, dict(field="flex_move", by_ticks=72), dict(field="flex_move", by_ticks=-72)),
    "start": (0, dict(field="flex_resize", start_by_ticks=72), dict(field="flex_resize", start_by_ticks=-72)),
    "end": (0, dict(field="flex_resize", end_by_ticks=-72), dict(field="flex_resize", end_by_ticks=72)),
    "vibrato": (2, dict(change=dict(vibrato_percent=0)), dict(change=dict(vibrato_percent=100))),
    "drift_in": (0, dict(change=dict(drift_in=.6)), dict(change=dict(drift_in=0))),
    "drift_out": (0, dict(change=dict(drift_out=.6)), dict(change=dict(drift_out=0))),
    "formant": (0, dict(change=dict(formant=50)), dict(change=dict(formant=0))),
    "split": (1, dict(field="flex_split"), dict(field="flex_merge")),
}


def foreground_tracks(it, arrange):
    it.ax.perform(arrange, "AXRaise")
    it.ax.set(arrange, "AXMain", True)
    time.sleep(.5)
    require(it.front() == it.L.LOGIC_BUNDLE and it.window() == arrange
            and it.get(it.app(), "AXMainWindow") == arrange, "Tracks window not main")


def prepare_bounce(it, acquire=None):
    # The click switch and the bounce can dirty both windows. Bind while
    # clean, then restore Tracks for the independent bounce.
    arrange = it.window()
    foreground_tracks(it, arrange)
    if acquire is not None:
        acquire()
        foreground_tracks(it, arrange)
    click_off(it)


def editor_legend(it, window, label, headers):
    # The editor numbers its own lanes from 1 even for Tracks row 4. With the region chosen last it says "on Track".
    def name(text):
        match = re.search(r'[“"](.+)[”"]\s*$', text or "")
        return match.group(1) if match else None

    selected = name(label)
    names = [name(it.get(e, "AXDescription")) for e in headers]
    return selected and names.count(selected) == 1 and sum(
        it.get(e, "AXRole") == "AXStaticText" and it.get(e, "AXDescription") in (selected, f"on Track {selected}")
        for e, _ in it.ax.walk(window, 16)) == 1


def editor(it, project):
    import objc
    from Foundation import NSBundle
    api = {}
    objc.loadBundleFunctions(NSBundle.bundleWithPath_(it.L.HISERVICES), api,
                             [("AXUIElementCopyAttributeNames", b"i@o^@"),
                              ("AXUIElementGetAttributeValueCount", b"i@@o^q"),
                              ("AXUIElementCopyElementAtPosition", b"i@ffo^@")])
    require(it.front() == it.L.LOGIC_BUNDLE, "Logic not frontmost")
    arrange = it.window()
    def track():
        data, head, _ = audio_source(project)
        return struct.unpack_from("<H", data, head+20)[0]

    index = track() - 1

    def target(stage):
        require(it.window() == arrange and it.get(it.app(), "AXMainWindow") == arrange,
                "lost foreground Tracks window")
        headers = it.headers(arrange)
        labels = [it.get(h, "AXDescription") for h in headers]
        regions = [e for e in it.regions(arrange) if it.get(e, "AXDescription") == "v030-tone2"]
        lanes = [it.get(it.get(e, "AXParent"), "AXDescription") for e in regions]
        rail = it.get(headers[0], "AXParent") if headers else None
        selected = list(it.get(rail, "AXSelectedChildren") or []) if rail else []
        it.note(stage=stage, main=it.get(arrange, "AXTitle"), saved_row=index + 1,
                headers=labels, region_lanes=lanes, selected_indices=it.read_tracks_selected(),
                selected_headers=[it.get(h, "AXDescription") for h in selected])
        require(0 <= index < len(headers) and labels[index] and labels.count(labels[index]) == 1
                and lanes == [labels[index]], f"saved row {index+1}, headers {labels}, lanes {lanes}")
        return rail, headers[index], selected, regions

    foreground_tracks(it, arrange)
    rail, header, selected, regions = target("foreground")
    if selected != [header]:
        # AXSelectedChildren returned success without moving this header on Logic 13.
        # Click only a hit-tested header background or its own name field.
        import Quartz as Q
        x, y, w, h = it.ax.frame(header)
        names = [e for e in it.ax.children(header) if it.get(e, "AXRole") == "AXTextField"
                 and it.get(e, "AXDescription") and it.get(e, "AXDescription") in it.get(header, "AXDescription")]
        points = [(x+w*u, y+h*v) for v in (.25, .5, .75) for u in (.65, .45, .8, .3)]
        if len(names) == 1 and it.ax.frame(names[0]):
            a, b, c, d = it.ax.frame(names[0])
            points.insert(0, (a+c/2, b+d/2))
        hits = []
        for point in points:
            status, hit = api["AXUIElementCopyElementAtPosition"](it.app(), *point, None)
            hits.append((point, status, it.get(hit, "AXRole") if hit else None))
            if status == 0 and hit is not None and (hit == header or names == [hit]):
                break
        else:
            raise RuntimeError(f"no verified header hit {hits}")
        it.note(header_frame=(x, y, w, h), header_hits=hits)
        require(it.front() == it.L.LOGIC_BUNDLE and it.window() == arrange
                and it.get(it.app(), "AXMainWindow") == arrange and it.headers(arrange)[index] == header
                and api["AXUIElementCopyElementAtPosition"](it.app(), *point, None) == (0, hit),
                "lost saved header before click")
        for kind in (Q.kCGEventLeftMouseDown, Q.kCGEventLeftMouseUp):
            event = Q.CGEventCreateMouseEvent(None, kind, point, Q.kCGMouseButtonLeft)
            Q.CGEventPost(Q.kCGHIDEventTap, event)
        time.sleep(.6)
        rail, header, selected, regions = target("header click")
    require(selected == [header] and it.read_tracks_selected() == [index],
            f"expected row {index+1}, selected {[it.get(e, 'AXDescription') for e in selected]}")
    if not it.get(regions[0], "AXSelected"):
        it.ax.set(regions[0], "AXSelected", True)
        time.sleep(.6)
    require(it.read_regions_selected() == 1 and it.get(regions[0], "AXSelected"), "wrong selection")

    def others():
        return [w for w in it.get(it.app(), "AXWindows") or [] if w != arrange
                and it.get(w, "AXRole") == "AXWindow"
                and Path(unquote(urlsplit(it.get(w, "AXDocument") or "").path)).resolve() == project
                and not it.L.control_bar_boxes(it.ax, w)]

    def editors():
        return [w for w in others()
                if any(it.get(e, "AXRole") == "AXPopUpButton" and it.get(e, "AXValue") == "Flex Pitch"
                       for e, _ in it.ax.walk(w, 8))]

    def within(seconds, ready):
        end = time.monotonic() + seconds
        while not ready() and time.monotonic() < end:
            time.sleep(.2)
        return ready()

    def item():
        # The entry is missing for a moment while Logic rebuilds the menu.
        return next((e for e, _ in it.ax.walk(it.get(it.app(), "AXMenuBar"), 3)
                     if it.get(e, "AXTitle") in ("Open Audio Track Editor", "오디오 트랙 편집기 열기")), None)

    def available():
        entry = item()
        return entry and it.get(entry, "AXEnabled")

    # Measured 12-31. The menu command is off as long as an editor window exists or is on its way. A project saved
    # with Tracks in front gets its editor back without the pitch side (no Flex Pitch menu), and raising the window
    # does not complete it: only a new editor does. Closing ends when the command comes on; raising Tracks before
    # that brought the closed window back.
    require(within(8, lambda: others() or available()), "neither an editor nor its menu command")
    if others():
        within(1.5, editors)
        prior, = others()
        lanes = [it.get(it.get(e, "AXParent"), "AXDescription") for e, _ in it.ax.walk(prior, 16)
                 if it.get(e, "AXRole") == "AXLayoutItem" and it.get(e, "AXDescription") == "v030-tone2"]
        whole = bool(editors())
        it.note(restored_editor_lanes=lanes, whole=whole, selected_header=it.get(header, "AXDescription"))
        if (not whole or len(lanes) != 1
                or not editor_legend(it, prior, it.get(header, "AXDescription"), it.headers(arrange))):
            close = it.get(prior, "AXCloseButton")
            require(close and it.get(close, "AXEdited") == 0 and it.window() == arrange
                    and it.get(it.app(), "AXMainWindow") == arrange and others() == [prior],
                    "cannot safely dismiss mismatched restored editor")
            require(it.ax.perform(close, "AXPress") == 0, "editor close failed")
            require(within(8, lambda: not others() and available()), "restored editor still open")
    if not others():
        require(it.window() == arrange and it.get(it.app(), "AXMainWindow") == arrange, "Tracks window not main")
        pressed = it.ax.perform(item(), "AXPress")
        it.note(editor_menu=pressed, opened=bool(within(8, editors)))
    window, = editors()
    doc = unquote(urlsplit(it.get(window, "AXDocument") or "").path)
    require(window != arrange and Path(doc).resolve() == project, "wrong editor document")
    it.ax.perform(window, "AXRaise")
    it.ax.set(window, "AXMain", True)
    time.sleep(1)
    require(it.get(it.app(), "AXMainWindow") == window, "editor did not become main")
    # Record the product's independent decision even when the census below fails.
    it.call("project.offline_read", dict(path=str(project)))

    def binding():
        require(it.front() == it.L.LOGIC_BUNDLE and it.get(it.app(), "AXMainWindow") == window,
                "wrong foreground editor")
        require(it.read_regions_selected() == 1, "ambiguous arrange selection")
        headers = it.headers()
        rail = it.get(headers[0], "AXParent")
        selected, = it.get(rail, "AXSelectedChildren") or []
        require(track() == index + 1, "saved track changed")
        label = it.get(selected, "AXDescription")
        require(0 <= index < len(headers) and headers[index] == selected and label
                and sum(it.get(e, "AXDescription") == label for e in headers) == 1, "track binding mismatch")
        for root in (arrange, window):
            doc = unquote(urlsplit(it.get(root, "AXDocument") or "").path)
            require(Path(doc).resolve() == project, "document changed")
            clip, = [e for e, _ in it.ax.walk(root, 16) if it.get(e, "AXRole") == "AXLayoutItem"
                     and it.get(e, "AXDescription") == "v030-tone2"]
            lane = it.get(clip, "AXParent")
            parent = it.get(lane, "AXParent")
            it.note(pane=it.get(root, "AXTitle"), header=label, region_lane=it.get(lane, "AXDescription"),
                    parent_role=it.get(parent, "AXRole") if parent else None,
                    parent_label=it.get(parent, "AXDescription") if parent else None)
            if root == arrange:
                content = it.content_area(arrange)
                # With the editor window in front, 13.0.1 names no parent for the lane; the content's own children do.
                require(content is not None and parent in (content, None) and lane in it.ax.children(content),
                        f"wrong track contents parent={it.get(parent, 'AXDescription')} "
                        f"expected={it.get(content, 'AXDescription') if content else None}")
            text = (it.get(clip, "AXHelp") or "").replace(" ", "")
            require(it.get(clip, "AXSelected") == 1 and it.get(lane, "AXRole") == "AXLayoutArea"
                    and (root == window or it.get(lane, "AXDescription") == label) and clip in it.ax.children(lane)
                    and text.startswith(("리전은2마디에서시작하여3마디에서끝납니다.,오디오리전",
                                         "Regionstartsat2barsandendsat3bars,Audioregion")), "wrong region placement")
        # 13.0.1 numbers the edited lane "Track 1 “Audio 1”" in the editor whatever the Tracks row
        # (measured: header "Track 4 “Audio 3”"), so the lane label binds nothing there. The editor's
        # track legend carries the track's own name: it must be the selected header's, and that name
        # must belong to one header only. Other region, other document and two regions fail above.
        require(editor_legend(it, window, label, headers),
                f"editor track legend does not name the selected track {label}")
        popup, = [e for e, _ in it.ax.walk(window, 12) if it.get(e, "AXRole") == "AXPopUpButton"
                  and it.get(e, "AXValue") == "Flex Pitch"]
        show, = [e for e, _ in it.ax.walk(window, 12) if it.get(e, "AXRole") == "AXCheckBox"
                 and (it.get(e, "AXHelp") or "").startswith(("Flex 보기/가리기", "Show/Hide Flex"))]
        require(it.get(popup, "AXEnabled") and it.get(show, "AXEnabled") and it.get(show, "AXValue") == 1,
                "inactive Flex controls")
    reads = []
    for _ in range(2):
        rows = []
        stack = [(window, 0)]
        while stack:
            e, depth = stack.pop()
            require(depth < 25 and len(rows) < 1500, "truncated editor")
            status, names = api["AXUIElementCopyAttributeNames"](e, None)
            require(status == 0, f"attribute names status {status}")
            status, children = it.ax.f["AXUIElementCopyAttributeValue"](e, "AXChildren", None)
            if status:
                count_status, count = api["AXUIElementGetAttributeValueCount"](e, "AXChildren", None)
                element = dict(index=len(rows), depth=depth, role=it.get(e, "AXRole"),
                               label=it.get(e, "AXDescription"), advertised="AXChildren" in names,
                               status=status, count_status=count_status, count=count)
                it.note(editor_children=element)
                # AXNoValue can be returned even by a node advertising AXChildren.
                require(status in (-25212, -25205) and (count_status in (-25212, -25205)
                        or (count_status == 0 and count == 0)), f"unresolved child list {element}")
            else:
                require(children is not None, "successful AXChildren read without a list")
                stack.extend((child, depth+1) for child in reversed(children))
            rows.append(dict(depth=depth, attributes=sorted(names), child_status=status,
                             **{key: str(it.get(e, key)) for key in
                                ("AXRole", "AXDescription", "AXTitle", "AXValue", "AXSelected", "AXHelp")}))
        reads.append(rows)
        (it.out / "editor.json").write_text(json.dumps(reads, ensure_ascii=False, default=str))
        binding()
    host, = it.AppKit.NSRunningApplication.runningApplicationsWithBundleIdentifier_(it.L.LOGIC_BUNDLE)
    bundle = NSBundle.bundleWithURL_(host.bundleURL())
    facts = dict(locale=it.locale(), version=bundle.objectForInfoDictionaryKey_("CFBundleShortVersionString"),
                 build=bundle.objectForInfoDictionaryKey_("CFBundleVersion"), reads=reads)
    (it.out / "editor.json").write_text(json.dumps(facts, ensure_ascii=False, default=str))
    require(facts["locale"] in ("en-US", "ko-KR") and reads[0] == reads[1], "unsupported locale or unstable editor")
    modes = [r for r in rows if r["AXRole"] == "AXPopUpButton" and r["AXValue"] == "Flex Pitch"]
    selected = [r for r in rows if r["AXRole"] == "AXLayoutItem" and r["AXDescription"] == "v030-tone2" and r["AXSelected"] in ("True", "1")]
    require(len(modes) == len(selected) == 1 and it.get(it.app(), "AXMainWindow") == window,
            f"editor modes={len(modes)}, selected items={len(selected)}")


def failure(exc, it):
    frames = traceback.extract_tb(exc.__cause__.__traceback__ if exc.__cause__ else exc.__traceback__)
    site = next((f for f in reversed(frames) if f.filename == __file__ and f.name != "require"), None)
    trace = frames[-4:]
    if site and site not in trace:
        trace.insert(0, site)
    where = " > ".join(f"{Path(f.filename).name}:{f.lineno}" for f in trace)
    detail = f"{where} {type(exc).__name__}: {exc}"
    try:
        if it is None:
            return detail
        ax, app = it.ax, it.app()
        get = ax.value
        visible = get(app, "AXWindows")
        if visible is None:
            return detail + " AXWindows unread"
        windows = []
        for window in list(visible)[:6]:
            row = {k: str(get(window, k)) for k in ("AXTitle", "AXDocument", "AXMain", "AXRole")}
            close = get(window, "AXCloseButton")
            row["edited"] = str(get(close, "AXEdited")) if close else None
            row["regions"] = []
            row["controls"] = []
            for i, (e, _) in enumerate(ax.walk(window, 16)):
                if i > 1800:
                    break
                role = get(e, "AXRole")
                if role == "AXLayoutItem" and get(e, "AXDescription") == "v030-tone2":
                    lane = get(e, "AXParent")
                    parent = get(lane, "AXParent") if lane else None
                    row["content"] = [str(get(parent, k)) for k in ("AXRole", "AXDescription")] if parent else None
                    row["regions"].append([str(get(lane, "AXDescription")) if lane else None,
                                           str(get(e, "AXSelected")), str(get(e, "AXHelp"))[:110]])
                if len(row["controls"]) >= 12 and role not in ("AXLayoutItem", "AXSheet", "AXDialog", "AXProgressIndicator"):
                    continue
                if role in ("AXSheet", "AXDialog", "AXProgressIndicator") or (
                    role == "AXLayoutItem" and get(e, "AXSelected")) or (
                    role in ("AXCheckBox", "AXPopUpButton") and
                    (role == "AXPopUpButton" or "Flex" in str(get(e, "AXHelp")))):
                    row["controls"].append([str(get(e, k))[:100] for k in
                        ("AXRole", "AXDescription", "AXHelp", "AXValue", "AXSelected", "AXEnabled")])
            windows.append(row)
        if it is not None:
            it.note(failure=detail, windows=windows)
        summary = [{key: row[key] for key in ("AXTitle", "AXMain", "edited", "regions", "content") if key in row} |
                   {"selected": [c[1] for c in row["controls"] if c[0] == "AXLayoutItem"],
                    "flex": [c[3:] for c in row["controls"] if "Flex" in c[2] or c[3] == "Flex Pitch"]}
                   for row in windows]
        return detail + " windows=" + json.dumps(summary, ensure_ascii=False)
    except TimeoutError:
        raise
    except Exception as read_error:
        return detail + f" window unread ({read_error!r})"


def run(it, work, fixture, passed, errors):
    @contextmanager
    def attempt(point):
        try:
            yield
        except TimeoutError:
            raise
        except Exception as exc:
            status = it.server.poll()
            if status is not None:
                # A write may already have landed. Stop before the stale-reference
                # case can change the source or issue more calls to a dead server.
                it.note(interrupted=point, server_pid=it.server.pid, server_exit=status,
                        saved_copies={str(f.relative_to(work)): digest(f.read_bytes())
                                      for f in work.glob("*.logicx/Alternatives/*/ProjectData")})
                raise RuntimeError(f"{point} server pid={it.server.pid} exited {status} during {type(exc).__name__}") from exc
            errors.append(point + " " + failure(exc, it))

    def call(op, **params):
        reply, failed = it.call(op, params)
        require(not failed, f"{op} {str(reply)[:240]}")
        return reply

    def inspect(project):
        before = saved(project)
        regions = call("project.offline_read", path=str(project))["project"]["regions"]
        region, = [r for r in regions if r.get("flex_notes")]
        for i, (start, length, pitch, ref) in enumerate(before["notes"]):
            item = region["flex_notes"][i]
            require(item["note"] == i+1 and item["source_frame"] == start and item["length_frames"] == length
                    and item["saved_note_ref"] == ref and item["saved_analysis_complete"]
                    and abs(item["pitch"] - pitch) < .001, f"saved note {i+1} disagrees with bytes")
        row, _, _ = region["flex_notes"]
        require(region.get("flex_analysis_status") == "saved" and
                all("note_ref" not in item for item in region["flex_notes"]), "qualified without a live editor")
        require(region["index"] == 2 and row["note"] == 1 and row["saved_analysis_complete"]
                and row["region_ref"] == before["region"] and row["saved_note_ref"] == before["ref"]
                and abs(row["pitch"] - before["pitch"]) < .001 and saved(project) == before,
                "saved bytes disagree with reading")
        it.note(independent_file=str(project), **before)
        return before

    def open_copy(project):
        require(it.osa("get count of documents") == "0", "unexpected open document")
        call("project.open", path=str(project), confirmed=True)
        it.pinned_document = str(project)
        it.ready(30)
        require(it.osa("get path of every document") == str(project), "open document mismatch")

    def render(project, name):
        before = saved(project)
        open_copy(project)
        foreground_tracks(it, it.window())
        click_off(it)
        target = work / (name + ".wav")
        require(not target.exists(), f"preexisting bounce {target}")
        started = time.time_ns()
        reply = call("project.bounce", path=str(project), range="project", output_dir=str(work), filename=name,
                     file_type="wav", bit_depth="24", sample_rate=48000)
        pending = (reply.get("state") == "B" and reply.get("failure_stage") == "result_incomplete"
                   and reply.get("bounce_fired") is True and not target.exists())
        if pending:
            with attempt(name + "_delivery"):
                pending_audio(it, project, target, started, "open")
        call("project.close", path=str(project), saving="no", confirmed=True)
        require(it.osa("get count of documents") == "0", "project still open")
        require(saved(project) == before, "bounce changed the saved analysis or recording")
        with attempt(name + "_pcm"):
            if pending:
                target = pending_audio(it, project, target, started, "closed")
            else:
                require(reply.get("verified") is True and target.is_file() and not target.is_symlink(),
                        f"bounce not delivered {reply.get('state')} {reply.get('failure_stage')} {reply.get('hint')}")
            clip, hz, witnesses = frequency(target, fixture / "Media/Audio Files/v030-tone2.wav")
            it.note(independent_bounce=name, witnesses=witnesses, clip_sha256=digest(clip.read_bytes()), hz=hz)
            return clip, hz
        return None, None

    def edit(source, destination, observation, delta):
        require(inspect(source) == observation, "stale source")
        reply = call("project.offline_edit", source=str(source), destination=str(destination), confirmed=True,
                     edits=[dict(field="flex_notes", region="#2", note=1, change=dict(pitch_by=delta))])
        require(reply.get("saved_values_verified") is True and reply.get("verified") is False,
                f"expected saved-only verification {str(reply)[:240]}")
        result = inspect(destination)
        require(result["identity"] == observation["identity"] and result["shift"] == observation["shift"] + delta
                and result["ref"] != observation["ref"] and saved(source) == observation, "note or source mismatch")
        return result

    require(it.osa("get count of documents") == "0", "close all projects before running")
    source, changed, restored = [work / (name+".logicx") for name in ("Source", "Changed", "Restored")]
    shutil.copytree(fixture, source)
    original = saved(source)
    with attempt("saved_region_note"):
        require(inspect(source) == original, "unstable source")
        require(original["shift"] == 0 and inspect(source) == original, "unstable or already edited")
        passed.add("saved_region_note")
    if "saved_region_note" not in passed:
        return
    first = base = None
    with attempt("before_bounce"):
        first, base = render(source, "before")
    with attempt("analysed_pitch"):
        require(base is not None, "baseline PCM unread")
        require(abs(69 + 12*math.log2(base/440) - original["pitch"]) < .15, f"baseline {base} Hz")
        passed.add("analysed_pitch")
    if it.osa("get count of documents") != "0":
        return
    head = int(original["region"].split("_")[-1])
    denied = work / "Denied.logicx"
    with attempt("incomplete_refusal"):
        damaged = work / "Damaged.logicx"
        shutil.copytree(source, damaged)
        data_file, = (damaged / "Alternatives").glob("*/ProjectData")
        malformed = bytearray(data_file.read_bytes())
        malformed[head+327] = 0
        data_file.write_bytes(malformed)
        call("project.offline_read", path=str(damaged))
        refusal, refused = it.call("project.offline_edit", dict(source=str(damaged), destination=str(denied),
                              confirmed=True, edits=[dict(field="flex_notes", region="#2", note=1, change=dict(pitch_by=2))]))
        require(refused and "missing_flex_end" in str(refusal) and not denied.exists()
                and data_file.read_bytes() == malformed, f"unexpected refusal or write {str(refusal)[:200]}")
        passed.add("incomplete_refusal")
    second = None
    with attempt("same_note_shift"):
        second = edit(source, changed, original, 2)
        passed.add("same_note_shift")
    # Keep the same path, ordinal, timing and valid end marker. Replace only
    # the detected centre on the now disposable original copy.
    with attempt("stale_refusal"):
        require(it.osa("get count of documents") == "0" and saved(source) == original,
                "cannot replace an open or changed analysis")
        data_file, = (source / "Alternatives").glob("*/ProjectData")
        changed_analysis = bytearray(data_file.read_bytes())
        struct.pack_into("<f", changed_analysis, head+120, original["pitch"] + 1)
        data_file.write_bytes(changed_analysis)
        fresh = saved(source)
        require(fresh["ref"] != original["ref"], "generation did not change")
        for selector in [dict(note=1), dict(saved_note_ref=original["ref"])]:
            refusal, refused = it.call("project.offline_edit", dict(source=str(source), destination=str(denied),
                                      confirmed=True, edits=[dict(field="flex_notes", region="#2",
                                                                  change=dict(pitch_by=2), **selector)]))
            require(refused and not denied.exists() and saved(source) == fresh, f"unsafe selector {selector}")
            if "note" in selector:
                require("stale saved Flex target" in str(refusal), f"unrelated refusal {refusal}")
        require(inspect(source) == fresh, "replacement analysis did not read back")
        passed.add("stale_refusal")
    after = hz = None
    if second is not None:
        with attempt("after_bounce"):
            after, hz = render(changed, "after")
        with attempt("rendered_shift"):
            require(base and hz, "before or after PCM unread")
            delta = 12*math.log2(hz/base)
            require(abs(delta-2) < .1, f"rendered {delta:.3f} semitones")
            passed.add("rendered_shift")
        with attempt("f0_readback"):
            require(first and after, "before or after PCM unread")
            result = call("audio.compare_spectra", before_path=str(first), after_path=str(after),
                          output_root=str(work), comparison_mode="dominant_peak")
            require(all(result[key]["artifactFingerprint"] == "sha256:" + digest(path.read_bytes())
                        for key, path in (("before", first), ("after", after))), "artifact binding mismatch")
            check_f0(result, base, hz)
            passed.add("f0_readback")
        with attempt("inverse"):
            inverse = edit(changed, restored, second, -2)
            _, back = render(restored, "restored")
            require(base and hz and back, "inverse PCM comparison unavailable")
            require(inverse["shift"] == 0 and abs(12*math.log2(back/base)) < .1, f"inverse {back} Hz")
            passed.add("inverse")

    # F1 is a separate acquisition on a fresh copy. No editor state is a
    # prerequisite for reading, editing or rendering the saved project.
    live = work / "Editor.logicx"
    with attempt("editor_mode_selection"):
        shutil.copytree(fixture, live)
        # Product bounces reopen the saved copy without the probe's UI
        # overrides. Give them the same click-free recording as before.wav.
        open_copy(live)
        try:
            prepare_bounce(it)
            call("project.save", path=str(live))
        finally:
            call("project.close", path=str(live), saving="no", confirmed=True)
        observed = inspect(live)
        require(observed["identity"] == original["identity"] and observed["shift"] == original["shift"],
                "saving click-off changed the fixture analysis")
        open_copy(live)
        editor(it, live)
        region, = [r for r in call("project.offline_read", path=str(live))["project"]["regions"]
                   if r.get("flex_analysis_status") == "editor_bound"]
        row = region["flex_notes"][0]
        require(row["saved_note_ref"] == observed["ref"] and row.get("note_ref")
                and saved(live) == observed, "live note binding mismatch")
        call("project.close", path=str(live), saving="no", confirmed=True)
        require(it.osa("get count of documents") == "0", "editor document still open")
        passed.add("editor_mode_selection")
    if "editor_mode_selection" in passed:
        with attempt("live_reference"):
            destination = work / "Qualified.logicx"
            reply = call("project.offline_edit", source=str(live), destination=str(destination), confirmed=True,
                         edits=[dict(field="flex_notes", region="#2", note_ref=row["note_ref"], change=dict(pitch_by=2))])
            current = inspect(destination)
            require(reply.get("verified") is True and current["identity"] == observed["identity"]
                    and current["shift"] == 2 and saved(live) == observed, "qualified edit mismatch")
            _, measured = render(destination, "qualified")
            require(base and measured and abs(12*math.log2(measured/base)-2) < .1, "live render mismatch")
            check_render(reply["flex_render"], base, measured)
            passed.add("live_reference")

        def read_editor_note(project, index):
            expected, _, _ = note_bytes(project, index)
            editor(it, project)
            bound, = [r for r in call("project.offline_read", path=str(project))["project"]["regions"]
                      if r.get("flex_analysis_status") == "editor_bound"]
            item = bound["flex_notes"][index]
            require(item["saved_note_ref"] == expected, "wrong live note")
            return item

        def acquire(project, index):
            open_copy(project)
            try:
                return read_editor_note(project, index)
            finally:
                call("project.close", path=str(project), saving="no", confirmed=True)

        # Acquire the inverse reference in the same opening as the independent
        # bounce. A missing reference must not discard the forward recording.
        inverse_refs = {}

        def independent_pcm(project, name, inverse_index=None):
            before = audio_source(project)
            open_copy(project)
            try:
                def acquire_inverse():
                    with attempt(name + "_inverse_reference"):
                        inverse_refs[project] = read_editor_note(project, inverse_index)["note_ref"]

                prepare_bounce(it, acquire_inverse if inverse_index is not None else None)
                call("project.bounce", path=str(project), range="project", output_dir=str(work),
                     filename=name, file_type="wav", bit_depth="24", sample_rate=48000)
            finally:
                call("project.close", path=str(project), saving="no", confirmed=True)
            require(audio_source(project) == before, "analysis changed during bounce")
            return pcm(work / (name + ".wav"))

        # Locate the original by the independently identified first-note clip.
        raw = origin = None
        with attempt("sound_baseline"):
            require(first is not None, "baseline clip missing")
            raw = pcm(first.with_name(first.name.removesuffix("-note.wav") + ".wav"))
            clip = pcm(first)
            origins = [o for o in (0, 96000) if raw[(o+7200)*6:(o+24000)*6] == clip]
            origin, = origins
        refs = region["flex_notes"]
        for name, (index, forward, backward) in SOUND.items():
            src = live
            current = work / (name + ".logicx")
            restored = work / (name + "_inverse.logicx")
            with attempt(name + "_setup"):
                ref = refs[index]["note_ref"]
                require(refs[index]["saved_note_ref"] == note_bytes(src, index)[0], "stale note")
                boundary = None
                prior = raw
                if name != "formant":
                    require(origin is not None, "baseline PCM unavailable")
                if name == "split":
                    # A split keeps correction on the first half only. Set up
                    # a 0.47 semitone contrast on the steady second tone.
                    src = work / "Corrected.logicx"
                    call("project.offline_read", path=str(live))
                    call("project.offline_edit", source=str(live), destination=str(src), confirmed=True,
                         edits=[dict(field="flex_notes", region="#2", note=2, change=change)
                                for change in (dict(pitch_by=.18), dict(correction_percent=100))])
                    item = acquire(src, index)
                    ref = item["note_ref"]
                    _, lo, hi = note_bytes(src, index)
                    tick, boundary = split_point(region["start_tick"], item["tick"], lo, hi)
                    forward = dict(forward, tick=tick)
                    prior = independent_pcm(src, "corrected")
            if any(e.startswith(name + "_setup ") for e in errors):
                continue
            for inverse, spec in enumerate((forward, backward)):
                point = ("join" if name == "split" else name + "_inverse") if inverse else name
                with attempt(point):
                    if inverse:
                        src, current = current, restored
                        require(src.exists() and (name == "formant" or prior is not None), "forward copy or PCM missing")
                        ref = inverse_refs.get(src) or acquire(src, index)["note_ref"]
                    edit_row = dict({"field": "flex_notes", "region": "#2", "note_ref": ref}, **spec)
                    old = audio_source(src)
                    reply, failed = it.call("project.offline_edit", dict(source=str(src), destination=str(current),
                                            confirmed=True, edits=[edit_row]))
                    require(old == audio_source(src) and current.exists(), f"source or copy lost {reply.get('error')}")
                    if name == "formant":
                        data, head, _ = audio_source(current)
                        actual = struct.unpack_from("<f", data, head+80+72)[0]
                        require(not failed and actual == (0 if inverse else .5) and reply.get("state") == "B"
                                and "timbre" in reply.get("flex_render_unread", ""), f"formant {actual}")
                    else:
                        def layout(project):
                            pair = name == "split" and project == work / "split.logicx"
                            notes = [note_bytes(project, j)[1:] for j in range(4 if pair else 3)]
                            last = index + int(pair)
                            return (notes[index][0], notes[last][1]), notes[:index] + notes[last+1:]

                        spans, others = zip(layout(src), layout(current))
                        before_pcm, prior = prior, None
                        it.note(sound_pair=point, origin=origin, spans=spans, others=others, boundary=boundary)
                        actual = independent_pcm(current, point, None if inverse else index)
                        prior = actual
                        if name == "gain" and not inverse:
                            with attempt("wrong_expectation"):
                                x = observe(before_pcm, origin, spans[0])
                                y = observe(actual, origin, spans[1])
                                check_gain(x, y, -6)
                                try:
                                    check_gain(x, y, 6)
                                except RuntimeError:
                                    passed.add("wrong_expectation")
                                else:
                                    raise RuntimeError("accepted +6 dB for a -6 dB bounce")
                        check_sound(it, name, before_pcm, actual, origin, spans, inverse, others, boundary)
                        require(not failed and reply.get("verified") and reply.get("state") == "A"
                                and reply.get("flex_render"), f"no render proof {reply.get('flex_render_unread', reply.get('hint'))}")
                    passed.add(point)

        with attempt("live_stale_refusal"):
            require(it.osa("get count of documents") == "0" and saved(live) == observed, "lost editor copy")
            file, = (live / "Alternatives").glob("*/ProjectData")
            changed_analysis = bytearray(file.read_bytes())
            struct.pack_into("<f", changed_analysis, int(observed["region"].split("_")[-1])+120, observed["pitch"]+1)
            file.write_bytes(changed_analysis)
            require(saved(live)["ref"] != observed["ref"], "same analysis")
            refusal, refused = it.call("project.offline_edit", dict(source=str(live), destination=str(denied),
                confirmed=True, edits=[dict(field="flex_notes", region="#2", note_ref=row["note_ref"], change=dict(pitch_by=2))]))
            require(refused and "stale or ambiguous Flex reference" in str(refusal)
                    and not denied.exists() and file.read_bytes() == changed_analysis, f"unsafe live reference {refusal}")
            passed.add("live_stale_refusal")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--binary", required=True)
    parser.add_argument("--out", type=Path, required=True)
    args = parser.parse_args()
    points = "source_audio saved_region_note rendered_shift analysed_pitch same_note_shift incomplete_refusal stale_refusal f0_readback inverse editor_mode_selection live_reference live_stale_refusal cleanup".split()
    points.extend(SOUND)
    points.extend("join" if name == "split" else name + "_inverse" for name in SOUND)
    points.append("wrong_expectation")
    passed, errors = set(), []
    it = work = None

    def timeout(*_):
        raise TimeoutError("probe deadline")

    signal.signal(signal.SIGALRM, timeout)
    signal.alarm(1000)
    try:
        default = Path.home() / ".hermes/cache/logic-cto/train-e-live/fixture/FlexPitch.logicx"
        fixture = Path(os.environ.get("FLEX_305_FIXTURE", default)).resolve(strict=True)
        _, _, source_sha = audio_source(fixture)
        passed.add("source_audio")
        require(saved(fixture)["shift"] == 0, "fixture is already edited")
        out = args.out.resolve()
        require(fixture not in out.parents and fixture != out, "output inside fixture")
        out.mkdir(parents=True, exist_ok=True)
        require(not any(out.iterdir()), f"output directory is not empty: {out}")
        it = Live(args.binary, out, False)
        it.note(source_audio_sha256=source_sha)
        it.start()
        work = Path(tempfile.mkdtemp(dir=out))
        run(it, work, fixture, passed, errors)
    except Exception as exc:
        errors.append(failure(exc, it))
    finally:
        signal.alarm(65)
        try:
            if work:
                owned = {str(work / (name+".logicx")) for name in ("Source", "Changed", "Restored", "Denied", "Editor", "Qualified", "Damaged")}
                owned.update(str(work / (name+".logicx")) for name in [*SOUND, "Corrected", *(n+"_inverse" for n in SOUND)])
                if it.osa("get count of documents") == "1" and it.osa("get path of every document") in owned:
                    path = it.osa("get path of every document")
                    require(path in owned, "lost cleanup identity")
                    it.call("project.close", dict(path=path, saving="no", confirmed=True))
                require(it.osa("get count of documents") == "0", f"cannot verify closure, retained {work}")
                if it.server.poll() is None:
                    try:
                        it.server.stdin.close()
                    except BrokenPipeError:
                        pass  # wait for confirmed exit before deleting any copies
                it.server.wait(15)
                require(it.osa("get count of documents") == "0", "document opened during shutdown")
                if errors:
                    # Keep independent renders for offline diagnosis after removing project copies.
                    renders = out / "renders"
                    renders.mkdir()
                    for wav in work.glob("*.wav"):
                        wav.rename(renders / wav.name)
                shutil.rmtree(work)
                require(not work.exists(), f"residual {work}")
                passed.add("cleanup")
        except Exception as exc:
            errors.append(failure(exc, it))
        finally:
            if it:
                if it.server and it.server.poll() is None:
                    it.server.terminate()
                it.record.close()
            signal.alarm(0)
    for point in points:
        if point in passed:
            print("PASS", point)
        else:
            relevant = [e for e in errors if e.startswith(point + " ")]
            if point in ("live_reference", "live_stale_refusal") and "editor_mode_selection" not in passed:
                relevant = [e for e in errors if e.startswith("editor_mode_selection ")]
            if point in ("analysed_pitch", "rendered_shift", "inverse", "f0_readback"):
                relevant = [e for e in errors if e.startswith(("before_pcm ", "before_bounce ", "after_pcm ",
                                                               "after_bounce ", "restored_pcm "))] or relevant
            print("FAIL", point, " ".join(relevant or errors).replace("\n", " "))
    print(f"RESULT {len(passed)}/{len(points)}")
    return int(len(passed) != len(points))


if __name__ == "__main__":
    raise SystemExit(main())
