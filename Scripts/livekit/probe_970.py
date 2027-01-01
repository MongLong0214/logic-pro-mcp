#!/usr/bin/env python3
"""Run under LIVE.lock with Logic 13 running without documents.
Measure the AppleScript modified flag on flat and stacked disposable projects.
Operate Logic’s palette on disposable copies and verify saved object colours.
"""
import json
import re
import argparse
from contextlib import contextmanager
from pathlib import Path
import hashlib
import shutil
import traceback
import signal
import subprocess
import time

from recipe_runner import FIXTURE, Live, REPO, wait_for


def require(ok, reason):
    if not ok:
        raise RuntimeError(reason)


def data(bundle):
    path, = (bundle / "Alternatives").glob("*/ProjectData")
    return path.read_bytes()


def saved_rows(blob, *, inventory=None, routes=None):
    def word(b, offset, size=4):
        return int.from_bytes(b[offset:offset+size], "little")

    require(blob[:4] == b"#G\xc0\xab" and word(blob, 4, 2) == 2514 and
            word(blob, 16) == len(blob)-24, "expected Logic 13 format 2514")
    headers, placed = {}, set()
    pos = 24
    objects, channels, rails = {}, {}, [[]]
    while pos < len(blob):
        tag = blob[pos:pos+4]
        version = word(blob, pos+4, 2)
        end = pos+36+word(blob, pos+28)
        require(end <= len(blob), "truncated record")
        p = blob[pos+36:end]
        if inventory is not None:
            owner, slot = word(blob, pos+14, 2), word(blob, pos+18, 2)
            if tag == b"OCuA" and version == 7 and slot == 65535 and len(p) > 200:
                # Bit 2 of byte 81 stands on audio strips that were not selected since the project was opened (LB-218).
                inventory.append((tag, owner, p[24:26], p[60:81] + bytes([p[81] & ~2]) + p[82:92], p[-48:]))
            if tag == b"UCuA" and slot <= 2 and 76 <= len(p) < 128:
                inventory.append((tag, owner, slot, p[4:8], p[20:22], p[60:76]))
            if tag == b"gRuA":
                inventory.append((tag, owner, p))
            if tag == b"qeSM":
                headers[word(blob, pos+10, 2)] = p
            if tag == b"qSvE":
                for off in range(0, len(p)-79, 16):
                    if word(p, off, 2) in (0x20, 0x24) and not p[off+7] & 0x80 and all(
                            p[off+i+7] & 0x80 for i in (16, 32, 48, 64)):
                        # Bit 0x80 of byte 15 says whether the region is selected (13.0.1, 12-29); setting a colour clears it first.
                        inventory.append((tag, p[off:off+15] + bytes([p[off+15] & 0x7f]) + p[off+16:off+80]))
                        if word(p, off, 2) == 0x20:
                            placed.add(word(p, off+32))
        if tag == b"karT":
            if p:
                require(len(p) >= 40, "short track")
                rails[-1].append((word(p, 8), p[14], p[24:40].hex()))
            elif rails[-1]:
                rails.append([])
        if tag == b"OCuA" and version == 7 and word(blob, pos+18, 2) == 65535 and len(p) > 200:
            owner = word(blob, pos+14, 2)
            if len(p) > len(channels.get(owner, b"")):
                channels[owner] = p
        if tag == b"ivnE" and version == 12 and len(p) > 176 and word(p, 0, 2) in (1312, 1760, 1800):
            size = word(p, 158, 2)
            if size:
                key = word(p, 16)
                require(key not in objects and size <= len(p)-160, "ambiguous object")
                objects[key] = (p[-16:], p[160:160+size].decode(), p[155])
        pos = end
    if inventory is not None:
        inventory.extend((slot, headers.get(slot)) for slot in sorted(placed))
        inventory.extend((key, obj) for key, obj in objects.items() if obj[1] != "Target")
    strips = {}
    for p in channels.values():
        uid = p[-48:-32]
        if p[24:26] == b"\x01\x01" and any(uid):
            require(uid not in strips, "shared strip UUID")
            if routes is not None:
                routes[uid.hex()] = (p[-32:-16].hex(), p[-16:].hex())
            strips[uid] = p[60:92].split(b"\0")[0].decode().strip()
    rails = [rail for rail in rails if len(rail) > 1]
    sets = [set(key for key, _, _ in rail) for rail in rails]
    candidates = [r for r, ids in zip(rails, sets) if any(ids < other for other in sets)]
    rail, = candidates or rails
    result = []
    for key, depth, row_uuid in rail[:-1]:
        uid, name, color = objects[key]
        result.append(dict(name=name, color=color, channel=strips[uid], depth=depth, uuid=uid.hex(), row_uuid=row_uuid))
    return result


def edit(it, source, label, edits):
    dest = it.work / (label + ".logicx")
    require(not dest.exists() and it.read_document_count() == 0, "expected closed copies")
    reply, refused = it.call("project.offline_edit", dict(source=str(source), destination=str(dest),
                                                         confirmed=True, edits=edits))
    require(not refused and reply.get("state") == "A" and it.read_document_count() == 0,
            f"{label} failed {reply.get('error')} {reply.get('hint')}")
    return dest


def checkpoint(it, phase, window=False):
    row = dict(phase=phase, time=time.time(), project=str(it.copy))
    print("PHASE", phase, it.copy, flush=True)
    it.note(**row)
    if not window:
        return
    # The pinned project lookup itself can fail. Read Logic's windows directly.
    def observe(read):
        try:
            return read()
        except TimeoutError:
            raise
        except Exception as exc:
            return repr(exc)

    def describe(w):
        info = {k: it.get(w, k) for k in ("AXTitle", "AXDocument", "AXRole", "AXSubrole", "AXMain", "AXModal")}
        if info["AXModal"] or info["AXRole"] == "AXSheet" or info["AXSubrole"] in ("AXDialog", "AXSystemDialog"):
            info["text"] = [it.get(child, "AXValue") for child, _ in it.ax.walk(w, 5)
                            if it.get(child, "AXRole") == "AXStaticText"]
        return info

    def windows():
        items = it.get(it.app(), "AXWindows")
        if items is None:
            return "AXWindows unavailable"
        return [dict(describe(w), sheets=[describe(x) for x in it.get(w, "AXSheets") or []])
                for w in items]

    view = dict(front=observe(it.front), windows=observe(windows),
                tracks=observe(it.read_tracks), selected=observe(it.read_tracks_selected))
    it.note(**row, view=view)
    print("WINDOW", phase, json.dumps(view, ensure_ascii=False, default=str), flush=True)


def diagnostic(exc):
    if not getattr(exc, "_probe_reported", False):
        traceback.print_exception(type(exc), exc, exc.__traceback__)
        exc._probe_reported = True
    frames = traceback.extract_tb(exc.__traceback__)
    frame = frames[-2] if len(frames) > 1 and frames[-1].name == "require" else frames[-1]
    return f"{frame.filename}:{frame.lineno} {exc!r}"


@contextmanager
def project(it, fixture, label):
    require(it.read_document_count() == 0, "close other documents first")
    it.copy = it.work / ("View-" + label + ".logicx")
    it.pinned_document = str(it.copy)
    it.held = None
    shutil.copytree(fixture, it.copy)
    try:
        checkpoint(it, "opening")
        subprocess.run(["open", "-b", it.L.LOGIC_BUNDLE, str(it.copy)], check=True, timeout=25)
        it.bring(it.L.LOGIC_BUNDLE)
        it.ready()
        if it.get(it.app(), "AXMainWindow") != it.window():
            it.ax.perform(it.window(), "AXRaise")
            require(wait_for(lambda: it.get(it.app(), "AXMainWindow") == it.window(), bool, 3),
                    "project window did not become main")
        stopped(it)
        with it.mixer_for_read():
            try:
                checkpoint(it, "measuring", window=True)
                yield
            except Exception as exc:
                diagnostic(exc)
                checkpoint(it, "measurement failed", window=True)
                raise
            checkpoint(it, "restoring mixer", window=True)
        checkpoint(it, "mixer restored")
    except Exception as exc:
        if not getattr(exc, "_probe_reported", False):
            diagnostic(exc)
            checkpoint(it, "project failed", window=True)
        raise
    finally:
        checkpoint(it, "checking document before close", window=True)
        if it.read_document_count():
            it.window()
            require(it.read_document_count() == 1 and
                    Path(it.osa("get path of front document")).resolve() == it.copy,
                    "cannot close foreign document")
            checkpoint(it, "closing owned copy")
            try:
                it.close_own()
            except Exception as exc:
                diagnostic(exc)
                checkpoint(it, "close failed", window=True)
                raise
        checkpoint(it, "closed")
        shutil.rmtree(it.copy)


def stopped(it):
    require(it.front() == it.L.LOGIC_BUNDLE and it.get(it.app(), "AXMainWindow") == it.window()
            and it.get(it.pane("play"), "AXValue") == 0
            and it.get(it.pane("record"), "AXValue") == 0, "wrong window or transport")


def run(points, measure, description=__doc__, *, timeout_seconds=440):
    parser = argparse.ArgumentParser(description=description)
    parser.add_argument("--binary", required=True)
    parser.add_argument("--out", required=True, type=Path)
    args = parser.parse_args()
    results = {}
    error = "unmeasured"
    it = None

    interrupted = 0

    def timeout(signum, frame):
        nonlocal interrupted
        interrupted = signum
        print("INTERRUPTED", signal.Signals(signum).name, frame.f_code.co_filename,
              frame.f_lineno, frame.f_code.co_name, flush=True)
        traceback.print_stack(frame)
        raise TimeoutError(signal.Signals(signum).name)

    signal.signal(signal.SIGTERM, timeout)
    signal.signal(signal.SIGINT, timeout)
    signal.signal(signal.SIGALRM, timeout)
    signal.alarm(timeout_seconds)
    try:
        args.out.mkdir(parents=True, exist_ok=True)
        require(not any(args.out.iterdir()), "use a fresh output directory")
        it = Live(args.binary, args.out, False)
        it.work = args.out.resolve() / "copies"
        it.work.mkdir()
        it.start()
        require(it.read_document_count() == 0, "close other documents first")
        it.seed = it.work / "Seed.logicx"
        shutil.copytree(FIXTURE, it.seed)
        measure(it, results)
    except Exception as exc:
        error = diagnostic(exc)
        if all(p in results for p in points):
            results[points[-1]] = error
    finally:
        signal.alarm(0)
        if it:
            if it.server:
                it.server.stdin.close()
                try:
                    it.server.wait(10)
                except subprocess.TimeoutExpired:
                    it.server.kill()
                    it.server.wait()
            it.record.close()
            try:
                if it.read_document_count() == 1:
                    path = Path(it.osa("get path of front document")).resolve()
                    require(path.parent == it.work and path.suffix == ".logicx", "foreign document")
                    it.close_own()
                require(it.read_document_count() == 0, "open document, kept copies")
                shutil.rmtree(it.work)
            except Exception as exc:
                results[points[-1]] = f"cleanup: {diagnostic(exc)}"
    for point in points:
        result = results.get(point, error)
        print("PASS " + point if result is True else f"FAIL {point} {result!r}")
    passed = sum(results.get(p) is True for p in points)
    print(f"RESULT {passed}/{len(points)}")
    return 128 + interrupted if interrupted else int(passed != len(points))


def document(it):
    # Ask for the path and modified bit in one AppleScript invocation. Keep
    # errors distinct from false, including a document closed during the read.
    script = """
    if application "Logic Pro" is not running then error "Logic is not running"
    tell application "Logic Pro"
        if (count of documents) is not 1 then error "expected one document"
        set d to front document
        set p to path of d as text
        set m to modified of d
        if (count of documents) is not 1 or (path of front document as text) is not p then error "document moved"
        return (m as text) & tab & p
    end tell
    """
    result = subprocess.run(["osascript", "-e", script], text=True, capture_output=True, timeout=8)
    flag, sep, path = result.stdout.rstrip("\n").partition("\t")
    require(result.returncode == 0 and sep and flag in ("true", "false"),
            f"modified unreadable {result.stderr.strip()} {result.stdout!r}")
    require(path.rstrip("/") == str(it.copy), f"foreign document {path!r}")
    return flag == "true"


def snapshot(bundle):
    file, = (bundle / "Alternatives").glob("*/ProjectData")

    def identity():
        stat = file.stat()
        return stat.st_dev, stat.st_ino, stat.st_size, stat.st_ctime_ns

    before = identity()
    blob = file.read_bytes()
    require(before == identity() and len(blob) == before[2], "ProjectData moved during read")
    return before + (hashlib.sha256(blob).hexdigest(),), blob


def press(it, menus, titles, identifier):
    # 13.0.1 has the Color window under View only.
    menu = [m for m in it.ax.children(it.get(it.app(), "AXMenuBar")) if it.get(m, "AXTitle") in menus]
    item = [k for m in menu for child in it.ax.children(m) for k in it.ax.children(child)
            if it.get(k, "AXTitle") in titles and it.get(k, "AXIdentifier") == identifier][:1]
    require(item, f"no menu item {titles} in {menus}")
    item, = item
    require(it.front() == it.L.LOGIC_BUNDLE and it.get(item, "AXEnabled")
            and it.ax.perform(item, "AXPress") == 0, f"menu failed {titles}")


def palette(it):
    windows = it.get(it.app(), "AXWindows")
    require(windows is not None, "unreadable window inventory")
    matches = [w for w in windows if it.L.matches(it.get(w, "AXTitle"), "trackColorWindow")
               and it.get(w, "AXSubrole") == "AXFloatingWindow"]
    require(len(matches) <= 1, "ambiguous Color window")
    return matches[0] if matches else None


def verify_change(before, after, dirty):
    target, = [i for i, row in enumerate(before) if row["name"] == "Target"]
    require(len(after) == len(before), "track count changed")
    new = after[target]["color"]
    expected = [dict(row) for row in before]
    expected[target]["color"] = new
    require(new != before[target]["color"], "no saved colour change, modified test inconclusive")
    require(after == expected, "other track or identity changed during colour test")
    require(dirty, f"saved Target colour changed to {new} but modified remained false")


def show_colors(it):
    require(it.front() == it.L.LOGIC_BUNDLE and not document(it), "not clean before opening Color window")
    press(it, it.L.label("viewMenuBar")[1] + it.L.label("windowMenuBar")[1],
          it.L.label("colorsWindowMenuItem")[1] + it.L.label("trackColorWindow")[1], "globalMenuItemCall:")


def swatch(it, opened, index, selected):
    import objc
    from Foundation import NSBundle
    api = {}
    objc.loadBundleFunctions(NSBundle.bundleWithPath_(it.L.HISERVICES), api, [
        ("AXUIElementCreateSystemWide", b"@"), ("AXUIElementCopyElementAtPosition", b"i@ffo^@"),
        ("AXValueGetValue", b"Z@Io^{CGRect={CGPoint=dd}{CGSize=dd}}")])

    def rect(element):
        raw = it.get(element, "AXFrame")
        if raw is not None:
            ok, value = api["AXValueGetValue"](raw, 3, None)
            if ok:
                (x, y), (w, h) = value
                return x, y, w, h
        return it.ax.frame(element)

    import Quartz as Q
    frame = rect(opened)
    title = it.get(opened, "AXTitle")
    it.note(palette_window=frame, title=title, position=index)
    require(it.L.matches(title, "trackColorWindow") and it.get(opened, "AXRole") == "AXWindow"
            and it.get(opened, "AXSubrole") == "AXFloatingWindow" and frame and tuple(frame[2:]) == (733, 130)
            and 0 <= index < 96, f"unmeasured palette {title!r} {frame} index={index}")
    x, y, w, h = frame
    row, column = divmod(index, 24)
    point = (x + 57.5 + column * 28, y + 48 + row * 20)
    require(not document(it) and selected(), "lost clean single-track selection")
    status, displays, count = Q.CGGetActiveDisplayList(32, None, None)
    require(status == 0 and any(Q.CGRectContainsRect(Q.CGDisplayBounds(d), ((x, y), (w, h)))
                                for d in displays[:count]), f"palette off screen {frame}")
    rc, hit = api["AXUIElementCopyElementAtPosition"](api["AXUIElementCreateSystemWide"](), *point, None)
    owned = rc == 0 and hit is not None and (hit == opened or it.get(hit, "AXWindow") == opened)
    require(owned and it.front() == it.L.LOGIC_BUNDLE and palette(it) == opened
            and it.get(opened, "AXTitle") == title and rect(opened) == frame,
            f"swatch {point} not owned or palette moved, hit_status={rc} owned={owned}")
    for kind in (Q.kCGEventLeftMouseDown, Q.kCGEventLeftMouseUp):
        event = Q.CGEventCreateMouseEvent(None, kind, point, Q.kCGMouseButtonLeft)
        Q.CGEventPost(Q.kCGHIDEventTap, event)
    return point


def inspect_target(it, index, *, require_ref=True):
    report, refused = it.call("project.inspect_session", {"scope": "whole_project", "domains": ["tracks", "color"]})
    require(not refused, f"inspection refused {report.get('hint')}")
    target, = [r for r in report["tracks"]["rows"] if r["track_index"] == index and r["name"] == "Target"]
    require(not require_ref or target.get("track_ref"), "missing target ref")
    return target


def check_writes(it, target, rows, results, foreign_edit):

    def invoke(old, new):
        stopped(it)
        return it.call("tracks.set_color_verified", dict(target_ref=ref, color=new,
                       expected_before=old, confirmed=True, save=True))

    def change(before, new, existing=None):
        old = before[target]["color"]
        prior, current = [], []
        require(saved_rows(snapshot(it.copy)[1], inventory=prior) == before, "saved baseline moved")
        reply, refused = invoke(old, new)
        actual = saved_rows(snapshot(it.copy)[1], inventory=current)
        require(not refused and reply.get("state") == "A" and reply.get("verified") is True
                and not document(it) and actual[target]["color"] == new and palette(it) == existing,
                f"unverified colour {reply.get('hint', reply.get('reason'))} observed {actual[target]}")
        require(reply.get("inverse") == dict(target_ref=ref, color=old, expected_before=new,
                                              confirmed=True, save=True), "wrong inverse")
        expected = [dict(r) for r in before]
        expected[target]["color"] = new
        moved = [(k, *a) for k, one, two in (("before", prior, current), ("after", current, prior))
                 for a in one if a not in two]
        require(actual == expected and prior == current,
                f"peer, routing, region or identity changed: tracks {[r for r in actual if r not in expected]} records {str(moved)[:1500]}")
        return actual

    def blocked(old, new):
        stamp, _ = snapshot(it.copy)
        reply, refused = invoke(old, new)
        require(refused and reply.get("state") == "C" and reply.get("write_attempted") is False
                and reply.get("reason") == "expected_before_mismatch" and not document(it)
                and snapshot(it.copy)[0] == stamp, f"unexpected replay {reply}")

    control, = [i for i, row in enumerate(rows) if row["name"] == "Control"]
    report, refused = it.call("project.inspect_session", {"scope": "whole_project", "domains": ["tracks", "color"]})
    require(not refused, "control could not be inspected")
    ref, = [r["track_ref"] for r in report["tracks"]["rows"] if r["track_index"] == target and r["name"] == "Target"]
    other, = [r for r in report["tracks"]["rows"] if r["name"] == "Control" and r["track_index"] == control]
    response, refused = it.call("tracks.select", {"target_ref": other["track_ref"]})
    require(not refused and response.get("verified") is True and it.read_tracks_selected() == [control],
            "selection did not leave Target")
    prior = rows[target]["color"]
    new = 81 if prior != 81 else 73
    written = change(rows, new)
    results["write"] = results["others-unchanged"] = True
    results["selection-change"] = written[control] == rows[control]
    blocked(prior, new)
    results["retry"] = True
    require(palette(it) is None, "unexpected Color window before inverse")
    show_colors(it)
    opened = wait_for(lambda: palette(it), lambda x: x is not None, 5)
    require(opened is not None, "cannot open palette for inverse")
    try:
        restored = change(written, prior, existing=opened)
    finally:
        if palette(it) == opened:
            close = it.get(opened, "AXCloseButton")
            require(close is not None and it.ax.perform(close, "AXPress") == 0
                    and wait_for(lambda: palette(it) is None, bool, 3), "cannot close owned palette")
    results["inverse"] = restored == rows
    again = change(restored, new)
    foreign = 49  # Independently sampled at position 72.
    changed = foreign_edit(again, 72)
    require(changed[target]["color"] == foreign, "foreign colour change did not land")
    blocked(new, prior)
    results["foreign-change-blocks-inverse"] = saved_rows(data(it.copy)) == changed


def controls(it, shape, base, results):
    rows = saved_rows(data(base))
    pair = ("Target", "Control")
    names = [r["name"] for r in rows]
    require(all(names.count(n) == 1 for n in pair), "ambiguous controls")
    target, control = [names.index(n) for n in pair]
    require(all(rows[i]["depth"] == int(shape == "stacked") and rows[i]["color"] == 81
                for i in (target, control)), "wrong depth or starting colour")
    if shape == "stacked":
        parent = max(i for i in range(min(target, control)) if rows[i]["depth"] == 0)
        require(all(r["depth"] == 1 for r in rows[parent+1:max(target, control)+1]), "different parents")

    with project(it, base, shape):
        def strip(name):
            mixer, = it.project_mixers(it.window())
            item, = [e for label, e in it.named_strips(mixer) if label == name]
            return mixer, item

        if shape == "stacked" and "Target" not in it.read_tracks():
            require(names.count(names[parent]) == 1, "ambiguous stack")
            _, header = strip(names[parent])
            switch, = [c for c in it.ax.children(header) if it.get(c, "AXRole") == "AXButton"
                       and it.L.matches(it.get(c, "AXDescription"), "mixerTrackStackSwitch")]
            require(it.ax.perform(switch, "AXPress") == 0, "cannot expand stack")
            it.settle("tracks", lambda x: all(n in x for n in pair))
        visible = it.read_tracks()
        require(visible == [n for n in names if n in visible] and all(n in visible for n in pair),
                "unexpected control rail")
        stopped(it)
        it.call("system.refresh_cache")
        clean_stamp, clean_blob = snapshot(it.copy)
        require(not document(it) and saved_rows(clean_blob) == rows, "dirty or moved before read")
        row = inspect_target(it, target)
        require(not document(it) and snapshot(it.copy)[0] == clean_stamp, "read changed the clean file")
        color = row.get("color", {})
        producer = REPO / "Sources/LogicProMCP/Workflows/SavedTrackColor.swift"
        proofs = re.findall(r'Reading\(\s*known:\s*true,\s*source:\s*"([^"]+)"', producer.read_text())
        results["read-clean"] = (True if color.get("source") in proofs and color.get("known") is True
                                 and color.get("palette_index") == rows[target]["color"]
                                 and color.get("strip") == rows[target]["channel"] else str(color))
        reply, refused = it.call("tracks.select", {"target_ref": row["track_ref"]})
        require(not refused and reply.get("verified") is True, f"selection failed {reply}")

        def selected():
            mixer, child = strip("Target")
            return (it.read_tracks() == visible and it.read_tracks_selected() == [visible.index("Target")]
                    and list(it.get(mixer, "AXSelectedChildren") or []) == [child])

        require(wait_for(selected, bool, 5), "header and strip do not identify Target")
        require(not document(it), "copy dirty before palette")
        checkpoint(it, "clean selection " + shape, window=True)

        samples = []

        def palette_edit(rows, index):
            require(selected() and not document(it), "lost palette selection")
            original, blob = snapshot(it.copy)
            require(saved_rows(blob) == rows, "unexpected pre-edit file")
            require(palette(it) is None, "Color window already open")
            stopped(it)
            show_colors(it)
            opened = wait_for(lambda: palette(it), lambda x: x is not None, 5)
            require(opened is not None, "Color window did not open")
            try:
                def opening_state():
                    # Read every witness even if the first one fails. Closing
                    # the panel can restore focus and hide the failed witness.
                    dirty = document(it)
                    it.note(shape=shape, palette_open_modified=dirty, swatch_attempted=False)
                    mixer, child = strip("Target")
                    children = it.get(mixer, "AXSelectedChildren")
                    return dict(modified=dirty, rail_matches=it.read_tracks() == visible,
                                headers=it.read_tracks_selected(),
                                selected_count=None if children is None else len(children),
                                strip_matches=children is not None and list(children) == [child],
                                same_palette=palette(it) == opened, front=it.front())

                def ready(state):
                    return (state["rail_matches"] and state["same_palette"]
                            and state["headers"] == [visible.index("Target")] and state["strip_matches"]
                            and state["front"] == it.L.LOGIC_BUNDLE)

                first = opening_state()
                state = first
                if not ready(first) and first["same_palette"]:
                    state = wait_for(opening_state, lambda r: ready(r) or not r["same_palette"], 3)
                unchanged = snapshot(it.copy)[0] == original
                it.note(shape=shape, palette_open_first=first, settled=state, file_unchanged=unchanged)
                print("PALETTE_OPEN", shape, first, "settled", state, "file_unchanged", unchanged, flush=True)
                require(ready(state) and unchanged, f"palette opening changed state {state}, file_unchanged={unchanged}")
                require(not first["modified"] and not state["modified"], "opening Color window dirtied the project")
                it.note(shape=shape, modified_before_open=False, modified_after_open=state["modified"])
                point = swatch(it, opened, index, selected)
                dirty = wait_for(lambda: document(it), bool, 3)
                it.note(shape=shape, modified_after_swatch_before_close=dirty)
                print("MODIFIED_BEFORE_CLOSE", shape, dirty, flush=True)
            except Exception:
                checkpoint(it, "before palette cleanup " + shape, window=True)
                raise
            finally:
                if palette(it) == opened:
                    close = it.get(opened, "AXCloseButton")
                    require(close is not None and it.ax.perform(close, "AXPress") == 0
                            and wait_for(lambda: palette(it) is None, bool, 3), "cannot close owned palette")
            checkpoint(it, "after swatch " + shape, window=True)
            require(selected() and snapshot(it.copy)[0] == original, "selection or saved baseline moved")
            stopped(it)
            require(document(it) == dirty and snapshot(it.copy)[0] == original, "document changed before save")
            it.note(shape=shape, modified_before=False, modified_after_colour=dirty, original=original, rows=rows)
            print("MODIFIED", shape, "before=false", "after_colour=", dirty, flush=True)
            if dirty and not samples:
                unknown = inspect_target(it, target, require_ref=False).get("color", {})
                results["read-dirty-is-unknown"] = (True if unknown.get("known") is False
                    and unknown.get("reason") == "modified" else str(unknown))
                require(document(it) and snapshot(it.copy)[0] == original and selected(), "dirty read changed document")
            stopped(it)
            press(it, it.L.label("fileMenuBar")[1], it.L.label("savePanelWindowTitle")[1], "saveDocument:")

            def saved():
                if document(it):
                    return None
                stamp, current = snapshot(it.copy)
                if stamp == original or document(it) or snapshot(it.copy)[0] != stamp:
                    return None
                return stamp, saved_rows(current)

            observed = wait_for(saved, lambda x: x is not None, 15)
            if observed is None:
                raise RuntimeError(f"no clean saved file, modified={document(it)}")
            stamp, after = observed
            it.note(shape=shape, modified_after_save=False, saved=stamp, rows=after)
            print("MODIFIED", shape, "after_save=false", "target", rows[target]["color"], after[target]["color"], flush=True)
            verify_change(rows, after, dirty)
            sample = dict(position=index, row=index//24, column=index%24, center=point,
                          saved_index=after[target]["color"])
            samples.append(sample)
            it.note(shape=shape, palette_sample=sample)
            print("PALETTE_SAMPLE", shape, sample, flush=True)
            return after

        after = palette_edit(rows, 71)
        after = palette_edit(after, 72)
        results["modified-turns-true"] = True
        after = palette_edit(after, 8)
        after = palette_edit(after, 32)
        mapping = {s["position"]: s["saved_index"] for s in samples}
        it.note(shape=shape, palette_mapping=mapping)
        print("PALETTE_MAP", shape, mapping, flush=True)
        require(mapping == {71: 48, 72: 49, 8: 81, 32: 9},
                f"unexpected saved palette mapping {mapping}, stopping before product edits")
        check_writes(it, target, after, results, palette_edit)
        saved = saved_rows(data(it.copy))
        reopened = it.work / (shape + "-reopen.logicx")
        shutil.copytree(it.copy, reopened)
    with project(it, reopened, shape):
        it.call("system.refresh_cache")
        target_row = inspect_target(it, target)
        color = target_row.get("color", {})
        require(saved_rows(data(it.copy)) == saved and color.get("known") is True
                and color.get("palette_index") == saved[target]["color"]
                and color.get("strip") == saved[target]["channel"], "reopened target not rebound")
        results["reopen"] = True
        share = same_channel_titles()
        selected, failed = it.call("tracks.select", {"target_ref": target_row["track_ref"]})
        require(not failed and selected.get("verified") and it.read_tracks_selected() == [target],
                "linked fixture needs exactly Target selected")
        bar = it.get(it.app(), "AXMenuBar")
        menu, = [m for m in it.ax.children(bar) if it.L.matches(it.get(m, "AXTitle"), "trackMenuBar")]
        item, = [e for e, _ in it.ax.walk(menu, 6) if it.get(e, "AXRole") == "AXMenuItem"
                 and it.get(e, "AXTitle") in share and it.get(e, "AXEnabled")]
        stopped(it)
        require(it.read_tracks_selected() == [target] and it.ax.perform(item, "AXPress") == 0, "share failed")
        it.settle("tracks", lambda names: len(names) == len(saved) + 1)
        stopped(it)
        require(Path(it.osa("get path of front document")).resolve() == it.copy, "foreign project")
        it.save_rail(force=True)
        stamp, contents = snapshot(it.copy)
        linked = [i for i, r in enumerate(saved_rows(contents)) if r["uuid"] == saved[target]["uuid"]]
        require(len(linked) == 2 and not document(it), "shared object missing")
        it.call("system.refresh_cache")
        for index in linked:
            report, refused = it.call("project.inspect_session", {"scope": "whole_project", "domains": ["tracks", "color"]})
            require(not refused, "linked inspection unavailable")
            row, = [r for r in report["tracks"]["rows"] if r["track_index"] == index]
            reading = row["color"]
            require(reading.get("known") is False and reading.get("reason") == "ambiguous_track_object",
                    f"shared object read as writable {reading}")
            reply, refused = it.call("tracks.set_color_verified", dict(target_ref=row["track_ref"],
                expected_before=saved[target]["color"], color=73, confirmed=True, save=True))
            require(refused and reply.get("state") == "C" and reply.get("write_attempted") is False,
                    f"linked write not refused before mutation {reply}")
        results["linked"] = not document(it) and snapshot(it.copy)[0] == stamp


def same_channel_titles():
    """The menu row "New Track With Same Channel" as every census of the ten languages shows it."""
    rows = json.loads((REPO / "docs/ui-flows.json").read_text())["commands"]
    row, = [r for r in rows if r["id"] == "globalMenuItemCall:Track/Other/New Track With Same Channel:1"]
    return set(row["labels"].values())


def batch_colors(it):
    with project(it, it.seed, "batch"):
        # Logic's first save of a project rewrites flags by itself, so the comparison starts after one.
        it.save_rail(force=True)
        it.call("system.refresh_cache")
        before, after = [], []
        rows = saved_rows(data(it.copy), inventory=before)
        require(len(rows) == 4 and [r["name"] for r in rows] == it.read_tracks(), "need four flat tracks")
        report, _ = it.call("project.inspect_session", dict(scope="whole_project", domains=["tracks", "color"]))
        refs = {r["track_index"]: r["track_ref"] for r in report["tracks"]["rows"]}
        colors = [c for c in range(1, 97) if c not in {r["color"] for r in rows}][:2]
        entries = [dict(target_ref=refs[i], color=colors[i % 2], expected_before=r["color"]) for i, r in enumerate(rows)]
        stopped(it)
        stamp = snapshot(it.copy)[0]
        it.call("tracks.set_color_verified", dict(colors=entries[:-1] + [dict(entries[-1], color=97)],
                                                 confirmed=True, save=True))
        require(not document(it) and snapshot(it.copy)[0] == stamp, "bad last entry wrote")
        result, refused = it.call("tracks.set_color_verified", dict(colors=entries, confirmed=True, save=True))
        actual = saved_rows(data(it.copy), inventory=after)
        it.note(batch_saves=result.get("saves"), actual=actual)
        # Only the color byte of the four matched environment objects may differ.
        def unchanged(items):
            ids = {r["uuid"] for r in rows}
            return [(k[0], k[1][:2]) if isinstance(k[0], int) and isinstance(k[1], tuple)
                    and k[1][0].hex() in ids else k for k in items]
        require(not refused and not document(it) and actual == [dict(r, color=colors[i % 2]) for i, r in enumerate(rows)]
                and unchanged(before) == unchanged(after), "batch changed inventory or missed color")
        stamp = snapshot(it.copy)[0]
        result, refused = it.call("tracks.set_color_verified", dict(colors=[dict(e, expected_before=e["color"]) for e in entries],
                                                             confirmed=True, save=True))
        require(not refused and result.get("state") == "A" and result.get("write_attempted") is False
                and not document(it) and snapshot(it.copy)[0] == stamp, "matching colors wrote")


def folded(it):
    with project(it, it.seed, "folded"):
        require(len(it.read_tracks()) == 4, "expected four tracks")
        it.call("tracks.stack", dict(action="create", kind="folder", indices=[1, 2]))
        require(len(it.read_tracks()) == 3 and document(it), "middle folder did not fold")
        stopped(it)
        press(it, it.L.label("fileMenuBar")[1], it.L.label("savePanelWindowTitle")[1], "saveDocument:")
        require(wait_for(lambda: not document(it), bool, 15), "save failed")
        saved = saved_rows(data(it.copy))
        require([r["depth"] for r in saved] == [0, 0, 1, 1, 0], saved)
        expected = [(r["name"], r["color"]) for r in saved if not r["depth"]]
        it.call("system.refresh_cache")
        report, _ = it.call("project.inspect_session", dict(scope="whole_project", domains=["tracks", "color"]))
        actual = [(r["name"], r["color"].get("palette_index")) for r in report["tracks"]["rows"]]
        require(actual == expected and it.read_tracks() == [n for n, _ in expected], (actual, expected))


def measure(it, results):
    try:
        batch_colors(it)
        results["batch"] = True
    except TimeoutError:
        raise
    except Exception as exc:
        results["batch"] = diagnostic(exc)
    try:
        folded(it)
        results["folded"] = True
    except TimeoutError:
        raise
    except Exception as exc:
        results["folded"] = diagnostic(exc)
    rows = saved_rows(data(it.seed))
    flat = [r["channel"] for r in rows if r["depth"] == 0 and r["channel"].startswith("Audio ")]
    nested = []
    for i, row in enumerate(rows):
        if row["depth"] == 0:
            children = []
            for child in rows[i+1:]:
                if child["depth"] != 1:
                    break
                if child["channel"].startswith("Audio "):
                    children.append(child["channel"])
            if len(children) >= 2:
                nested = children[:2]
                break
    for shape in SHAPES:
        local = {}
        try:
            source = it.seed
            members = nested if shape == "stacked" and nested else flat[:2]
            if len(members) < 2:
                anchor = next(r["channel"] for r in rows if r["depth"] == 0)
                source = edit(it, source, shape + "-pair", [
                    dict(field="track_create", value="audio", after=anchor, name=n)
                    for n in ("Probe A", "Probe B")])
                members = [r["channel"] for r in saved_rows(data(source))
                           if r["name"] in ("Probe A", "Probe B") and r["depth"] == 0]
            require(len(members) == len(set(members)) == 2, "need two unique audio channels")
            edits = []
            for name, channel in zip(("Target", "Control"), members):
                edits.extend([dict(field="track_name", channel=channel, value=name),
                              dict(field="track_color", channel=channel, value=81)])
            if shape == "stacked" and not nested:
                edits.append(dict(field="track_stack", value="Colour Pair", members=members, stack="folder"))
            base = edit(it, source, shape + "-base", edits)
            try:
                controls(it, shape, base, local)
            except TimeoutError:
                raise
            except Exception as exc:
                reason = diagnostic(exc)
                for point in POINTS:
                    if point != "duplicate":
                        local.setdefault(point, reason)
            duplicate = edit(it, base, shape + "-duplicate", [
                dict(field="track_name", channel=members[1], value="Target")])
            with project(it, duplicate, shape + "-duplicate"):
                it.call("system.refresh_cache")
                _, contents = snapshot(it.copy)
                twins = [i for i, r in enumerate(saved_rows(contents)) if r["name"] == "Target"]
                require(len(twins) == 2 and not document(it), "duplicate targets missing")
                if shape == "stacked" and "Target" not in it.read_tracks():
                    from probe_969 import disclose
                    parent = max(i for i, r in enumerate(saved_rows(contents)) if i < min(twins) and not r["depth"])
                    disclose(it, parent, saved_rows(contents)[parent]["name"])
                    require(it.settle("tracks", lambda x: x.count("Target") == 2).count("Target") == 2, "closed twins")
                for index, color in zip(reversed(twins), (11, 45)):
                    before = saved_rows(data(it.copy))
                    it.call("system.refresh_cache")
                    target = inspect_target(it, index)
                    stopped(it)
                    it.call("tracks.set_color_verified", dict(target_ref=target["track_ref"], color=color,
                            expected_before=before[index]["color"], confirmed=True, save=True))
                    uid = before[index]["row_uuid"]
                    expected = [dict(r, color=color) if r["row_uuid"] == uid else r for r in before]
                    require(not document(it) and saved_rows(data(it.copy)) == expected, f"wrong twin {uid}")
                local["duplicate"] = True
        except TimeoutError:
            raise
        except Exception as exc:
            if not getattr(exc, "_probe_reported", False):
                checkpoint(it, "fixture failed", window=True)
            reason = diagnostic(exc)
            for point in POINTS:
                local.setdefault(point, reason)
            if all(local.get(p) is True for p in POINTS):
                local[POINTS[-1]] = reason
        results.update({shape + "-" + k: v for k, v in local.items()})


SHAPES = ("flat", "stacked")
POINTS = ("modified-turns-true", "read-clean", "read-dirty-is-unknown", "write", "others-unchanged",
          "inverse", "foreign-change-blocks-inverse", "retry", "selection-change", "reopen", "linked", "duplicate")

if __name__ == "__main__":
    raise SystemExit(run(["folded", "batch"] + [shape + "-" + p for shape in SHAPES for p in POINTS], measure, timeout_seconds=545))
