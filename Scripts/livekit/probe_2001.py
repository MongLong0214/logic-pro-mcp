#!/usr/bin/env python3
"""Run under LIVE.lock with Logic running and no documents open."""
import argparse
from concurrent.futures import ThreadPoolExecutor
import json
import re
from pathlib import Path
import shutil
import signal
import subprocess
import time
import threading
import traceback

from recipe_runner import FIXTURE, Live


def diagnose(it, error):
    # The deadline's own handler is the last frame, so name the ones that led there too.
    frames = traceback.extract_tb(error.__traceback__)[-5:]
    info = dict(error=repr(error), source=" > ".join(f"{Path(f.filename).name}:{f.lineno}" for f in frames))
    try:
        info["front"] = it.front()
        info["windows"] = [{k: it.get(w, k) for k in ("AXTitle", "AXIdentifier", "AXSubrole", "AXModal")}
                           for w in it.get(it.app(), "AXWindows") or []]
        info["tracks"] = it.read_tracks()
        info["selected"] = it.read_tracks_selected()
        info["panes"] = {name: it.get(box, "AXValue") for name in ("library", "mixer", "smartControls")
                         if (box := it.pane(name)) is not None}
    except Exception as read_error:
        info["read_error"] = repr(read_error)
    it.note(unexpected=info)
    print("WINDOW", json.dumps(info, ensure_ascii=False, default=str), flush=True)


def run(measure, *points, live=Live):
    parser = argparse.ArgumentParser(description=measure.__doc__)
    parser.add_argument("--binary", required=True)
    parser.add_argument("--out", type=Path, required=True)
    args = parser.parse_args()
    out = args.out.resolve()
    results = {}

    def check(name, ok, detail):
        results[name] = "" if ok else str(detail).replace("\n", " ") or "missing evidence"

    def timeout(*_):
        raise TimeoutError("probe deadline")

    signal.signal(signal.SIGALRM, timeout)
    signal.alarm(440)
    error = "not reached"
    try:
        out.mkdir(parents=True)
        it = live(args.binary, out, False)
        try:
            if it.osa("get count of documents") != "0":
                raise RuntimeError("need Logic running without open documents")
            it.copy = out / "Probe.logicx"
            shutil.copytree(FIXTURE, it.copy)
            it.pinned_document = str(it.copy)
            try:
                subprocess.run(["open", "-b", it.L.LOGIC_BUNDLE, str(it.copy)], check=True, timeout=20)
                it.bring(it.L.LOGIC_BUNDLE)
                it.ready()
                from Foundation import NSBundle
                logic = it.AppKit.NSRunningApplication.runningApplicationWithProcessIdentifier_(it.L.logic_pid())
                bundle = NSBundle.bundleWithURL_(logic.bundleURL())
                it.environment = dict(locale=it.locale(), version=it.osa("get version"),
                                      build=str(bundle.objectForInfoDictionaryKey_("CFBundleVersion")))
                it.note(**it.environment)
                it.start()
                measure(it, check)
            except Exception as exc:
                diagnose(it, exc)
                raise
            finally:
                signal.alarm(80)
                try:
                    if it.server:
                        it.server.stdin.close()
                        try:
                            it.server.wait(10)
                        except subprocess.TimeoutExpired:
                            it.server.kill()
                            it.server.wait(5)
                finally:
                    if getattr(it, "export_pending", False) is True:
                        raise RuntimeError("export or panel unresolved, kept fixture " + str(it.copy))
                    it.osa(f"close (every document whose path is {json.dumps(str(it.copy))}) saving no")
                    if it.osa("get count of documents") != "0":
                        raise RuntimeError("could not confirm project closure")
                    shutil.rmtree(it.copy)
                    check("cleanup", True, "")
        finally:
            it.record.close()
    except Exception as exc:
        frame = traceback.extract_tb(exc.__traceback__)[-1]
        error = f"{frame.filename}:{frame.lineno} {exc!r}".replace("\n", " ")
        if all(name in results for name in points):
            check("cleanup", False, error)
    finally:
        signal.alarm(0)
    points += ("cleanup",)
    for name in points:
        reason = results.get(name, error)
        print(f"FAIL {name} {reason}" if reason else f"PASS {name}")
    passed = sum(results.get(name) == "" for name in points)
    print(f"RESULT {passed}/{len(points)}")
    raise SystemExit(int(passed != len(points)))


def safe_cancel(it, logic, baseline, panel, sheet, field, allowed, panel_id="save-panel"):
    # LB-144. Any additional window, unreadable modal state or foreign
    # sheet forbids pressing Save's Cancel, even in disposable projects.
    def refuse(reason):
        current = editor(it, sheet) if sheet is not None else None
        it.note(cancel_refused=reason, has_button=button is not None, same_field=current == field,
                field_value=it.get(current, "AXValue") if current is not None else None,
                allowed=allowed, baseline_panel=panel in baseline)
        print("CANCEL WITHHELD", reason, flush=True)
        return False

    button = None
    windows = it.get(logic, "AXWindows")
    if not windows or panel not in windows or panel in baseline:
        return refuse("missing window list or distinct owned panel")
    for w in windows:
        children = it.get(w, "AXChildren")
        if children is None or it.get(w, "AXRole") != "AXWindow":
            return refuse("window role or children unreadable")
        roles = [it.get(c, "AXRole") for c in children]
        if None in roles:
            return refuse("unreadable child role")
        sheets = [c for c, role in zip(children, roles) if role == "AXSheet"]
        status, attached = it.ax.f["AXUIElementCopyAttributeValue"](w, "AXSheets", None)
        it.note(cancel_window=dict(title=it.get(w, "AXTitle"), identifier=it.get(w, "AXIdentifier"),
                                   subrole=it.get(w, "AXSubrole"), modal=it.get(w, "AXModal"),
                                   baseline=w in baseline, sheets_status=status, children=roles,
                                   attached=len(attached or [])))
        if status not in (0, -25205, -25212) or (status == 0 and list(attached or []) != sheets):
            return refuse("AXSheets inconsistent with AXChildren")
        if w != panel:
            if (w not in baseline or sheets or it.get(w, "AXModal") != 0
                    or it.get(w, "AXSubrole") not in ("AXStandardWindow", "AXFloatingWindow")):
                return refuse("additional or unverified window")
        elif it.get(w, "AXIdentifier") != panel_id or sheets != ([] if sheet is None else [sheet]):
            return refuse("panel or sheet changed")

    # Save may omit AXCancelButton while Go to Folder is attached.
    # Restrict the fallback to the panel and its own split view.
    controls = list(it.get(panel, "AXChildren") or [])
    for group in controls.copy():
        if it.get(group, "AXRole") == "AXSplitGroup":
            controls.extend(it.get(group, "AXChildren") or [])
    button = it.get(panel, "AXCancelButton")
    if button is None:
        found = [c for c in controls if it.get(c, "AXRole") == "AXButton"
                 and it.get(c, "AXIdentifier") == "CancelButton"]
        button = found[0] if len(found) == 1 else None
    close = None
    if sheet is not None:
        close = it.get(sheet, "AXCancelButton")
        if close is None:
            found = [c for c, _ in it.ax.walk(sheet, 4) if it.get(c, "AXRole") == "AXButton"
                     and it.get(c, "AXIdentifier") == "CloseButton"]
            close = found[0] if len(found) == 1 else None
        path = it.get(field, "AXValue")
        if (it.get(sheet, "AXIdentifier") != "GoToWindow" or editor(it, sheet) != field
                or path not in allowed):
            return refuse("sheet, field or destination changed")
    if sheet is not None and close is None and allowed == [""]:
        return refuse("sheet Close missing after clearing path")
    if close is None and button is None:
        return refuse("no owned Cancel or Close button")
    if list(it.get(logic, "AXWindows") or []) != list(windows):
        return refuse("windows changed during census")
    if close is not None:
        if it.ax.perform(close, "AXPress"):
            return refuse("sheet Close failed")
        for _ in range(30):
            time.sleep(.1)
            remaining = it.get(logic, "AXWindows")
            if not remaining:
                return refuse("unreadable windows after Close")
            if panel not in remaining:
                return True
            children = it.get(panel, "AXChildren")
            if children is None:
                return refuse("unreadable panel after Close")
            if sheet not in children:
                return safe_cancel(it, logic, baseline, panel, None, None, [])
        # GoToWindow can consume the first Close by clearing the probe's
        # typed edit. Retry only that transition, after a fresh census.
        current = editor(it, sheet)
        value = it.get(current, "AXValue") if current is not None else None
        it.note(sheet_after_close=dict(same_field=current == field, before=path, after=value))
        if path and current == field and value == "":
            return safe_cancel(it, logic, baseline, panel, sheet, field, [""])
        return refuse("owned sheet still attached after Close")
    return it.ax.perform(button, "AXPress") == 0


def editor(it, sheet):
    fields = [e for e, _ in it.ax.walk(sheet, 4) if it.get(e, "AXIdentifier") == "PathTextField"]
    return fields[0] if len(fields) == 1 else None


def panel_gone(panels):
    for _ in range(30):
        if not panels():
            return True
        time.sleep(.1)
    return False


def valid_bounce(target):
    if not target.is_file():
        return False
    with target.open("rb") as audio:
        header = audio.read(12)
    if header[:4] != b"RIFF" or header[8:] != b"WAVE":
        return False
    info = subprocess.run(["afinfo", str(target)], capture_output=True, text=True, timeout=10)
    duration = re.search(r"estimated duration: ([0-9.]+)", info.stdout)
    # The whole project: 128 bars of 4/4 at 120 bpm, although one bar is selected. Allow encoder padding.
    return bool(info.returncode == 0 and duration and abs(float(duration.group(1)) - 256) < .1
                and "48000 Hz" in info.stdout)


# A bounce takes about 10 s, its windows less than this probe needs to see which one is open. So the disturbance comes at
# fixed moments, spread over the whole bounce, and every answer has to be right whatever stage it met.
CANCEL_AT = [.1, .3, .5, .7, .9, 1.3, 2, 4, 6, 8, 10]  # only one before the press, in the first second, can stop it
AWAY_AT = [.2, 1, 3]
cases = ["front", "between", "unresolved_panel", *(f"away@{t}" for t in AWAY_AT), *(f"cancel@{t}" for t in CANCEL_AT)]
points = ["metronome", "front", "between", "unresolved_panel", "away", "cancel_stops", "cancel_is_harmless"]


def withheld(reply, attached):
    # The sheet is seen itself, or by the confirm button that it switches off.
    named = reply.get("failure_stage") == "unexpected_sheet" or (
        reply.get("failure_stage") == "confirm_button_off" and "sheet was left open" in reply.get("hint", ""))
    return (attached and reply.get("state") == "C" and named
            and reply.get("safe_to_retry") is False and reply.get("write_attempted") is False)


def bounce(it, check):
    from measure_2001_submit import open_outputs
    K = it.AppKit
    app = K.NSApplication.sharedApplication()
    app.setActivationPolicy_(K.NSApplicationActivationPolicyRegular)
    app.finishLaunching()
    logic = it.app()
    read = open_outputs(it.L.logic_pid(), "LPM-")
    remembered = set()
    outcomes = {"away": [], "cancel": []}
    todo, tries = list(cases), {}
    while todo:
        case = todo.pop(0)
        kind, _, moment = case.partition("@")
        tries[case] = tries.get(case, 0) + 1
        it.bring(it.L.LOGIC_BUNDLE)
        it.ready()
        if it.dialog_window() is not None or read():
            raise RuntimeError("unexpected dialog or ongoing export")
        if case == "front":
            button = it.pane("metronome")
            click = it.get(button, "AXValue") if button is not None else None
        baseline = list(it.get(logic, "AXWindows") or [])
        if not baseline:
            raise RuntimeError("unreadable window baseline")
        dest = it.out / (case if tries[case] == 1 else f"{case}-{tries[case]}")
        dest.mkdir()
        target = dest / "Focus.wav"
        logger = K.NSWindow.alloc().initWithContentRect_styleMask_backing_defer_(
            ((100, 100), (360, 100)), K.NSWindowStyleMaskTitled, K.NSBackingStoreBuffered, False)
        logger.setTitle_("Bounce focus probe")
        logger.setReleasedWhenClosed_(False)
        keys = []
        seen = set()
        inventories = {folder: set(folder.iterdir()) for folder in remembered}
        opened, closed, stop = threading.Event(), threading.Event(), threading.Event()

        def watch():
            while not stop.is_set():
                paths = read()
                for path in paths:
                    if path.parent not in inventories:
                        inventories[path.parent] = set(path.parent.iterdir()) - set(paths)
                    seen.add(path)
                    opened.set()
                if seen and not paths:
                    closed.set()
                stop.wait(.01)

        def pump():
            event = app.nextEventMatchingMask_untilDate_inMode_dequeue_(
                K.NSEventMaskAny, K.NSDate.dateWithTimeIntervalSinceNow_(.003), K.NSDefaultRunLoopMode, True)
            if event:
                if event.type() in (K.NSEventTypeKeyDown, K.NSEventTypeKeyUp):
                    keys.append(event.keyCode())
                else:
                    app.sendEvent_(event)

        params = dict(path=str(it.copy), output_dir=str(dest), filename="Focus", file_type="wav",
                      bit_depth="24", sample_rate=48000, range="project", timeout_seconds=45)
        response = None
        sent = active = sheet = overtaken = False
        name = None
        panel = challenge = field = None
        try:
            with ThreadPoolExecutor(2) as pool:
                watcher = pool.submit(watch)
                try:
                    start, front = time.monotonic(), it.front()
                    it.export_pending = True
                    request = it.submit("tools/call", {"name": "logic_project", "arguments": {
                        "command": "bounce", "params": params}})
                    response = pool.submit(it.receive, request, 65)
                    while not response.done():
                        pump()
                        if kind == "away" and time.monotonic() - start >= float(moment) and not logger.isVisible():
                            logger.makeKeyAndOrderFront_(None)
                            app.activateIgnoringOtherApps_(True)
                        if kind == "away" and logger.isVisible() and app.isActive():
                            active = True
                        windows = it.get(logic, "AXWindows")
                        if not windows:
                            continue
                        new = [w for w in windows if w not in baseline]
                        stage = None
                        if len(new) == 1 and it.get(new[0], "AXIdentifier") == "save-panel":
                            panel = new[0]
                            sheet |= any(it.get(c, "AXRole") == "AXSheet" for c in it.ax.children(panel))
                            controls = [e for e, _ in it.ax.walk(panel, 2)
                                        if it.get(e, "AXIdentifier") == "saveAsNameTextField"]
                            if len(controls) == 1:
                                if case == "unresolved_panel" and challenge is None and not sheet and not overtaken:
                                    if it.ax.set(controls[0], "AXSelectedText", "/"):
                                        raise RuntimeError("could not attach probe sheet")
                                    for _ in range(40):
                                        attached = [c for c in it.ax.children(panel) if it.get(c, "AXRole") == "AXSheet"]
                                        if len(attached) == 1 and it.get(attached[0], "AXIdentifier") == "GoToWindow":
                                            challenge = attached[0]
                                            field = editor(it, challenge)
                                            break
                                        time.sleep(.05)
                                    if challenge is not None and field is None:
                                        raise RuntimeError("probe sheet editor unavailable")
                                    # The server writes its name into the same field at that moment; then no sheet comes.
                                    overtaken = challenge is None
                                value = it.get(controls[0], "AXValue") or ""
                                if re.fullmatch(r"LPM-[0-9A-Fa-f-]{32,36}", value):
                                    name = value
                                stage = "named" if name else "panel"
                            if (case, stage) in (("between", "named"),) and not logger.isVisible():
                                logger.makeKeyAndOrderFront_(None)
                                app.activateIgnoringOtherApps_(True)
                            if app.isActive() and logger.isKeyWindow() and it.get(logic, "AXFrontmost") == 0:
                                active |= panel in (it.get(logic, "AXWindows") or [])
                        elif len(new) == 1 and panel is None and it.copy.stem in (it.get(new[0], "AXTitle") or ""):
                            stage = "settings"
                        if opened.is_set():
                            stage = "closed" if closed.is_set() else "render"
                        if kind == "cancel" and time.monotonic() - start >= float(moment) and not sent and not response.done():
                            it.server.stdin.write(json.dumps({"jsonrpc": "2.0", "method": "notifications/cancelled",
                                "params": {"requestId": request, "reason": case}}) + "\n")
                            it.server.stdin.flush()
                            sent = True
                    message = response.result()
                    reply, refused = it.record_reply("project.bounce", params, front, start, message.get("result", {}))
                    end = time.monotonic() + (5 if sent else .5)
                    while time.monotonic() < end:
                        pump()
                finally:
                    stop.set()
                    watcher.result()
            remembered.update(inventories)
            left = [str(p) for folder, old in inventories.items() for p in set(folder.iterdir()) - old]
            files = list(dest.iterdir())
            valid = target in files and valid_bounce(target)
            if not sent:
                valid &= files == [target]
            clean = not left and not keys and not sheet and not read() and it.dialog_window() is None
            measured = len(seen) == 1 and any(p.stem == name for p in seen)
            if case == "unresolved_panel":
                attached = (challenge is not None and panel in (it.get(logic, "AXWindows") or [])
                            and challenge in it.ax.children(panel) and editor(it, challenge) == field)
                ok = withheld(reply, attached) and not files and not seen and not keys
            elif kind == "cancel":
                acknowledged = (message.get("error", {}).get("code") == -32800
                                or "cancel" in str(reply.get("failure_stage") or reply.get("error")).lower())
                stopped = sent and acknowledged and clean and not seen and not files
                # The name stands in the Save panel for a moment only. This probe can miss it; the server can't be wrong for that.
                whole = measured or (name is None and len(seen) == 1)
                finished = clean and whole and valid and not refused and reply.get("state") == "A"
                # Once Logic writes, the answer is either the whole file or that it was cancelled and nothing is left.
                gone = sent and acknowledged and clean and (valid or not files) and not any(p != target for p in files)
                ok = stopped or finished or gone
                outcomes["cancel"].append((moment, "stopped" if stopped else "finished" if finished else "gone" if gone else "WRONG"))
            elif kind == "away":
                finished = clean and measured and valid and not refused and reply.get("state") == "A"
                refused_safely = clean and refused and not seen and not files and reply.get("write_attempted") is False
                ok = active and (finished or refused_safely)
                outcomes["away"].append((moment, "finished" if finished else "refused" if refused_safely else "WRONG", active))
            else:
                ok = (clean and measured and valid and not refused and reply.get("state") == "A"
                      and (active if case != "front" else it.front() == it.L.LOGIC_BUNDLE))
            evidence = dict(case=case, name=name, sources=list(map(str, seen)), extra=left, keys=keys, active=active,
                            cancelled=sent, files=list(map(str, files)), valid=valid, sheet=sheet, reply=message)
            it.note(**evidence)
            if case == "front":
                current = it.pane("metronome")
                after = it.get(current, "AXValue") if current is not None else None
                expected = {0: "off", 1: "on"}.get(click, "unreadable")
                check("metronome", valid and not refused and click == after and reply.get("metronome") == expected
                      and bool(reply.get("advice")) == (click == 1), [click, after, reply])
            missed = case == "between" and not active or overtaken
            # Overtaken, the "/" replaced the server's name: refused with nothing written, or the bounce went on.
            harmless = clean and (valid or overtaken and refused and not files and not seen)
            if missed and not ok and harmless and tries[case] < 6:
                todo.insert(0, case)
            elif kind == case:
                check(case, ok, evidence)
            elif not ok:
                it.note(wrong=case)
        finally:
            logger.close()
            it.bring(it.L.LOGIC_BUNDLE)
            if panel is not None and panel in (it.get(logic, "AXWindows") or []):
                if not safe_cancel(it, logic, baseline, panel, challenge, field, ["/", ""]):
                    raise RuntimeError("could not safely cancel owned Save panel")
                if not panel_gone(lambda: [w for w in it.get(logic, "AXWindows") or [] if w == panel]):
                    raise RuntimeError("Save panel did not close")
            if read() or it.dialog_window() is not None:
                raise RuntimeError("render or panel still present")
            if response is None or not response.done() or response.exception() is not None:
                raise RuntimeError("export response unresolved")
            it.export_pending = False
    away, cancel = outcomes["away"], outcomes["cancel"]
    it.note(outcomes=outcomes)
    check("away", len(away) == len(AWAY_AT) and all(a[1] != "WRONG" and a[2] for a in away), away)
    check("cancel_stops", sum(c[1] == "stopped" for c in cancel) >= 3, cancel)
    check("cancel_is_harmless", len(cancel) == len(CANCEL_AT) and all(c[1] != "WRONG" for c in cancel), cancel)


if __name__ == "__main__":
    run(bounce, *points)
