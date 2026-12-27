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
import traceback

from recipe_runner import FIXTURE, Live


def diagnose(it, error):
    frame = traceback.extract_tb(error.__traceback__)[-1]
    info = dict(error=repr(error), source=f"{frame.filename}:{frame.lineno}")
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


def safe_cancel(it, logic, baseline, panel, sheet, field, allowed):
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
        elif it.get(w, "AXIdentifier") != "save-panel" or sheets != ([] if sheet is None else [sheet]):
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


def submission_result(reply, files, target, panels):
    safe = (reply.get("state") == "C" and reply.get("failure_stage") == "folder_key_withheld"
            and reply.get("safe_to_retry") is False and not files and not panels)
    if reply.get("state") != "A" or panels or files != [target]:
        return safe, False
    with target.open("rb") as audio:
        header = audio.read(12)
    if header[:4] != b"RIFF" or header[8:] != b"WAVE":
        return False, False
    info = subprocess.run(["afinfo", str(target)], capture_output=True, text=True, timeout=10)
    duration = re.search(r"estimated duration: ([0-9.]+)", info.stdout)
    return False, bool(info.returncode == 0 and duration and float(duration.group(1)) > 0
                       and "48000 Hz" in info.stdout)


def bounce(it, check):
    for conflict in (False, True):
        attempt(it, check, conflict)
    attempt(it, check, False, foreground=True)
    attempt(it, check, False, late=True)


def attempt(it, check, conflict, late=False, foreground=False):
    """Take focus during Go to Folder, logging only key codes delivered to this app."""
    K = it.AppKit
    app = K.NSApplication.sharedApplication()
    app.setActivationPolicy_(K.NSApplicationActivationPolicyRegular)
    if not conflict and not late and not foreground:
        app.finishLaunching()
    window = K.NSWindow.alloc().initWithContentRect_styleMask_backing_defer_(
        ((100, 100), (360, 100)), K.NSWindowStyleMaskTitled, K.NSBackingStoreBuffered, False)
    window.setTitle_("Bounce focus probe")
    window.setReleasedWhenClosed_(False)
    logic = it.app()
    keys = []

    def panels():
        windows = it.get(logic, "AXWindows")
        if not windows:
            raise RuntimeError("Logic windows unreadable")
        return [w for w in windows if it.get(w, "AXIdentifier") == "save-panel"]

    def sheets(panel):
        children = it.get(panel, "AXChildren")
        if children is None:
            raise RuntimeError("unreadable panel")
        return [it.get(c, "AXIdentifier") for c in children if it.get(c, "AXRole") == "AXSheet"]

    def pump():
        event = app.nextEventMatchingMask_untilDate_inMode_dequeue_(
            K.NSEventMaskAny, K.NSDate.dateWithTimeIntervalSinceNow_(.005), K.NSDefaultRunLoopMode, True)
        if event:
            if event.type() == K.NSEventTypeKeyDown:
                keys.append(event.keyCode())
            else:
                app.sendEvent_(event)

    it.bring(it.L.LOGIC_BUNDLE)
    if panels():
        raise RuntimeError("unexpected save panel")
    baseline = list(it.get(logic, "AXWindows") or [])
    if not baseline:
        raise RuntimeError("no window baseline")
    owned = sheet = field = None
    edited = False
    first_field = None
    readings = []
    changes = []
    active = False
    dest = it.out / ("foreground" if foreground else "submission" if late else "conflict" if conflict else "bounces")
    alternate = str(it.out) + "/"
    dest.mkdir()
    try:
        with ThreadPoolExecutor(1) as pool:
            call = pool.submit(it.call, "project.bounce", dict(path=str(it.copy), output_dir=str(dest), filename="Focus",
                               file_type="wav", bit_depth="24", sample_rate=48000, range="project"))
            while not call.done():
                if owned is None:
                    for panel in panels():
                        if "GoToWindow" in sheets(panel):
                            if panel in baseline:
                                raise RuntimeError("pre-existing panel")
                            sheet, = [c for c in it.ax.children(panel) if it.get(c, "AXRole") == "AXSheet"]
                            owned = panel
                            if not late and not foreground:
                                window.makeKeyAndOrderFront_(None)
                                app.activateIgnoringOtherApps_(True)
                            break
                if sheet is not None and not edited:
                    field = editor(it, sheet)
                    if field is not None:
                        if first_field is None:
                            first_field = field
                        reading = (field == first_field, it.get(field, "AXValue"))
                        if late and reading == (True, str(dest) + "/") and not window.isVisible():
                            window.makeKeyAndOrderFront_(None)
                            app.activateIgnoringOtherApps_(True)
                        if not readings or readings[-1] != reading:
                            readings.append(reading)
                            changes.append(dict(at=time.monotonic(), active=app.isActive(),
                                                frontmost=it.get(logic, "AXFrontmost"),
                                                focused=it.get(field, "AXFocused"), value=reading[1]))
                    if conflict and field is not None and it.get(field, "AXValue") == str(dest) + "/":
                        edited = it.ax.set(field, "AXValue", alternate) == 0
                pump()
                if owned is not None and not active and app.isActive() and window.isKeyWindow():
                    active = "GoToWindow" in sheets(owned) and not call.done()
            reply, _ = call.result()
            end = time.monotonic() + .5
            while time.monotonic() < end:
                pump()
        left = [sheets(p) for p in panels()]
        if owned is not None and it.get(owned, "AXRole") == "AXWindow" and owned not in panels():
            raise RuntimeError("owned panel still readable outside the window list")
        stage = reply.get("failure_stage")
        retry = reply.get("safe_to_retry")
        evidence = dict(active=active, keys=keys, returns=keys.count(36), escapes=keys.count(53),
                        changes=changes, remaining_panels=left, stage=stage, retry=retry, files=list(dest.iterdir()))
        if left:
            current = editor(it, sheet) if sheet is not None else None
            evidence.update(buttons=[(it.get(c, "AXIdentifier"), it.get(c, "AXTitle"), it.get(c, "AXEnabled"))
                                     for c, _ in it.ax.walk(owned, 5) if it.get(c, "AXRole") == "AXButton"] if owned else [],
                            readings=readings, same_sheet=owned in panels() and sheet in it.ax.children(owned),
                            same_field=current == first_field, expected=str(dest) + "/",
                            actual=it.get(current, "AXValue") if current is not None else None,
                            hint=reply.get("hint"))
        it.note(observed=evidence, conflict=conflict, edited=edited)
        if late or foreground:
            safe, submitted = submission_result(reply, evidence["files"], dest / "Focus.wav", left)
            if foreground:
                check("foreground_wav", submitted and not keys and it.front() == it.L.LOGIC_BUNDLE, evidence)
            else:
                check("focus_at_submission", active and not keys and (safe or submitted), evidence)
            return
        if conflict:
            remains = (active and edited and not keys and not evidence["files"] and panels() == [owned]
                       and left == [["GoToWindow"]] and sheet in it.ax.children(owned)
                       and editor(it, sheet) == field and it.get(field, "AXValue") == alternate)
            check("edited_sheet_preserved", remains and "left open" in reply.get("hint", ""), evidence)
            check("retry_with_panel_open", remains and reply.get("state") == "C" and retry is False, evidence)
            return
        check("front_during_sheet", active, evidence)
        check("no_foreign_keys", active and not keys, evidence)
        check("refusal", active and stage == "folder_key_withheld" and reply.get("state") == "C"
              and not evidence["files"], evidence)
        check("retry_withheld", active and retry is False, evidence)
        check("panel_closed", active and not left, evidence)
    finally:
        window.close()
        it.bring(it.L.LOGIC_BUNDLE)
        if owned is not None and owned in panels():
            allowed = [alternate] if edited else [str(dest) + "/"]
            # The probe owns this disposable project and logged the exact
            # transition while its own key window was active.
            if (not conflict and active and not keys and field == first_field
                    and readings[-2:] == [(True, str(dest) + "/"), (True, "")]
                    and changes[-1]["active"] and changes[-1]["frontmost"] == 0):
                allowed.append("")
            if field is None or not safe_cancel(it, logic, baseline, owned, sheet, field, allowed):
                raise RuntimeError("no safe Cancel after complete window census")
            if not panel_gone(panels):
                raise RuntimeError("panel still open after probe cleanup")


if __name__ == "__main__":
    run(bounce, "front_during_sheet", "no_foreign_keys", "refusal", "retry_withheld", "panel_closed",
        "edited_sheet_preserved", "retry_with_panel_open", "foreground_wav", "focus_at_submission")
