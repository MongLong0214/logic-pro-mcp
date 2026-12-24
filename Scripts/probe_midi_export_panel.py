"""Compare cold and warm MIDI Save panels on a fresh Logic launch. Never press Save."""
import json
import os
from pathlib import Path
import secrets
import shutil
import string
import subprocess
import tempfile
import time
from urllib.parse import unquote, urlparse
import uuid

from livekit.logic_live_ax import AX, HISERVICES, LOGIC_BUNDLE, control_bar_boxes, logic_pid, matches
from probe_region_section import FIXTURE, ROOT, only

LISTS = {"AXList", "AXOutline", "AXTable", "AXGrid", "AXCollection", "AXCollectionView"}
FIELDS = ("AXRole", "AXIdentifier", "AXTitle", "AXDescription", "AXValue", "AXSelected",
          "AXEnabled", "AXDocument", "AXURL", "AXFilename")


def wait(read, what, seconds=12):
    end = time.monotonic() + seconds
    while True:
        value = read()
        if value:
            return value
        if time.monotonic() >= end:
            raise RuntimeError("Timed out waiting for " + what)
        time.sleep(0.1)


def sheet_key(code, check):
    # Use the same guarded PyObjC boundary as logic_live_ax, including
    # the live harness's lock and system-dialog checks on each post.
    import objc
    from Foundation import NSBundle
    cg = {}
    objc.loadBundleFunctions(NSBundle.bundleWithPath_("/System/Library/Frameworks/CoreGraphics.framework"), cg, [
        ("CGEventCreateKeyboardEvent", b"@@SZ"),
        ("CGEventSetFlags", b"v@Q"),
        ("CGEventPost", b"vI@"),
    ])
    events = [cg["CGEventCreateKeyboardEvent"](None, code, down) for down in (True, False)]
    if code not in (36, 53) or not all(events) or not check():
        raise RuntimeError("Withholding sheet key")
    for event in events:
        cg["CGEventSetFlags"](event, 0)
        cg["CGEventPost"](0, event)


def snapshot(ax, panel, start, target):
    get = ax.value

    def info(node):
        # One cross-process read per row component keeps large column views
        # from consuming the interval before the next sample.
        bulk = ax.f.get("AXUIElementCopyMultipleAttributeValues")
        if bulk:
            status, values = bulk(node, list(FIELDS), 0, None)
            if status == 0 and values is not None:
                return {k: str(v) for k, v in zip(FIELDS, values)
                        if isinstance(v, (str, int, float)) or hasattr(v, "absoluteString")}
        return {k: str(v) for k in FIELDS if (v := get(node, k)) is not None}

    def entry(node):
        # Rows often put the URL and filename on a nested AXTextField.
        return [info(e) for e, _ in ax.walk(node, 4)]

    result = dict(target=target, elapsed=round(time.monotonic() - start, 3), panel=info(panel),
                  view=[], where=[], ok=[], browsers=[], listings=[])

    def visit(node, path, depth):
        role = get(node, "AXRole")
        ident = get(node, "AXIdentifier")
        path += "/" + str(role) + ("{" + ident + "}" if ident else "")
        if ident == "where popup":
            titles = [get(e, "AXTitle") for e, _ in ax.walk(node, 4) if get(e, "AXRole") == "AXMenuItem"]
            result["where"].append(dict(control=info(node), menuTitles=titles or None))
            return
        if ident == "OKButton":
            result["ok"].append(info(node))
        if ident == "View Options" or role in ("AXRadioButton", "AXMenuButton"):
            result["view"].append(info(node))
        if role == "AXBrowser":
            columns = list(get(node, "AXColumns") or ax.children(node))
            selected = list(get(node, "AXSelectedColumns") or get(node, "AXSelectedChildren") or [])
            result["browsers"].append(dict(path=path, control=info(node), columns=len(columns),
                selectedColumn=str(get(node, "AXSelectedColumn")),
                selectedIndices=[i for i, col in enumerate(columns) if col in selected or get(col, "AXSelected")],
                selected=[str(e) if isinstance(e, (int, str)) else info(e) for e in selected[:20]]))
        if role in LISTS:
            rows = get(node, "AXRows")
            children = ax.children(node)
            entries = list(rows) if rows is not None else children
            selected = list(get(node, "AXSelectedChildren") or get(node, "AXSelectedRows") or [])
            result["listings"].append(dict(path=path, control=info(node), childCount=len(children),
                count=len(entries), selected=[entry(e) for e in selected[:20]],
                entries=[entry(e) for e in entries[:20]]))
            return
        if depth and role not in ("AXMenu", "AXMenuBar"):
            for i, child in enumerate(ax.children(node)):
                visit(child, path + f"[{i}]", depth - 1)

    visit(panel, "", 14)
    result["finished"] = round(time.monotonic() - start, 3)
    print(json.dumps(result, ensure_ascii=False, default=str), flush=True)


def run(project):
    ax = AX()
    import objc
    from Foundation import NSBundle
    objc.loadBundleFunctions(NSBundle.bundleWithPath_(HISERVICES), ax.f,
                             [("AXUIElementCopyMultipleAttributeValues", b"i@@Io^@")])
    get = ax.value
    pid = wait(logic_pid, "fresh Logic", 45)
    app = ax.f["AXUIElementCreateApplication"](pid)

    def windows():
        result = get(app, "AXWindows")
        if result is None:
            raise RuntimeError("Cannot read Logic windows")
        return list(result)

    def ours(w):
        return Path(unquote(urlparse(str(get(w, "AXDocument") or "")).path)).resolve() == project

    def arrange():
        candidates = [w for w in get(app, "AXWindows") or [] if ours(w) and control_bar_boxes(ax, w)]
        return only(candidates, "fixture window") if candidates else None

    window = wait(arrange, "fixture Arrange", 75)

    def control(root, role, ident):
        nodes = ax.children(root)
        nodes += [e for n in list(nodes) if get(n, "AXRole") == "AXSplitGroup" for e in ax.children(n)]
        found = [n for n in nodes if get(n, "AXRole") == role and get(n, "AXIdentifier") == ident]
        return only(found, ident) if found else None

    def sheet(panel):
        sheets = [e for e in ax.children(panel) if get(e, "AXRole") == "AXSheet"]
        return only(sheets, "Go sheet") if sheets else None

    def field(go):
        fields = [e for e, _ in ax.walk(go, 8) if get(e, "AXIdentifier") == "PathTextField"]
        return only(fields, "path field") if fields else None

    def owned(panel):
        return (get(app, "AXFrontmost") and window in windows() and ours(window) and panel in windows()
                and get(panel, "AXIdentifier") == "save-panel" and get(app, "AXMainWindow") in (panel, window))

    def open_panel():
        ax.perform(window, "AXRaise")
        wait(lambda: get(app, "AXMainWindow") == window and get(app, "AXFrontmost"), "fixture front")
        old = windows()
        if any(get(w, "AXModal") or get(w, "AXIdentifier") == "save-panel" for w in old):
            raise RuntimeError("Existing panel")
        menu = get(app, "AXMenuBar")
        for key in ("fileMenuBar", "exportMenuItem", "allMIDITracksAsMIDIFileMenuItem"):
            item = only([n for n in ax.children(menu) if matches(get(n, "AXTitle"), key)], key)
            if key != "allMIDITracksAsMIDIFileMenuItem":
                menu = only([n for n in ax.children(item) if get(n, "AXRole") == "AXMenu"], key + " menu")
        if not (get(item, "AXEnabled") and ours(window) and get(app, "AXMainWindow") == window
                and get(app, "AXFrontmost") and windows() == old):
            raise RuntimeError("Export menu no longer owned or enabled")
        print("Export AXPress", ax.perform(item, "AXPress"), flush=True)

        def new_panel():
            new = [w for w in windows() if w not in old]
            return only(new, "new window") if new and get(new[0], "AXIdentifier") == "save-panel" else None
        return wait(new_panel, "MIDI save panel")

    def measure(folder):
        panel = open_panel()
        go = None
        try:
            name = wait(lambda: control(panel, "AXTextField", "saveAsNameTextField"), "name")
            if not owned(panel) or get(app, "AXFocusedWindow") != panel or sheet(panel) is not None:
                raise RuntimeError("Save panel not ready")
            print("slash", ax.set(name, "AXSelectedText", "/"))
            go = wait(lambda: control(panel, "AXSheet", "GoToWindow"), "GoToWindow")
            path = wait(lambda: field(go), "PathTextField")
            wanted = str(folder) + "/"
            if not owned(panel) or sheet(panel) != go:
                raise RuntimeError("Go sheet changed")
            ax.set(path, "AXFocused", True)
            ax.set(path, "AXValue", wanted)

            def ready():
                return (owned(panel) and sheet(panel) == go and field(go) == path
                        and get(app, "AXFocusedWindow") in (panel, go)
                        and get(app, "AXFocusedUIElement") == path
                        and get(path, "AXValue") == wanted)
            wait(ready, "owned path and focus")
            sheet_key(36, ready)
            start = time.monotonic()
            wait(lambda: sheet(panel) is None, "Go sheet to close")
            print("sheet closed after", round(time.monotonic() - start, 3))
            for target in (0.5, 2, 5, 10):
                time.sleep(max(0, start + target - time.monotonic()))
                if not owned(panel) or sheet(panel) is not None:
                    raise RuntimeError("Panel changed")
                snapshot(ax, panel, start, target)
        finally:
            if owned(panel) and go is not None and sheet(panel) == go:
                def go_focused():
                    return (owned(panel) and sheet(panel) == go
                            and get(app, "AXFocusedWindow") in (panel, go)
                            and field(go) is not None and get(app, "AXFocusedUIElement") == field(go))
                if go_focused():
                    sheet_key(53, go_focused)
                else:
                    close = only([e for e, _ in ax.walk(go, 6)
                                  if get(e, "AXIdentifier") == "CloseButton"], "Go close")
                    ax.perform(close, "AXPress")
                wait(lambda: sheet(panel) is None, "Go cancel")
            if not owned(panel) or sheet(panel) is not None:
                raise RuntimeError("Cannot confirm panel for Cancel")
            cancel = control(panel, "AXButton", "CancelButton")
            if cancel is None or not get(cancel, "AXEnabled"):
                raise RuntimeError("No Cancel")
            print("Cancel AXPress", ax.perform(cancel, "AXPress"))
            wait(lambda: panel not in windows(), "panel dismissal")

    from Foundation import NSTemporaryDirectory
    for attempt in (1, 2):
        suffix = "".join(secrets.choice(string.ascii_letters + string.digits) for _ in range(6))
        folder = Path(NSTemporaryDirectory()).resolve() / f"LogicProMCPExport-{os.getuid()}-{suffix}"
        folder.mkdir(mode=0o700)
        marker = folder / str(uuid.uuid4()).upper()
        marker.mkdir()
        try:
            print("PASS", attempt, "marker", marker, flush=True)
            measure(folder)
        finally:
            marker.rmdir()
            folder.rmdir()


def main():
    if logic_pid():
        raise RuntimeError("Quit Logic first. This probe never quits an existing session.")
    folder = Path(tempfile.mkdtemp(prefix="midi-panel-", dir=ROOT / "astra")).resolve()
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
            if actualPath is not {path} and actualPath is not ({path} & "/") then error "Wrong front project"
            close front document saving no
        end tell'''
        subprocess.run(["osascript", "-e", script], check=True, timeout=30)
        shutil.rmtree(folder)


if __name__ == "__main__":
    main()
