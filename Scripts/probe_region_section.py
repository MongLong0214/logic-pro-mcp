"""Measure the Logic 13 Quantize menu and restore the Region inspector on a disposable copy of QualFixtureR11."""
import json
import shutil
import subprocess
import tempfile
import time
from pathlib import Path
from urllib.parse import unquote, urlparse

from livekit.logic_live_ax import AX, LOGIC_BUNDLE, control_bar_boxes, label, logic_pid, matches

ROOT = Path.home() / ".hermes/cache/logic-cto"
FIXTURE = ROOT / "impl-logic13/R11/fixture/QualFixtureR11.logicx"
QUANTIZE = {s.casefold() for s in label("quantizeModePopupValue")[1]}
SIXTEENTH = {s.casefold() for s in label("quantizeGridSixteenthNote")[1]}
INSPECTORS = {s.casefold() for s in label("mixerInspectorContext")[1]}
REGIONS = {s.casefold() for s in label("regionHelpKeyword")[1]}


def only(items, what):
    if len(items) != 1:
        raise RuntimeError(f"Expected one {what}, found {len(items)}")
    return items[0]


def run(project):
    ax = AX()
    get = ax.value
    pid = logic_pid()
    if not pid:
        raise RuntimeError("Logic is not running")
    app = ax.f["AXUIElementCreateApplication"](pid)

    def window():
        return only([w for w in get(app, "AXWindows") or []
                     if Path(unquote(urlparse(get(w, "AXDocument") or "").path)).resolve() == project
                     and control_bar_boxes(ax, w)], "fixture Arrange window")

    def groups():
        return [e for e, _ in ax.walk(window(), 10) if get(e, "AXRole") == "AXGroup"]

    ax.perform(window(), "AXRaise")
    time.sleep(0.5)
    content = only([e for e in groups() if matches(get(e, "AXDescription"), "trackContentExplicit")],
                   "track content")
    regions = [e for e, _ in ax.walk(content, 8) if get(e, "AXRole") == "AXLayoutItem"
               and matches(get(e, "AXHelp"), "regionHelpKeyword")]
    target = only([e for e in regions if matches(get(e, "AXHelp"), "regionKindMidi")], "MIDI region")
    original = [(e, get(e, "AXSelected")) for e in regions]
    for e in regions:
        state = get(e, "AXSelected")
        if state is None:
            raise RuntimeError("Unreadable region selection")
        if bool(state) != (e == target):
            window()
            ax.set(e, "AXSelected", True)  # Logic toggles the bit.
    time.sleep(0.6)
    if any(get(e, "AXSelected") != (e == target) for e in regions):
        raise RuntimeError("Could not confirm the fixture MIDI selection")

    def children(node, role):
        return [e for e in ax.children(node) if get(e, "AXRole") == role]

    def section():
        inspector = only([e for e in groups() if str(get(e, "AXDescription")).strip().casefold()
                          in INSPECTORS], "Inspector")
        result = []
        for group in children(only(children(inspector, "AXList"), "Inspector list"), "AXGroup"):
            for header in children(group, "AXGroup"):
                for button in children(header, "AXButton"):
                    name = str(get(button, "AXDescription")).strip().casefold()
                    if name in REGIONS and any(str(get(t, "AXValue")).strip().casefold().startswith(name)
                                               for t in children(header, "AXStaticText")):
                        result.append((group, header, button))
        group, header, region = only(result, "Region header")
        controls = [n for n in ax.children(header) if n != region and get(n, "AXRole") != "AXStaticText"]
        if not controls:
            return group, region, None, None
        q = only([n for n in controls if get(n, "AXRole") == "AXButton"
                  and str(get(n, "AXDescription")).casefold() in QUANTIZE], "Quantize heading")
        i = controls.index(q) + 1
        if i >= len(controls) or get(controls[i], "AXRole") != "AXGroup":
            return group, region, q, None
        grid = only([n for n in children(controls[i], "AXButton")
                     if grid_value(n)], "Quantize value")
        return group, region, q, grid

    def grid_value(node):
        if node is None:
            return None
        title, sep, value = str(get(node, "AXDescription")).partition(", ")
        return value.strip() if sep and title.casefold() in QUANTIZE else None

    def dump(phase, group):
        print(phase, flush=True)
        for node, depth in ax.walk(group, 18):
            data = {key: get(node, key) for key in ("AXDescription", "AXTitle", "AXIdentifier",
                                                    "AXValue", "AXEnabled", "AXMenuItemMarkChar")}
            print("  " * depth, get(node, "AXRole"), ax.frame(node),
                  {key: value for key, value in data.items() if value is not None}, flush=True)

    def press(node, what):
        if node is None or get(node, "AXEnabled") == False:
            raise RuntimeError("Missing or disabled " + what)
        if not get(app, "AXFrontmost") or get(app, "AXMainWindow") != window():
            raise RuntimeError("Fixture must be frontmost for " + what)
        print(what, "AXPress", ax.perform(node, "AXPress"), flush=True)
        time.sleep(1)

    def undo():
        bar = get(app, "AXMenuBar")
        edit = only([n for n in children(bar, "AXMenuBarItem") if matches(get(n, "AXTitle"), "editMenuBar")],
                    "Edit menu")
        press(edit, "Refresh Edit")
        menu = only(children(edit, "AXMenu"), "Edit list")
        try:
            undo_item = only([n for n in children(menu, "AXMenuItem") if get(n, "AXIdentifier") == "undo:" or
                              (str(get(n, "AXMenuItemCmdChar")).upper() == "Z"
                               and get(n, "AXMenuItemCmdModifiers") == 0)], "Undo")
            print("Undo title", get(undo_item, "AXTitle"))
            press(undo_item, "Undo")
        finally:
            if get(menu, "AXVisible"):
                ax.perform(menu, "AXCancel")

    def popup_roots(grid):
        roots = []
        def add(node):
            if node is not None and node not in roots:
                roots.append(node)
        for e in (grid, app, window()):
            for menu in children(e, "AXMenu"):
                add(menu)
        for node, _ in ax.walk(section()[0], 8):
            if get(node, "AXRole") == "AXMenu":
                add(node)
        focus = get(app, "AXFocusedUIElement")
        for _ in range(5):
            if focus is None:
                break
            if get(focus, "AXRole") == "AXMenu":
                add(focus)
                break
            focus = get(focus, "AXParent")
        return roots

    opened = []
    try:
        group, region, q, grid = section()
        dump("BEFORE", group)
        if q is None:
            opened.append(1)
            press(region, "Open Region")
            group, region, q, grid = section()
        if grid is None:
            if q is None:
                raise RuntimeError("Region did not open")
            opened.append(2)
            press(q, "Open Quantize")
            group, region, q, grid = section()
        dump("OPEN", group)
        before = grid_value(grid)
        if not before or before.casefold() in SIXTEENTH:
            raise RuntimeError("Expected a grid other than 1/16")
        original_windows = list(get(app, "AXWindows") or [])
        if popup_roots(grid):
            raise RuntimeError("Preexisting menu")
        baseline = cg_windows(pid, "BEFORE GRID")
        if baseline:
            raise RuntimeError("Preexisting popup window")
        popup = None
        attempted = False
        try:
            press(grid, "Open grid")
            cg_windows(pid, "POPUP")
            dump("GRID SUBTREE", grid)
            roots = popup_roots(grid)
            for w in get(app, "AXWindows") or []:
                if w not in original_windows:
                    dump("NEW AX WINDOW", w)
                    for n, _ in ax.walk(w, 8):
                        if get(n, "AXRole") == "AXMenu" and n not in roots:
                            roots.append(n)
            for root in roots:
                dump("POPUP AX TREE", root)
            if not roots:
                focus = get(app, "AXFocusedUIElement")
                if focus is not None:
                    dump("AX FOCUS", focus)
            popup = only(roots, "popup menu")
            leaf = only([n for n in children(popup, "AXMenuItem")
                         if str(get(n, "AXTitle")).strip().casefold() in SIXTEENTH], "1/16 item")
            attempted = True
            press(leaf, "Choose 1/16")
            cg_windows(pid, "AFTER CHOICE")
            current = section()[3]
            print("AFTER CHOICE", get(current, "AXDescription"), flush=True)
            if (grid_value(current) or "").casefold() not in SIXTEENTH:
                raise RuntimeError("1/16 did not read back")
        finally:
            if popup is not None and popup in popup_roots(grid):
                print("Cancel remaining popup", ax.perform(popup, "AXCancel"))
                time.sleep(0.6)
            if cg_windows(pid, "CLEANUP") - baseline and get(app, "AXFrontmost") and get(app, "AXMainWindow") == window():
                subprocess.run(["osascript", "-e", 'tell application "System Events" to key code 53'], check=True)
                time.sleep(0.5)
            if attempted and grid_value(section()[3]) != before:
                undo()
                current = section()[3]
                print("AFTER UNDO", get(current, "AXDescription"), flush=True)
                if grid_value(current) != before:
                    raise RuntimeError("Undo did not restore the original grid")
    finally:
        errors = []
        while opened:
            index = opened.pop()
            try:
                state = section()
                if state[index + 1] is not None:
                    press(state[index], "Restore " + ("Region" if index == 1 else "Quantize"))
                state = section()
                dump("AFTER RESTORE", state[0])
                if state[index + 1] is not None:
                    raise RuntimeError("Section did not collapse")
            except RuntimeError as error:
                errors.append(str(error))
        for node, selected in original:
            if get(node, "AXSelected") == (not selected):
                window()
                ax.set(node, "AXSelected", True)
        if errors:
            raise RuntimeError(errors)


def cg_windows(pid, phase):
    # System Python may ship PyObjC without the Quartz convenience module.
    import objc
    from Foundation import NSBundle
    funcs = {}
    bundle = NSBundle.bundleWithPath_("/System/Library/Frameworks/CoreGraphics.framework")
    objc.loadBundleFunctions(bundle, funcs, [("CGWindowListCopyWindowInfo", b"@II")])
    windows = funcs["CGWindowListCopyWindowInfo"](1, 0)
    if windows is None:
        raise RuntimeError("CGWindowList unavailable")
    print(phase, "CGWindowList", [{k: w.get(k) for k in ("kCGWindowNumber", "kCGWindowLayer",
          "kCGWindowBounds", "kCGWindowName")} for w in windows if w.get("kCGWindowOwnerPID") == pid], flush=True)
    return {w.get("kCGWindowNumber") for w in windows
            if w.get("kCGWindowOwnerPID") == pid and w.get("kCGWindowLayer") == 101}


def main():
    folder = Path(tempfile.mkdtemp(prefix="region-probe-", dir=ROOT / "astra")).resolve()
    project = folder / (folder.name + ".logicx")
    shutil.copytree(FIXTURE, project)
    print(project, flush=True)
    subprocess.run(["open", "-b", LOGIC_BUNDLE, str(project)], check=True)
    try:
        time.sleep(14)
        run(project)
    finally:
        path = json.dumps(str(project), ensure_ascii=False)
        script = f'''tell application id "{LOGIC_BUNDLE}"
            set actualPath to (get path of front document) as text
            if actualPath is not {path} and actualPath is not ({path} & "/") then error "Front document is not the fixture copy"
            close front document saving no
        end tell'''
        subprocess.run(["osascript", "-e", script], check=True, timeout=30)
        shutil.rmtree(folder)


if __name__ == "__main__":
    main()
