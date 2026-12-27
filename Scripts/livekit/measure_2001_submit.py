#!/usr/bin/env python3
"""Under LIVE.lock. Measure sheet submission without ever pressing Save."""
import time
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

    def trial(way, stolen):
        label = way + ("_away" if stolen else "_front")
        folder = it.out / label
        folder.mkdir()
        marker = folder / "Destination.txt"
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
            for table, _ in it.ax.walk(sheet, 5):
                if it.get(table, "AXRole") in ("AXTable", "AXOutline", "AXList"):
                    rows = it.get(table, "AXRows") or it.ax.children(table)
                    if rows:
                        suggestions.append((table, rows[0]))
            if stolen:
                logger = K.NSWindow.alloc().initWithContentRect_styleMask_backing_defer_(
                    ((100, 100), (360, 100)), K.NSWindowStyleMaskTitled, K.NSBackingStoreBuffered, False)
                logger.setReleasedWhenClosed_(False)
                logger.setTitle_("Bounce submission key logger")
                logger.makeKeyAndOrderFront_(None)
                app.activateIgnoringOtherApps_(True)
                wait(lambda: app.isActive() and logger.isKeyWindow())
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
            folder.rmdir()

    for way in ways:
        for stolen in (False, True):
            trial(way, stolen)


if __name__ == "__main__":
    run(measure, *(way + suffix for way in ways for suffix in ("_front", "_away")), live=Native)
