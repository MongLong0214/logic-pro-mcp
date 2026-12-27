#!/usr/bin/env python3
"""Under LIVE.lock. Compare native sheet actions with UUID-named, sheetless bounces."""
import ctypes
import errno
import os
import re
import shutil
import stat
import struct
import subprocess
import threading
import time
import uuid
from concurrent.futures import ThreadPoolExecutor
from urllib.parse import unquote, urlparse
from pathlib import Path

from probe_2001 import editor, panel_gone, run, safe_cancel
from recipe_runner import Live


class Native(Live):
    def start(self):
        # The common runner opens and discards the fixture. No MCP calls.
        import objc
        from Foundation import NSBundle
        objc.loadBundleFunctions(NSBundle.bundleWithPath_(self.L.HISERVICES), self.ax.f,
                                 [("AXUIElementGetPid", b"i@o^i")])


ways = ("owner", "logic", "AXPress", "AXConfirm", "AXSelectedRows")


def open_outputs(pid, token):
    # Darwin sys/proc_info.h: proc_fdinfo is two 32-bit words. The path
    # terminates vnode_fdinfowithpath, after proc_fileinfo and vnode_info.
    lib = ctypes.CDLL("/usr/lib/libproc.dylib", use_errno=True)
    capacity = lib.proc_pidinfo(pid, 1, ctypes.c_uint64(0), None, 0) + 4096
    fds = ctypes.create_string_buffer(capacity)
    info = ctypes.create_string_buffer(4096)
    def read():
        n = lib.proc_pidinfo(pid, 1, ctypes.c_uint64(0), fds, capacity)
        if n <= 0 or n >= capacity or n % 8:
            raise RuntimeError(f"PROC_PIDLISTFDS incomplete: {n}, errno={ctypes.get_errno()}")
        paths = {}
        for fd, kind in struct.iter_unpack("=iI", fds.raw[:n]):
            if kind != 1:
                continue
            size = lib.proc_pidfdinfo(pid, fd, 2, info, len(info))
            if size <= 0 and ctypes.get_errno() in (errno.EBADF, errno.ENOENT):
                continue  # closed between the two calls
            if size < 1064:
                raise RuntimeError(f"vnode path unreadable fd={fd} size={size} errno={ctypes.get_errno()}")
            raw = info[size-1024:size].split(b"\0", 1)[0]
            if token.encode() not in raw:
                continue
            path = Path(os.fsdecode(raw))
            if path.is_absolute() and token in path.name:
                paths[path] = struct.unpack_from("=I4xQ", info, 24)
        return paths
    return read


def identity(path):
    st = path.lstat()
    if not stat.S_ISREG(st.st_mode) or st.st_nlink != 1:
        raise RuntimeError(f"unexpected file type or link count: {path}")
    return st.st_dev & 0xffffffff, st.st_ino, st.st_size, st.st_mtime_ns


def check_audio(path):
    result = subprocess.run(["afinfo", str(path)], text=True, capture_output=True, timeout=5)
    duration = re.search(r"estimated duration: ([0-9.]+)", result.stdout)
    if result.returncode or not duration or float(duration.group(1)) <= 0:
        raise RuntimeError(f"invalid audio header: {path}")


def transfer(src, dst, token, proof):
    if not token or token not in src.name or token not in dst.name or identity(src) != proof:
        raise RuntimeError("source identity changed or name not owned")
    if proof[0] == (dst.parent.stat().st_dev & 0xffffffff):
        libc = ctypes.CDLL(None, use_errno=True)
        if libc.renamex_np(os.fsencode(src), os.fsencode(dst), 4):  # RENAME_EXCL
            raise OSError(ctypes.get_errno(), "exclusive rename failed")
        if identity(dst) != proof:
            raise RuntimeError("renamed file differs")
    else:
        with src.open("rb") as original, dst.open("xb") as copy:
            shutil.copyfileobj(original, copy)
            copy.flush()
            os.fsync(copy.fileno())
        with src.open("rb") as original, dst.open("rb") as copy:
            for block in iter(lambda: original.read(1048576), b""):
                if copy.read(len(block)) != block:
                    raise RuntimeError("copy differs")
            if copy.read(1) or identity(src) != proof:
                raise RuntimeError("source or copy changed")
        src.unlink()
    check_audio(dst)


def observe_save(read, press, pump, folder, token, expected):
    seen = {}
    stop = threading.Event()

    def watch():
        quiet = None
        previous = {}
        while not stop.is_set():
            opened = read()
            for path, inode in opened.items():
                if seen.setdefault(path, inode) != inode:
                    raise RuntimeError(f"replaced output: {path}")
            if seen and not opened:
                current = {p: identity(p) for p in seen if p.exists()}
                if current != previous or not current:
                    quiet = None
                elif quiet is None:
                    quiet = time.monotonic()
                elif time.monotonic() - quiet > (1 if len(current) >= expected else 6):
                    return current
                previous = current
            else:
                quiet = None
            stop.wait(.01)
        return {}

    if read():
        raise RuntimeError("UUID already in use before Save")
    with ThreadPoolExecutor(1) as pool:
        watcher = pool.submit(watch)
        try:
            status = press()
            end = time.monotonic() + 35
            while not watcher.done() and time.monotonic() < end:
                pump(.025)
        finally:
            stop.set()
        files = watcher.result()
    print("SAVE", token, status, "seen", list(map(str, seen)), "stable", files, flush=True)
    if not files or read():
        return []
    for path, proof in files.items():
        if proof[:2] != seen[path] or not proof[2]:
            raise RuntimeError(f"unproven source {path}")
        check_audio(path)
    moved = []
    for path, proof in files.items():
        if read():
            raise RuntimeError("Logic reopened the output")
        target = folder / path.name.replace(token, "Delivered-" + token)
        transfer(path, target, token, proof)
        moved.append((target, identity(target)))
    try:
        return [str(p) for p, _ in moved]
    finally:
        for p, proof in moved:
            if token in p.name and identity(p) == proof:
                p.unlink()


def suggestion_paths(it, row):
    paths = set()
    for node, _ in it.ax.walk(row, 4):
        for key in ("AXURL", "AXPath", "AXValue", "AXTitle", "AXDescription"):
            value = it.get(node, key)
            if hasattr(value, "isFileURL") and value.isFileURL():
                value = (value.filePathURL() or value).path()
            if isinstance(value, str) and value.startswith("file://"):
                value = unquote(urlparse(value).path)
            if isinstance(value, str) and value.startswith("/"):
                paths.add(str(Path(value)))
    return sorted(paths)


def measure(it, check):
    import Quartz
    K = it.AppKit
    app = K.NSApplication.sharedApplication()
    app.setActivationPolicy_(K.NSApplicationActivationPolicyRegular)
    app.finishLaunching()
    logic = it.app()
    pid = it.L.logic_pid()
    keys = []

    def pump(seconds):
        end = time.monotonic() + seconds
        while time.monotonic() < end:
            event = app.nextEventMatchingMask_untilDate_inMode_dequeue_(
                K.NSEventMaskAny, K.NSDate.dateWithTimeIntervalSinceNow_(.01), K.NSDefaultRunLoopMode, True)
            if event:
                if event.type() == K.NSEventTypeKeyDown:
                    keys.append(event.keyCode())
                else:
                    app.sendEvent_(event)

    def wait(read, seconds=5):
        end = time.monotonic() + seconds
        while time.monotonic() < end:
            value = read()
            if value:
                return value
            pump(.05)
        raise RuntimeError(f"timed out at {read.__code__.co_firstlineno}")

    def windows():
        result = it.get(logic, "AXWindows")
        if not result:
            raise RuntimeError("unreadable windows")
        return list(result)

    def sheets(panel):
        children = it.get(panel, "AXChildren")
        if children is None or any(it.get(c, "AXRole") is None for c in children):
            raise RuntimeError("unreadable panel")
        return [c for c in children if it.get(c, "AXRole") == "AXSheet"]

    def marker_visible(panel, marker):
        for e, _ in it.ax.walk(panel, 12):
            if it.get(e, "AXRole") != "AXTextField":
                continue
            url = it.get(e, "AXURL")
            if url and url.isFileURL() and Path((url.filePathURL() or url).path()).resolve() == marker:
                return True
        return False

    def logger_window():
        logger = K.NSWindow.alloc().initWithContentRect_styleMask_backing_defer_(
            ((100, 100), (360, 100)), K.NSWindowStyleMaskTitled, K.NSBackingStoreBuffered, False)
        logger.setReleasedWhenClosed_(False)
        logger.setTitle_("Bounce submission key logger")
        logger.makeKeyAndOrderFront_(None)
        app.activateIgnoringOtherApps_(True)
        wait(lambda: app.isActive() and logger.isKeyWindow())
        return logger

    def trial(way, stolen):
        label = trials[way, stolen]
        unique = way in ("unique", "between", "multi")
        token = "LPM-" + uuid.uuid4().hex
        folder = it.out / label
        folder.mkdir()
        marker = folder / (token + ".txt")
        marker.write_text(label)
        path = str(folder) + "/"
        it.bring(it.L.LOGIC_BUNDLE)
        it.ready()
        pump(1.5)
        baseline = windows()
        if it.dialog_window() is not None:
            raise RuntimeError("unexpected initial dialog")
        it.press_menu(["fileMenuBar", "bounceMenuItem", "projectOrSectionMenuItem"])
        dialog = wait(it.dialog_window)
        title = it.get(dialog, "AXTitle")
        if not title or it.copy.stem not in title or dialog in baseline or [w for w in windows() if w not in baseline] != [dialog]:
            raise RuntimeError("unproven bounce dialog")
        if unique:
            boxes = [b for area in it.ax.children(dialog) if it.get(area, "AXRole") == "AXScrollArea"
                     for b, _ in it.ax.walk(area, 4) if it.get(b, "AXRole") == "AXCheckBox"]
            def matches(b, key):
                return any(it.L.matches(it.get(b, attr), key) for attr in ("AXTitle", "AXDescription"))
            pcm, = [b for b in boxes if matches(b, "bounceUncompressedDestination")]
            add, = [b for b, _ in it.ax.walk(dialog, 3) if it.get(b, "AXRole") == "AXCheckBox"
                    and matches(b, "bounceAddToProjectSetting")]
            wanted = [pcm]
            if way == "multi":
                mp3, = [b for b in boxes if "MP3" in (it.get(b, "AXDescription"), it.get(b, "AXTitle"))]
                wanted.append(mp3)
            for box in [pcm] + [b for b in boxes if b != pcm] + [add]:
                value = it.get(box, "AXValue")
                if value not in (0, 1):
                    raise RuntimeError("unreadable bounce destination")
                if value != (box in wanted):
                    it.ax.perform(box, "AXPress")
                    wait(lambda: it.get(box, "AXValue") == (box in wanted))
            options = [it.get(b, "AXValue") for b, _ in it.ax.walk(dialog, 4)
                       if it.get(b, "AXRole") == "AXPopUpButton"]
            expected = 2 if any(str(v).casefold() == "split" for v in options) else 1
            expected += len(wanted) - 1
            print("PCM options", options, "expected", expected, flush=True)
        ok, = [b for b, _ in it.ax.walk(dialog, 6) if it.get(b, "AXRole") == "AXButton"
               and any(it.L.matches(it.get(b, attr), "okButton") for attr in ("AXTitle", "AXDescription"))]
        if it.ax.perform(ok, "AXPress"):
            raise RuntimeError("bounce settings OK failed")
        panel, = wait(lambda: [w for w in windows() if w not in baseline and it.get(w, "AXIdentifier") == "save-panel"
                               and it.get(w, "AXTitle") == title])
        sheet = field = logger = None
        keys.clear()
        try:
            if sheets(panel) or [w for w in windows() if w not in baseline] != [panel]:
                raise RuntimeError("unexpected dialog beside Save")
            filename, = [e for e, _ in it.ax.walk(panel, 2) if it.get(e, "AXIdentifier") == "saveAsNameTextField"]
            if unique:
                if stolen and way == "unique":
                    logger = logger_window()
                if it.ax.set(filename, "AXValue", token):
                    raise RuntimeError("could not set unique filename")
                wait(lambda: it.get(filename, "AXValue") == token)
                if way == "between":
                    logger = logger_window()
                save, = [e for e, _ in it.ax.walk(panel, 2) if it.get(e, "AXIdentifier") == "OKButton"]
                wait(lambda: it.get(save, "AXEnabled") == 1)
                def press():
                    if ([w for w in windows() if w not in baseline] != [panel] or sheets(panel)
                            or it.get(panel, "AXTitle") != title or it.get(filename, "AXValue") != token
                            or it.get(logic, "AXFrontmost") != int(not stolen)
                            or (stolen and not logger.isKeyWindow())):
                        raise RuntimeError("changed panel, name or foreground before Save")
                    return it.ax.perform(save, "AXPress")
                outputs = observe_save(open_outputs(pid, token), press, pump, folder, token, expected)
                pump(.5)
                result = dict(trial=label, token=token, delivered=outputs, expected=expected,
                              closed=panel not in windows(), foreign_keys=list(keys))
                print(result, flush=True)
                it.note(**result)
                mp3_count = sum(Path(p).suffix.lower() == ".mp3" for p in outputs)
                check(label, result["closed"] and len(outputs) == expected and not keys
                      and mp3_count == int(way == "multi"), result)
                return
            if it.ax.set(filename, "AXSelectedText", "/"):
                raise RuntimeError("cannot request Go to Folder")
            sheet, = wait(lambda: sheets(panel))
            if it.get(sheet, "AXIdentifier") != "GoToWindow":
                raise RuntimeError("unexpected sheet")
            field = wait(lambda: editor(it, sheet))
            it.ax.set(field, "AXFocused", True)
            it.ax.set(field, "AXValue", path)
            wait(lambda: it.get(field, "AXValue") == path)
            pump(.65)
            status, owner = it.ax.f["AXUIElementGetPid"](sheet, None)
            if status or owner <= 0:
                raise RuntimeError("sheet owner pid unreadable")
            process = K.NSRunningApplication.runningApplicationWithProcessIdentifier_(owner)
            bundle = str(process.bundleIdentifier()) if process else None
            if owner != pid and (bundle or "").lower() != "com.apple.appkit.xpc.openandsavepanelservice":
                raise RuntimeError(f"unexpected sheet owner {owner} {bundle}")
            suggestions = []
            candidates = []
            for table, _ in it.ax.walk(sheet, 5):
                if it.get(table, "AXRole") in ("AXTable", "AXOutline", "AXList"):
                    for row in it.get(table, "AXRows") or it.ax.children(table):
                        paths = suggestion_paths(it, row)
                        candidates.append(paths)
                        if paths == [str(folder)] and not any(r == row for _, r in suggestions):
                            suggestions.append((table, row))
            print(label, "suggestion paths", candidates, flush=True)
            if stolen:
                logger = logger_window()
            if (windows()[0] != panel or sheets(panel) != [sheet] or editor(it, sheet) != field
                    or it.get(field, "AXValue") not in ([path, ""] if stolen else [path])
                    or bool(it.get(logic, "AXFrontmost")) == stolen):
                raise RuntimeError("sheet or foreground changed")
            value = it.get(field, "AXValue")
            action = "no unique suggestion"
            if way in ("owner", "logic"):
                target = owner if way == "owner" else pid
                if it.ax.f["AXUIElementGetPid"](sheet, None) != (0, owner):
                    raise RuntimeError("sheet owner changed")
                for down in (True, False):
                    event = Quartz.CGEventCreateKeyboardEvent(None, 36, down)
                    Quartz.CGEventSetFlags(event, 0)
                    Quartz.CGEventPostToPid(target, event)
                action = f"pid {target}"
            elif len(suggestions) == 1:
                table, row = suggestions[0]
                action = (it.ax.set(table, "AXSelectedRows", [row]) if way == "AXSelectedRows"
                          else it.ax.perform(row, way))
            pump(3)
            closed = panel in windows() and not sheets(panel)
            right = closed and marker_visible(panel, marker.resolve())
            result = dict(trial=label, owner=owner, bundle=bundle, logic=pid, action=action, editor=value,
                          suggestions=len(suggestions), closed=closed, right_folder=right, foreign_keys=list(keys))
            print(result, flush=True)
            it.note(**result)
            check(label, right and not keys and action != "no unique suggestion", result)
        finally:
            if logger:
                logger.close()
            it.bring(it.L.LOGIC_BUNDLE)
            if panel in windows():
                attached = sheets(panel)
                if not safe_cancel(it, logic, baseline, panel, sheet if attached else None, field, [path, ""]):
                    raise RuntimeError("owned panel could not be cancelled")
                if not panel_gone(lambda: [panel] if panel in windows() else []):
                    raise RuntimeError("panel remained open")
            marker.unlink()
            if not any(folder.iterdir()):
                folder.rmdir()

    for way, stolen in trials:
        try:
            trial(way, stolen)
        except Exception as exc:
            from probe_2001 import diagnose
            diagnose(it, exc)
            check(trials[way, stolen], False, repr(exc))
            if it.dialog_window() is not None:
                raise


trials = {("unique", False): "unique_front", ("unique", True): "unique_away",
          ("between", True): "unique_between"}
trials.update({(way, away): way + ("_away" if away else "_front")
               for way in ways for away in (False, True)})


trials["multi", False] = "unique_pcm_mp3"


if __name__ == "__main__":
    run(measure, *trials.values(), live=Native)
