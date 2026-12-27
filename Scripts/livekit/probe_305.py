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
from pathlib import Path
import shutil
import signal
import struct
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


def saved(bundle):
    """Find the prepared region by placement, source frames and end anchor."""
    path, = (bundle / "Alternatives").glob("*/ProjectData")
    require(path.stat().st_size < 128 << 20, "ProjectData too large")
    data = path.read_bytes()
    require(data[:4] == b"\x23G\xc0\xab" and len(data) < 128 << 20, "unexpected ProjectData")
    found, tempos = [], []
    at = 24
    while at + 36 <= len(data):
        end = at + 36 + struct.unpack_from("<I", data, at + 28)[0]
        require(end <= len(data), "truncated record")
        if data[at:at+4] == b"gnoS":
            tempos.append(struct.unpack_from("<I", data, at+36+110)[0])
        if data[at:at+4] == b"qSvE":
            for head in range(at+36, end-399, 16):
                note = head + 80
                if data[head:head+2] != b"\x24\0" or data[note+7] != 0xaa:
                    continue
                frames = [struct.unpack_from("<I", data, note+80*i)[0] for i in range(4)]
                require(frames == [2304, 31024, 59734, 88200] and data[note+246] & 127 == 3
                        and all(data[note+80*i+7] == 0xaa for i in range(4))
                        and all(data[note+80*i+5] & 64 for i in range(3))
                        and struct.unpack_from("<I", data, head+4)[0] == 38400, f"wrong analysis {frames}")
                found.append((head, note))
        at = end
    require(len(found) == 1 and tempos == [1200000], f"unexpected regions or tempo {found}, {tempos}")
    head, note = found[0]
    block = data[note:note+80]
    frame, length = (struct.unpack_from("<I", block, k)[0] for k in (0, 16))
    correction, shift = struct.unpack_from("<ff", block, 28)
    detected = struct.unpack_from("<f", block, 40)[0]
    require(length > 0 and correction == 0 and 0 < detected < 128, "invalid length, correction or pitch")
    region = f"flex_{digest(data)}_{head}"
    identity = (data[head+4:head+8], data[head+16:head+18], data[head+40:head+48],
                frame, length, block[10:16], detected, block[20:22], block[48:52], block[64:68], block[72:],
                tuple(data[i:i+6] + bytes([data[i+6] & 127]) + data[i+7:i+80]
                      for i in range(note+80, note+320, 80)))
    return dict(track=struct.unpack_from("<H", data, head+20)[0], region=region, ref=f"{region}_{frame}_{digest(block)}", identity=identity,
                shift=shift, pitch=detected+shift)


def contour(wav, frame, origin=0):
    # The third note has vibrato. Measure local periods over 25 ms, at the
    # same source times in both files, before comparing the two contours.
    rate = wav.getframerate()
    width = rate // 40
    samples = []
    for step in range(2, 10):
        wav.setpos(origin + round(rate * (frame / 44100 + step / 20)))
        try:
            samples.append(estimate(wav.readframes(width + 402), rate, (0,), width, wav.getsampwidth()))
        except RuntimeError as exc:
            samples.append(str(exc))
    return samples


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


def foreground_tracks(it, arrange):
    it.ax.perform(arrange, "AXRaise")
    it.ax.set(arrange, "AXMain", True)
    time.sleep(.5)
    require(it.front() == it.L.LOGIC_BUNDLE and it.window() == arrange
            and it.get(it.app(), "AXMainWindow") == arrange, "Tracks window not main")


def editor(it, project):
    import objc
    from Foundation import NSBundle
    api = {}
    objc.loadBundleFunctions(NSBundle.bundleWithPath_(it.L.HISERVICES), api,
                             [("AXUIElementCopyAttributeNames", b"i@o^@"),
                              ("AXUIElementCopyElementAtPosition", b"i@ffo^@")])
    require(it.front() == it.L.LOGIC_BUNDLE, "Logic not frontmost")
    arrange = it.window()
    index = saved(project)["track"] - 1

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

    def editors():
        return [w for w in it.get(it.app(), "AXWindows") or [] if w != arrange and
                any(it.get(e, "AXRole") == "AXPopUpButton" and it.get(e, "AXValue") == "Flex Pitch"
                    for e, _ in it.ax.walk(w, 8))]

    if not editors():
        menu = it.get(it.app(), "AXMenuBar")
        item, = [e for e, _ in it.ax.walk(menu, 3)
                 if it.get(e, "AXTitle") in ("Open Audio Track Editor", "오디오 트랙 편집기 열기")]
        require(it.get(item, "AXEnabled"), "editor menu unavailable")
        it.ax.perform(item, "AXPress")
        time.sleep(2)
    window, = editors()
    doc = unquote(urlsplit(it.get(window, "AXDocument") or "").path)
    require(window != arrange and Path(doc).resolve() == project, "wrong editor document")
    it.ax.perform(window, "AXRaise")
    it.ax.set(window, "AXMain", True)
    time.sleep(1)
    def binding():
        require(it.front() == it.L.LOGIC_BUNDLE and it.get(it.app(), "AXMainWindow") == window,
                "wrong foreground editor")
        require(it.read_regions_selected() == 1, "ambiguous arrange selection")
        headers = it.headers()
        rail = it.get(headers[0], "AXParent")
        selected, = it.get(rail, "AXSelectedChildren") or []
        require(saved(project)["track"] == index + 1, "saved track changed")
        label = it.get(selected, "AXDescription")
        require(0 <= index < len(headers) and headers[index] == selected and label
                and sum(it.get(e, "AXDescription") == label for e in headers) == 1, "track binding mismatch")
        for root in (arrange, window):
            doc = unquote(urlsplit(it.get(root, "AXDocument") or "").path)
            require(Path(doc).resolve() == project, "document changed")
            clip, = [e for e, _ in it.ax.walk(root, 16) if it.get(e, "AXRole") == "AXLayoutItem"
                     and it.get(e, "AXDescription") == "v030-tone2"]
            lane = it.get(clip, "AXParent")
            if root == arrange:
                parent = it.get(lane, "AXParent")
                require(it.L.matches(it.get(parent, "AXDescription"), "trackContentExplicit"), "wrong track contents")
            text = (it.get(clip, "AXHelp") or "").replace(" ", "")
            require(it.get(clip, "AXSelected") == 1 and it.get(lane, "AXRole") == "AXLayoutArea"
                    and it.get(lane, "AXDescription") == label and clip in it.ax.children(lane)
                    and text.startswith(("리전은2마디에서시작하여3마디에서끝납니다.,오디오리전",
                                         "Regionstartsat2barsandendsat3bars,Audioregion")), "wrong region placement")
        popup, = [e for e, _ in it.ax.walk(window, 12) if it.get(e, "AXRole") == "AXPopUpButton"
                  and it.get(e, "AXValue") == "Flex Pitch"]
        show, = [e for e, _ in it.ax.walk(window, 12) if it.get(e, "AXRole") == "AXCheckBox"
                 and (it.get(e, "AXHelp") or "").startswith(("Flex 보기/가리기", "Show/Hide Flex"))]
        require(it.get(popup, "AXEnabled") and it.get(show, "AXEnabled") and it.get(show, "AXValue") == 1,
                "inactive Flex controls")
    reads = []
    for _ in range(2):
        binding()
        rows = []
        for e, depth in it.ax.walk(window, 25):
            require(depth < 25 and len(rows) < 1500, "truncated editor")
            status, names = api["AXUIElementCopyAttributeNames"](e, None)
            require(status == 0, f"attribute names status {status}")
            status, children = it.ax.f["AXUIElementCopyAttributeValue"](e, "AXChildren", None)
            require(status == 0 or (status == -25212 and "AXChildren" not in names), f"child status {status}")
            rows.append(dict(depth=depth, attributes=sorted(names), child_status=status,
                             **{key: str(it.get(e, key)) for key in
                                ("AXRole", "AXDescription", "AXTitle", "AXValue", "AXSelected", "AXHelp")}))
        reads.append(rows)
    host = it.AppKit.NSRunningApplication.runningApplicationsWithBundleIdentifier_(it.L.LOGIC_BUNDLE)[0]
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
    frames = traceback.extract_tb(exc.__traceback__)
    where = " > ".join(f"{Path(f.filename).name}:{f.lineno}" for f in frames[-4:])
    detail = f"{where} {type(exc).__name__}: {exc}"
    try:
        if it is None:
            import logic_live_ax as live_ax
            ax = live_ax.AX()
            app = ax.f["AXUIElementCreateApplication"](live_ax.logic_pid())
        else:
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
        summary = [{key: row[key] for key in ("AXTitle", "AXMain", "edited", "regions")} |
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
            errors.append(point + " " + failure(exc, it))

    def call(op, **params):
        reply, failed = it.call(op, params)
        require(not failed, f"{op} {str(reply)[:240]}")
        return reply

    def inspect(project):
        before = saved(project)
        regions = call("project.offline_read", path=str(project))["project"]["regions"]
        region, = [r for r in regions if r.get("flex_notes")]
        row, _, _ = region["flex_notes"]
        require(region.get("flex_analysis_status") == "saved" and
                all("note_ref" not in item for item in region["flex_notes"]), "qualified without a live editor")
        require(region["index"] == 2 and row["note"] == 1 and row["saved_analysis_complete"]
                and row["region_ref"] == before["region"] and row["saved_note_ref"] == before["ref"]
                and abs(row["pitch"] - before["pitch"]) < .001 and saved(project) == before,
                "saved bytes disagree with reading")
        it.note(independent_file=str(project), **before)
        return before

    refs = {}

    def render(project, name):
        call("project.open", path=str(project), confirmed=True)
        it.pinned_document = str(project)
        it.ready(30)
        require(it.osa("get path of every document") == str(project), "open document mismatch")
        if name != "restored":
            with attempt("editor_mode_selection"):
                editor(it, project)
                observed = saved(project)
                region, = [r for r in call("project.offline_read", path=str(project))["project"]["regions"]
                           if r.get("flex_analysis_status") == "editor_bound"]
                row = region["flex_notes"][0]
                require(row["saved_note_ref"] == observed["ref"] and row.get("note_ref")
                        and saved(project) == observed, "live note binding mismatch")
                refs[project] = row["note_ref"]
                passed.add("editor_mode_selection")
        foreground_tracks(it, it.window())
        call("project.bounce", path=str(project), range="project", output_dir=str(work), filename=name, file_type="wav",
             bit_depth="24", sample_rate=48000)
        call("project.close", path=str(project), saving="no", confirmed=True)
        require(it.osa("get count of documents") == "0", "project still open")
        with attempt(name + "_pcm"):
            clip, hz, witnesses = frequency(work / (name + ".wav"), fixture / "Media/Audio Files/v030-tone2.wav")
            it.note(independent_bounce=name, witnesses=witnesses, clip_sha256=digest(clip.read_bytes()), hz=hz)
            return clip, hz
        return None, None

    def edit(source, destination, observation, delta):
        require(saved(source) == observation, "stale source")
        reply = call("project.offline_edit", source=str(source), destination=str(destination), confirmed=True,
                     edits=[dict(field="flex_notes", region="#2", note_ref=refs[source], change=dict(pitch_by=delta))])
        require(reply.get("verified") is True and reply.get("flex_render"), "no bound render evidence")
        result = inspect(destination)
        require(result["identity"] == observation["identity"] and result["shift"] == observation["shift"] + delta
                and result["ref"] != observation["ref"] and saved(source) == observation, "note or source mismatch")
        return result, reply["flex_render"]

    require(it.osa("get count of documents") == "0", "close all projects before running")
    require(fixture.suffix == ".logicx" and not any(p.is_symlink() for p in fixture.rglob("*")),
            "need self-contained .logicx without links")
    source, changed, restored = [work / (name+".logicx") for name in ("Source", "Changed", "Restored")]
    shutil.copytree(fixture, source)
    original = saved(source)
    with attempt("saved_region_note"):
        require(inspect(source) == original, "unstable source")
        require(original["shift"] == 0 and inspect(source) == original, "unstable or already edited")
        passed.add("saved_region_note")
    first = base = None
    with attempt("before_bounce"):
        first, base = render(source, "before")
    with attempt("analysed_pitch"):
        require(base is not None, "baseline PCM unread")
        require(abs(69 + 12*math.log2(base/440) - original["pitch"]) < .15, f"baseline {base} Hz")
        passed.add("analysed_pitch")
    if source not in refs or it.osa("get count of documents") != "0":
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
        refusal, refused = it.call("project.offline_edit", dict(source=str(damaged), destination=str(denied),
                              confirmed=True, edits=[dict(field="flex_notes", region="#2", note_ref=refs[source], change=dict(pitch_by=2))]))
        require(refused and "missing_flex_end" in str(refusal) and not denied.exists()
                and data_file.read_bytes() == malformed, f"unexpected refusal or write {str(refusal)[:200]}")
        passed.add("incomplete_refusal")
    second = None
    with attempt("same_note_shift"):
        second, shift_render = edit(source, changed, original, 2)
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
        for selector in [dict(note_ref=refs[source]), dict(note=1), dict(saved_note_ref=original["ref"])]:
            refusal, refused = it.call("project.offline_edit", dict(source=str(source), destination=str(denied),
                                      confirmed=True, edits=[dict(field="flex_notes", region="#2",
                                                                  change=dict(pitch_by=2), **selector)]))
            require(refused and not denied.exists() and saved(source) == fresh, f"unsafe selector {selector}")
            if "note_ref" in selector:
                require("stale or ambiguous Flex reference" in str(refusal), f"unrelated refusal {refusal}")
        require(inspect(source) == fresh, "replacement analysis did not read back")
        passed.add("stale_refusal")
    if second is None:
        return
    after = hz = None
    with attempt("after_bounce"):
        after, hz = render(changed, "after")
    with attempt("rendered_shift"):
        require(base and hz, "before or after PCM unread")
        delta = 12*math.log2(hz/base)
        require(abs(delta-2) < .1, f"rendered {delta:.3f} semitones")
        check_render(shift_render, base, hz)
        passed.add("rendered_shift")
    with attempt("f0_readback"):
        require(first and after, "before or after PCM unread")
        result = call("audio.compare_spectra", before_path=str(first), after_path=str(after),
                      output_root=str(work), comparison_mode="dominant_peak")
        require(all(result[key]["artifactFingerprint"] == "sha256:" + digest(path.read_bytes())
                    for key, path in (("before", first), ("after", after))), "artifact binding mismatch")
        check_f0(result, base, hz)
        passed.add("f0_readback")
    if changed not in refs or it.osa("get count of documents") != "0":
        return
    inverse, inverse_render = edit(changed, restored, second, -2)
    _, back = render(restored, "restored")
    require(base and hz and back, "inverse PCM comparison unavailable")
    require(inverse["shift"] == 0 and abs(12*math.log2(back/base)) < .1, f"inverse {back} Hz")
    check_render(inverse_render, hz, back)
    passed.add("inverse")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--binary", required=True)
    parser.add_argument("--out", type=Path, required=True)
    args = parser.parse_args()
    points = "saved_region_note incomplete_refusal stale_refusal editor_mode_selection analysed_pitch same_note_shift rendered_shift f0_readback inverse cleanup".split()
    passed, errors = set(), []
    it = work = None

    def timeout(*_):
        raise TimeoutError("probe deadline")

    signal.signal(signal.SIGALRM, timeout)
    signal.alarm(510)
    try:
        default = Path.home() / ".hermes/cache/logic-cto/train-e-live/fixture/FlexPitch.logicx"
        fixture = Path(os.environ.get("FLEX_305_FIXTURE", default)).resolve(strict=True)
        out = args.out.resolve()
        require(fixture not in out.parents and fixture != out, "output inside fixture")
        out.mkdir(parents=True, exist_ok=True)
        require(not any(out.iterdir()), f"output directory is not empty: {out}")
        it = Live(args.binary, out, False)
        it.start()
        work = Path(tempfile.mkdtemp(dir=out))
        run(it, work, fixture, passed, errors)
    except Exception as exc:
        errors.append(failure(exc, it))
    finally:
        signal.alarm(65)
        try:
            if work:
                owned = {str(work / (name+".logicx")) for name in ("Source", "Changed", "Restored", "Denied")}
                if it.osa("get count of documents") == "1" and it.osa("get path of every document") in owned:
                    path = it.osa("get path of every document")
                    require(path in owned, "lost cleanup identity")
                    it.call("project.close", dict(path=path, saving="no", confirmed=True))
                require(it.osa("get count of documents") == "0", f"cannot verify closure, retained {work}")
                it.server.stdin.close()
                it.server.wait(15)
                require(it.osa("get count of documents") == "0", "document opened during shutdown")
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
            if point == "analysed_pitch":
                relevant = [e for e in errors if e.startswith(("before_pcm ", "before_bounce "))] or relevant
            print("FAIL", point, " ".join(relevant or errors).replace("\n", " "))
    print(f"RESULT {len(passed)}/{len(points)}")
    return int(len(passed) != len(points))


if __name__ == "__main__":
    raise SystemExit(main())
