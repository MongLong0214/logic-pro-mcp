"""Stem export (File > Export > All Tracks as Audio Files) on a fixture copy.

Default (the whole run): two populated tracks whose sound ends at the same place, one of them beginning later
(Logic trims the silence at the end of each file); for each file browser view (--views list,columns)
get_regions, export_plan, get_regions, export_run into an empty folder. Passes with two audio files that both
hold sound, are of equal length and of the expected length, begin at the project start (the later track's
sound begins later in its file), with nothing left open and the project unchanged; the answer is State B, the
designed one for stems. The browser is put back to list view at the end.
--phase repeat: the server's export five times in a row in list view; how each one ends.
--phase press: opens the panel, says which process owns each part of it, presses New Folder and prints
the AXError, how long the press took and when the sheet appeared, then Cancel on the sheet and the panel.
--phase fast: the same press right after the panel came, as the server makes it, then one export_run.
--phase create: for each view, New Folder and Create by hand, then what the browser selects (roles, URLs).
--phase where: list view, before and after New Folder and Create, every attribute that could name the folder shown.
--phase rows: list view, from the moment the panel came: its rows, their folder and the pop-up, every 0.1 s.
--tidy <folder>[,<folder>]: lists and removes LPM-<uuid> folders an earlier red run left in Logic's folder.
"""
import subprocess, sys, time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
PHASE = "all"
if "--phase" in sys.argv:
    at = sys.argv.index("--phase"); PHASE = sys.argv[at + 1]; del sys.argv[at:at + 2]
VIEWS = ["list", "columns"]
if "--views" in sys.argv:
    at = sys.argv.index("--views"); VIEWS = sys.argv[at + 1].split(","); del sys.argv[at:at + 2]
TIDY = []
if "--tidy" in sys.argv:
    at = sys.argv.index("--tidy"); TIDY = sys.argv[at + 1].split(","); del sys.argv[at:at + 2]
from probe_299 import independent, run, require  # noqa: E402

MENU = ["fileMenuBar", "exportMenuItem", "allTracksAsAudioFilesMenuItem"]


def ax_pid(it):
    import objc
    from Foundation import NSBundle
    if "AXUIElementGetPid" not in it.ax.f:
        objc.loadBundleFunctions(NSBundle.bundleWithPath_(it.L.HISERVICES), it.ax.f, [("AXUIElementGetPid", b"i@o^i")])
    return lambda e: it.ax.f["AXUIElementGetPid"](e, None)[1]


def process_name(pid):
    return subprocess.run(["ps", "-o", "comm=", "-p", str(pid)], capture_output=True, text=True).stdout.strip().split("/")[-1]


def windows(it):
    """Logic's windows without its help tags: a tag can come and go under the pointer at any time, and one that is
    going answers no role."""
    return [w for w in it.get(it.app(), "AXWindows") or []
            if it.get(w, "AXRole") == "AXWindow" and it.get(w, "AXSubrole") != "AXHelpTag"]


def refresh_file_menu(it):
    """After an export Logic can show File's items off until the menu was open once; it is closed again before the
    press, as the server does: a panel opened out of an open menu takes neither its folder nor Cancel."""
    bar = it.get(it.app(), "AXMenuBar")
    file = next(k for k in it.ax.children(bar) if it.L.matches(it.get(k, "AXTitle"), "fileMenuBar"))
    it.ax.perform(file, "AXPress"); time.sleep(.5)
    for menu in [k for k in it.ax.children(file) if it.get(k, "AXRole") == "AXMenu"]:
        it.ax.perform(menu, "AXCancel")
    end = time.time() + 3
    while time.time() < end and it.get(file, "AXSelected"): time.sleep(.1)
    time.sleep(.3)


def open_panel(it):
    refresh_file_menu(it)
    before = windows(it); it.press_menu(MENU); new = []
    end = time.time() + 15
    while time.time() < end and not new:
        time.sleep(.2); new = [w for w in windows(it) if w not in before]
    require(len(new) == 1, ("panel", len(new)))
    return new[0]


def sheets(it, window):
    return [k for k in it.ax.children(window) if it.get(k, "AXRole") == "AXSheet"]


def describe(it, e):
    return f"{it.get(e, 'AXRole')}|{it.get(e, 'AXSubrole') or '-'}|id={it.get(e, 'AXIdentifier') or '-'}|title={it.get(e, 'AXTitle') or '-'}|desc={it.get(e, 'AXDescription') or '-'}"


def press_phase(it, check):
    owner = ax_pid(it); logic = it.L.logic_pid()
    panel = open_panel(it)
    try:
        time.sleep(1.5)
        print("WINDOW", describe(it, panel), "pid", process_name(owner(panel)), flush=True)
        for child in it.ax.children(panel):
            print(" d1", describe(it, child), process_name(owner(child)), flush=True)
            for grand in it.ax.children(child):
                print("  d2", describe(it, grand), process_name(owner(grand)), flush=True)
        foreign = []
        def walk(e, depth, path):
            for k in it.ax.children(e):
                here = path + [f"{it.get(k, 'AXRole')}:{it.get(k, 'AXIdentifier') or '-'}"]
                if owner(k) != logic:
                    foreign.append((depth, " > ".join(here), describe(it, k), process_name(owner(k)), len(it.ax.children(k))))
                if depth < 8: walk(k, depth + 1, here)
        walk(panel, 1, [])
        for row in foreign: print("FOREIGN depth", row[0], "path", row[1], "|", row[2], "|", row[3], "| children", row[4], flush=True)
        check("census", True, "")
        buttons = [g for c in it.ax.children(panel) for g in it.ax.children(c) if it.get(g, "AXIdentifier") == "NewFolderButton"]
        require(len(buttons) == 1, ("NewFolderButton", len(buttons)))
        for trial in (1, 2):
            require(not sheets(it, panel), "sheet before press")
            t0 = time.monotonic(); status = it.ax.perform(buttons[0], "AXPress"); t1 = time.monotonic()
            seen = None
            while time.monotonic() - t0 < 6:
                if sheets(it, panel): seen = time.monotonic(); break
                time.sleep(.02)
            print(f"PRESS NewFolder trial {trial} AXError {status} returned after {t1 - t0:.3f}s sheet "
                  f"{'after %.3fs' % (seen - t0) if seen else 'never (6s)'}", flush=True)
            require(seen, "no sheet")
            sheet = sheets(it, panel)[0]
            print(" sheet", describe(it, sheet), "pid", process_name(owner(sheet)),
                  "buttons", [it.get(e, "AXTitle") for e, _ in it.ax.walk(sheet, 4) if it.get(e, "AXRole") == "AXButton"], flush=True)
            cancel = it.get(sheet, "AXCancelButton")
            require(cancel is not None, "sheet has no cancel button")
            t0 = time.monotonic(); status = it.ax.perform(cancel, "AXPress"); t1 = time.monotonic()
            gone = None
            while time.monotonic() - t0 < 6:
                if not sheets(it, panel): gone = time.monotonic(); break
                time.sleep(.02)
            print(f"PRESS sheet Cancel trial {trial} AXError {status} returned after {t1 - t0:.3f}s sheet gone "
                  f"{'after %.3fs' % (gone - t0) if gone else 'never (6s)'}", flush=True)
            require(gone, "sheet stayed")
        check("press", True, "")
    finally:
        for s in sheets(it, panel):
            c = it.get(s, "AXCancelButton")
            if c is not None: it.ax.perform(c, "AXPress"); time.sleep(1)
        b = next((g for c in it.ax.children(panel) for g in it.ax.children(c) if it.get(g, "AXIdentifier") == "CancelButton"), None)
        if b is not None and not sheets(it, panel):
            t0 = time.monotonic(); status = it.ax.perform(b, "AXPress"); t1 = time.monotonic()
            end = time.time() + 8
            while time.time() < end and panel in windows(it): time.sleep(.05)
            print(f"PRESS panel Cancel AXError {status} returned after {t1 - t0:.3f}s closed {panel not in windows(it)}", flush=True)
    check("closed", panel not in windows(it), "panel left open")


def children_status(it, e):
    status, kids = it.ax.f["AXUIElementCopyAttributeValue"](e, "AXChildren", None)
    return status, list(kids or [])


def fast_phase(it, check):
    """The press as the server makes it: right after the panel came. Then export_run itself."""
    import json
    owner = ax_pid(it)
    for cycle, delay in enumerate((0, 0, .3, .8)):
        before = windows(it); it.press_menu(MENU); t_menu = time.monotonic(); panel = None
        while time.monotonic() - t_menu < 15 and panel is None:
            panel = next((w for w in windows(it) if w not in before and it.get(w, "AXIdentifier") == "open-panel"), None)
            if panel is None: time.sleep(.05)
        require(panel is not None, "no panel")
        t_panel = time.monotonic()
        try:
            time.sleep(delay)
            button = None
            while button is None and time.monotonic() - t_panel < 5:
                button = next((g for c in it.ax.children(panel) for g in it.ax.children(c) if it.get(g, "AXIdentifier") == "NewFolderButton"), None)
            require(button is not None, "no NewFolderButton")
            t0 = time.monotonic(); status = it.ax.perform(button, "AXPress"); t1 = time.monotonic()
            polls, seen = [], None
            while time.monotonic() - t0 < 4:
                s, kids = children_status(it, panel)
                roles = [it.ax.f["AXUIElementCopyAttributeValue"](k, "AXRole", None) for k in kids]
                row = (round(time.monotonic() - t0, 2), s, [(r[0], r[1]) for r in roles])
                if not polls or polls[-1][1:] != row[1:]: polls.append(row)
                if seen is None and any(r[1] == "AXSheet" for r in roles): seen = time.monotonic()
                time.sleep(.05)
            print(f"FAST cycle {cycle} menu->panel {t_panel - t_menu:.2f}s wait {delay}s press AXError {status} in {t1 - t0:.3f}s "
                  f"sheet {'after %.3fs' % (seen - t0) if seen else 'never (4s)'} polls {polls}", flush=True)
        finally:
            for s in sheets(it, panel):
                c = it.get(s, "AXCancelButton")
                if c is not None: it.ax.perform(c, "AXPress")
                end = time.time() + 4
                while time.time() < end and sheets(it, panel): time.sleep(.05)
            b = next((g for c in it.ax.children(panel) for g in it.ax.children(c) if it.get(g, "AXIdentifier") == "CancelButton"), None)
            if b is not None: it.ax.perform(b, "AXPress")
            end = time.time() + 8
            while time.time() < end and panel in windows(it): time.sleep(.05)
            require(panel not in windows(it), "panel left open")
            time.sleep(1)
    check("fast", True, "")
    reply, _ = it.call("tracks.record_sequence", {"bar": 1, "notes": "60,0,400;64,500,400;67,1000,400"})
    print("region", reply.get("state"), reply.get("created_track"), flush=True)
    it.osa("save front document"); time.sleep(1)
    out = it.copy.parent / "stems-fast"; out.mkdir()
    p = dict(projects=[str(it.copy)], artifacts=["stem"], collision_policy="fail_if_exists", output_root=str(out))
    plan, _ = it.call("project.export_plan", p); require(plan.get("status") == "planned", plan)
    before = windows(it); t = time.monotonic(); done, _ = it.call("project.export_run", dict(p, confirmed=True))
    print("SERVER export_run", round(time.monotonic() - t, 2), "s", json.dumps(done, ensure_ascii=False)[:700], flush=True)
    left = [w for w in windows(it) if w not in before]
    for panel in left:
        for s in sheets(it, panel):
            print(" left sheet pid", process_name(owner(s)), [it.get(e, "AXTitle") for e, _ in it.ax.walk(s, 4) if it.get(e, "AXRole") == "AXButton"], flush=True)
            c = it.get(s, "AXCancelButton")
            if c is not None: it.ax.perform(c, "AXPress")
            end = time.time() + 4
            while time.time() < end and sheets(it, panel): time.sleep(.05)
        b = next((g for c in it.ax.children(panel) for g in it.ax.children(c) if it.get(g, "AXIdentifier") == "CancelButton"), None)
        if b is not None: it.ax.perform(b, "AXPress")
        end = time.time() + 8
        while time.time() < end and panel in windows(it): time.sleep(.05)
    check("server", not [w for w in windows(it) if w not in before], "left open")


def token_folder_listing(folder):
    """Entries of a folder this run's export made, with size and age; None when it cannot be read."""
    import os
    try:
        return sorted((e.name, e.stat().st_size, round(time.time() - e.stat().st_mtime, 1)) for e in os.scandir(folder))
    except OSError as error:
        return str(error)


def token_folders(answer):
    import json, re
    return sorted(set(re.findall(r"(/Users/[^,\"]*?/LPM-[0-9A-F]{8}-[0-9A-F]{4}-[0-9A-F]{4}-[0-9A-F]{4}-[0-9A-F]{12})/",
                                 json.dumps(answer, ensure_ascii=False))))


def describe_window(it, w):
    texts = [str(it.get(e, "AXValue"))[:60] for e, _ in it.ax.walk(w, 5) if it.get(e, "AXRole") == "AXStaticText"][:6]
    buttons = [(it.get(e, "AXTitle"), it.get(e, "AXIdentifier")) for e, _ in it.ax.walk(w, 5) if it.get(e, "AXRole") == "AXButton"][:6]
    bars = [it.get(e, "AXValue") for e, _ in it.ax.walk(w, 5) if it.get(e, "AXRole") == "AXProgressIndicator"][:2]
    return dict(title=it.get(w, "AXTitle"), subrole=it.get(w, "AXSubrole"), id=it.get(w, "AXIdentifier"), modal=it.get(w, "AXModal"),
                texts=texts, buttons=buttons, progress=bars, sheets=len(sheets(it, w)))


def tidy(folders):
    """Removes only LPM-<uuid> folders in ~/Music/Logic, and only regular files in them."""
    import os, re
    for folder in folders:
        path = Path(folder)
        require(path.parent == Path.home() / "Music/Logic" and re.fullmatch(r"LPM-[0-9A-F]{8}(-[0-9A-F]{4}){3}-[0-9A-F]{12}", path.name), folder)
        print("TIDY", folder, token_folder_listing(folder), flush=True)
        if path.is_dir():
            for entry in os.scandir(path):
                if entry.is_file(follow_symlinks=False): os.unlink(entry.path)
            os.rmdir(path)
        print("TIDY removed", folder, not path.exists(), flush=True)


def dump(it, e, depth, indent="    "):
    keys = ("AXRole", "AXSubrole", "AXIdentifier", "AXURL", "AXValue", "AXTitle", "AXDescription", "AXFilename")
    row = {k[2:]: str(v)[:90] for k in keys for v in [it.get(e, k)] if v not in (None, "")}
    print(indent, row, flush=True)
    if depth:
        for k in it.ax.children(e): dump(it, k, depth - 1, indent + "  ")


def lists_of(it, e, depth=6):
    """As the server looks for them: every list or outline, without entering lists, outlines and tables."""
    for k in (it.ax.children(e) if depth else []):
        role = it.get(k, "AXRole")
        if role in ("AXList", "AXOutline"): yield k
        if role not in ("AXList", "AXOutline", "AXTable"): yield from lists_of(it, k, depth - 1)


def create_phase(it, check):
    import uuid
    tidy(TIDY)
    made = []
    try:
        for view in VIEWS:
            with independent(it, f"{view}-create"):
                require(set_view(it, view), f"no {view} view")
                panel = open_panel(it); time.sleep(2)
                try:
                    split = next(c for c in it.ax.children(panel) if it.get(c, "AXRole") == "AXSplitGroup")
                    where = next((g for g in it.ax.children(split) if it.get(g, "AXIdentifier") == "where popup"), None)
                    button = next(g for g in it.ax.children(split) if it.get(g, "AXIdentifier") == "NewFolderButton")
                    print(view, "where", it.get(where, "AXValue"), flush=True)
                    it.ax.perform(button, "AXPress")
                    end = time.time() + 4
                    while time.time() < end and not sheets(it, panel): time.sleep(.05)
                    sheet, = sheets(it, panel)
                    field, = [e for e, _ in it.ax.walk(sheet, 4) if it.get(e, "AXRole") == "AXTextField"]
                    token = "LPM-" + str(uuid.uuid4()).upper()
                    it.ax.set(field, "AXValue", token); time.sleep(.3)
                    require(it.get(field, "AXValue") == token, "name not taken")
                    default = it.get(sheet, "AXDefaultButton")
                    t0 = time.monotonic(); status = it.ax.perform(default, "AXPress"); t1 = time.monotonic()
                    gone = None
                    while time.monotonic() - t0 < 5:
                        if gone is None and not sheets(it, panel): gone = time.monotonic() - t0
                        time.sleep(.1)
                    print(f"{view} CREATE AXError {status} in {t1 - t0:.3f}s sheet gone {gone}", "where", it.get(where, "AXValue"), flush=True)
                    for found in lists_of(it, split):
                        chosen = it.get(found, "AXSelectedChildren") or []
                        rows = it.get(found, "AXSelectedRows") or []
                        print(view, "LIST", it.get(found, "AXRole"), it.get(found, "AXIdentifier"), "selected children", len(chosen), "rows", len(rows), flush=True)
                        for e in list(chosen)[:2] + list(rows)[:2]:
                            dump(it, e, 3)
                            for k, _ in it.ax.walk(e, 3):
                                url = it.get(k, "AXURL")
                                path = str(url.path()) if url is not None and hasattr(url, "path") else None
                                if path and Path(path).name == token and path not in made: made.append(path)
                    check(f"{view}-create", bool(made) and Path(made[-1]).name == token, ("no URL of the new folder", token))
                finally:
                    close_panel(it, panel)
    finally:
        for path in made:
            try:
                import os; os.rmdir(path); print("removed", path, flush=True)
            except OSError as error:
                print("not removed", path, error, flush=True)
        set_view(it, "list")


def attributes(it, e):
    import objc
    from Foundation import NSBundle
    if "AXUIElementCopyAttributeNames" not in it.ax.f:
        objc.loadBundleFunctions(NSBundle.bundleWithPath_(it.L.HISERVICES), it.ax.f, [("AXUIElementCopyAttributeNames", b"i@o^@")])
    status, names = it.ax.f["AXUIElementCopyAttributeNames"](e, None)
    skip = {"AXChildren", "AXChildrenInNavigationOrder", "AXParent", "AXTopLevelUIElement", "AXWindow", "AXVisibleChildren", "AXRows",
            "AXVisibleRows", "AXColumns", "AXVisibleColumns", "AXContents", "AXFrame", "AXPosition", "AXSize", "AXActivationPoint"}
    out = {}
    for name in list(names or []):
        if name in skip: continue
        value = it.get(e, name)
        if value is None or value == "": continue
        out[name[2:]] = str(value)[:100]
    return out


def where_phase(it, check):
    import os, uuid
    made = None
    try:
        require(set_view(it, "list"), "no list view")
        panel = open_panel(it); time.sleep(2)
        try:
            split = next(c for c in it.ax.children(panel) if it.get(c, "AXRole") == "AXSplitGroup")
            def show(moment):
                print("WHERE", moment, "window", attributes(it, panel), flush=True)
                for g in it.ax.children(split):
                    if it.get(g, "AXIdentifier") in ("where popup", "Search"):
                        print("WHERE", moment, it.get(g, "AXIdentifier"), attributes(it, g), flush=True)
                        for k, d in it.ax.walk(g, 2):
                            if d: print("WHERE", moment, "  child", d, attributes(it, k), flush=True)
                for k, d in it.ax.walk(split, 4):
                    if it.get(k, "AXRole") in ("AXOutline", "AXScrollArea", "AXSplitGroup", "AXGroup", "AXBrowser") and d:
                        print("WHERE", moment, "depth", d, attributes(it, k), flush=True)
                outline = next((k for k, _ in it.ax.walk(split, 5) if it.get(k, "AXIdentifier") == "ListView"), None)
                for row in (it.ax.children(outline) if outline is not None else [])[:3]:
                    for k, d in it.ax.walk(row, 3):
                        a = attributes(it, k)
                        if any(x in a for x in ("URL", "Filename", "Document")): print("WHERE", moment, "row part", d, a, flush=True)
            show("before")
            button = next(g for g in it.ax.children(split) if it.get(g, "AXIdentifier") == "NewFolderButton")
            it.ax.perform(button, "AXPress")
            end = time.time() + 4
            while time.time() < end and not sheets(it, panel): time.sleep(.05)
            sheet, = sheets(it, panel)
            field, = [e for e, _ in it.ax.walk(sheet, 4) if it.get(e, "AXRole") == "AXTextField"]
            token = "LPM-" + str(uuid.uuid4()).upper()
            it.ax.set(field, "AXValue", token); time.sleep(.3)
            it.ax.perform(it.get(sheet, "AXDefaultButton"), "AXPress")
            end = time.time() + 5
            while time.time() < end and sheets(it, panel): time.sleep(.05)
            time.sleep(1)
            show("after")
            guess = Path.home() / "Music/Logic" / token
            made = guess if guess.is_dir() else None
            print("WHERE made", token, "in ~/Music/Logic:", made is not None, flush=True)
            check("where", True, "")
        finally:
            close_panel(it, panel)
    finally:
        if made is not None:
            os.rmdir(made); print("removed", made, flush=True)


def rows_phase(it, check):
    require(set_view(it, "list"), "no list view")
    for attempt in (1, 2):
        panel = open_panel(it); t0 = time.monotonic(); seen = []
        try:
            split = next(c for c in it.ax.children(panel) if it.get(c, "AXRole") == "AXSplitGroup")
            where = next(g for g in it.ax.children(split) if it.get(g, "AXIdentifier") == "where popup")
            while time.monotonic() - t0 < 3:
                outline = next((k for k, _ in it.ax.walk(split, 4) if it.get(k, "AXIdentifier") == "ListView"), None)
                rows = [r for r in (it.ax.children(outline) if outline is not None else []) if it.get(r, "AXRole") == "AXRow"]
                parents = set()
                for r in rows[:5]:
                    for k, _ in it.ax.walk(r, 2):
                        url = it.get(k, "AXURL")
                        if url is not None: parents.add(str(Path(str(url.filePathURL().path())).parent))
                levels = sorted({it.get(r, "AXDisclosureLevel") for r in rows[:5]}, key=str)
                row = (it.get(where, "AXValue"), outline is not None, len(rows), sorted(parents), levels)
                if not seen or seen[-1][1:] != row: seen.append((round(time.monotonic() - t0, 2),) + row)
                time.sleep(.1)
            print("ROWS attempt", attempt, seen, flush=True)
            # The server's reading step by step: rows of level 0, the first 20, the URLs of their text fields.
            outline = next(k for k, _ in it.ax.walk(split, 4) if it.get(k, "AXIdentifier") == "ListView")
            kids = it.ax.children(outline)
            from collections import Counter
            roles = Counter(it.get(k, "AXRole") for k in kids)
            rows = [k for k in kids if it.get(k, "AXRole") == "AXRow"]
            levels = Counter(repr(it.get(r, "AXDisclosureLevel")) for r in rows)
            top = [r for r in rows if it.get(r, "AXDisclosureLevel") in (0, None)]
            found = []
            for r in top[:20]:
                parts = [r] + [k for k, d in it.ax.walk(r, 2) if d]
                urls = [it.get(k, "AXURL") for k in parts if it.get(k, "AXRole") == "AXTextField"]
                found.append((it.get(r, "AXDisclosureLevel"), [str(u.filePathURL().path()) if u is not None and u.filePathURL() is not None else repr(u) for u in urls]))
            print("SERVER-STEPS roles", dict(roles), "levels", dict(levels), "top", len(top), "first", found[:6],
                  "parents", sorted({str(Path(p).parent) for _, ps in found for p in ps}), flush=True)
        finally:
            close_panel(it, panel)
    check("rows", True, "")


def repeat_phase(it, check):
    """Five exports in a row, as a user would call them, in list view. Each ends as it ends; a red one is counted."""
    import json
    tidy(TIDY)
    regions, span, onset, digest = prepare(it)
    ends = []
    try:
        require(set_view(it, "list"), "no list view")
        for n in range(1, 6):
            out = it.copy.parent / f"stems-repeat-{n}"; out.mkdir()
            p = dict(projects=[str(it.copy)], artifacts=["stem"], collision_policy="fail_if_exists", output_root=str(out))
            # A stem plan wants the project read within 10 s; right after an export the poller had not (run 2, 01-01).
            it.call("system.refresh_cache")
            regions()
            plan, _ = it.call("project.export_plan", p)
            require(plan.get("status") == "planned", plan)
            regions()
            opened = windows(it)
            t = time.monotonic(); done, _ = it.call("project.export_run", dict(p, confirmed=True)); seconds = round(time.monotonic() - t, 1)
            artifacts = [a for project in done.get("projects", []) for a in project.get("artifacts", [])]
            stage = sorted({(a.get("error") or a.get("reason") or "").split(":")[0] for a in artifacts})
            files = sorted(str(f.relative_to(out)) for f in out.rglob("*") if f.is_file() and not f.name.startswith("."))
            left = [describe_window(it, w) for w in windows(it) if w not in opened]
            ends.append(dict(n=n, seconds=seconds, states=[a.get("state") for a in artifacts], stage=stage, files=files, left=left))
            print("REPEAT", json.dumps(ends[-1], ensure_ascii=False), flush=True)
            for w in [w for w in windows(it) if w not in opened and it.get(w, "AXIdentifier") == "open-panel"]:
                for k in sheets(it, w):
                    c = it.get(k, "AXCancelButton")
                    if c is not None: it.ax.perform(c, "AXPress")
                    end = time.time() + 4
                    while time.time() < end and sheets(it, w): time.sleep(.1)
                close_panel(it, w)
        unavailable = sum("new_folder_unavailable" in e["stage"] for e in ends)
        print("REPEAT new_folder_unavailable", unavailable, "of", len(ends), flush=True)
        check("repeat", all(e["states"] == ["B", "B"] and len(e["files"]) == 2 and not e["left"] for e in ends), ends)
    finally:
        set_view(it, "list")


IDENTIFIERS = {"list": "ListView", "columns": "ColumnView"}
# View Options > "View Items as": Icons, List, Columns, the same places in every language.
MENU_PLACE = {"list": 4, "columns": 5}
AUDIO = (".aif", ".aiff", ".wav", ".caf")


def descendants(it, e, depth):
    for k in (it.ax.children(e) if depth else []):
        yield k
        yield from descendants(it, k, depth - 1)


def close_panel(it, panel):
    b = next((g for c in it.ax.children(panel) for g in it.ax.children(c) if it.get(g, "AXIdentifier") == "CancelButton"), None)
    if b is not None and not sheets(it, panel):
        it.ax.perform(b, "AXPress")
    end = time.time() + 8
    while time.time() < end and panel in windows(it): time.sleep(.1)
    require(panel not in windows(it), "the probe's own panel stayed open")


def set_view(it, view):
    """Opens the stem panel by hand, shows its browser as a list or in columns, and cancels it."""
    panel = open_panel(it); time.sleep(1.5)
    try:
        ids = lambda: {it.get(e, "AXIdentifier") for e in descendants(it, panel, 7)}
        if IDENTIFIERS[view] not in ids():
            button = next(e for e in descendants(it, panel, 2) if it.get(e, "AXIdentifier") == "View Options")
            it.ax.perform(button, "AXPress"); time.sleep(.8)
            items = [e for e in descendants(it, button, 3) if it.get(e, "AXRole") == "AXMenuItem"]
            it.ax.perform(items[MENU_PLACE[view]], "AXPress"); time.sleep(1.5)
        where = next((e for e in descendants(it, panel, 2) if it.get(e, "AXIdentifier") == "where popup"), None)
        urls = [it.get(k, "AXURL") for k in descendants(it, panel, 8) if it.get(k, "AXRole") == "AXTextField"][:40]
        parents = sorted({str(Path(str(u.filePathURL().path())).parent) for u in urls if u is not None and u.filePathURL() is not None})
        print("PANEL", view, "where", it.get(where, "AXValue") if where is not None else None, "parents of shown files", parents, flush=True)
        return IDENTIFIERS[view] in ids()
    finally:
        close_panel(it, panel)


def sound(path, scratch):
    """Length, peak and format of an audio file, read after AudioToolbox converted it to 16-bit PCM WAVE. The
    chunks are read here: afconvert writes WAVE_FORMAT_EXTENSIBLE, which Python's wave module refuses."""
    import array, struct
    scratch.mkdir(exist_ok=True)
    wav = scratch / (path.stem + ".wav")
    subprocess.run(["/usr/bin/afconvert", "-f", "WAVE", "-d", "LEI16", str(path), str(wav)], check=True, capture_output=True, timeout=60)
    data, at, rate, channels, pcm = wav.read_bytes(), 12, None, None, None
    require(data[:4] == b"RIFF" and data[8:12] == b"WAVE", ("not WAVE", path))
    while at + 8 <= len(data):
        kind, size = data[at:at + 4], struct.unpack("<I", data[at + 4:at + 8])[0]
        if kind == b"fmt ": channels, rate = struct.unpack("<HI", data[at + 10:at + 16])
        if kind == b"data": pcm = data[at + 8:at + 8 + size]
        at += 8 + size + (size & 1)
    require(rate and channels and pcm is not None, ("unreadable WAVE", path))
    samples = array.array("h", pcm[:len(pcm) // 2 * 2])
    peak = max(max(samples), -min(samples)) / 32768 if samples else 0
    first = next((i for i, x in enumerate(samples) if abs(x) > 33), None)   # above -60 dBFS
    return dict(name=path.name, seconds=round(len(samples) / channels / rate, 4), rate=rate, channels=channels, peak=round(peak, 4),
                onset=None if first is None else round(first // channels / rate, 4))


# Two new tracks, the same instrument: both end with the same note (pitch, start, length, velocity), and LATE has
# only that note, so its sound begins four seconds after EARLY's. The gap lets the tails of EARLY's first notes die
# away before that note: with the common note at 1 s, the file with 60 and 64 ended one block (32768 frames) later
# (3.4133 against 2.7307 s, 2027-01-01). The fixture's own region (track 3, notes unknown) goes with its track
# first: a take is not moved onto a track that has a region where it would land.
# LATE is taken at bar 3 with its note at the start: a take whose first note comes 4 s after its bar was read back
# as bars 1 to 2 (timing_mismatch, 2027-01-01).
BAR = 1
EARLY = "60,0,400,100;64,500,400,100;67,4000,400,100"
LATE_BAR, LATE = 3, "67,0,400,100"
LAST_OFF = 4.4   # seconds from the project start to the end of the common last note, at 120 BPM


def prepare(it):
    """Two populated tracks, EARLY and LATE, on new tracks after the fixture's populated track 3 was deleted. Returns
    the reading of the regions, the span from bar 1 to the end of the last region, the later onset and the digest."""
    import hashlib, plistlib
    names = it.read_tracks()
    gone, refused = it.call("tracks.delete", dict(index=3, expected_name=names[3]))
    require(not refused and len(it.read_tracks()) == len(names) - 1, ("delete track 3", gone))
    for bar, notes in ((BAR, EARLY), (LATE_BAR, LATE)):
        take, _ = it.call("tracks.record_sequence", {"bar": bar, "tempo": 120, "notes": notes})
        require(take.get("verified") is True, ("record_sequence", notes, take))
    it.osa("save front document"); time.sleep(1.5)
    meta = plistlib.loads((it.copy / "Alternatives/000/MetaData.plist").read_bytes())
    tempo, beats = float(meta["BeatsPerMinute"]), int(meta["SongSignatureNumerator"])
    require(int(meta["SongSignatureDenominator"]) == 4 and tempo == 120, meta)
    data = it.copy / "Alternatives/000/ProjectData"
    digest = lambda: hashlib.sha256(data.read_bytes()).hexdigest()

    def regions():
        answer, refused = it.call("project.get_regions", {})
        require(not refused and answer.get("complete") is True, answer)
        return sorted((r["trackIndex"], r["startBar"], r["endBar"], r["kind"]) for r in answer["regions"])

    populated = regions()
    require(len({r[0] for r in populated}) == 2, ("two populated tracks", populated, it.read_tracks()))
    # Logic trims each file after its sound: it ends after the last note-off, at most 4 s of tail later.
    span = (BAR - 1) * beats * 60 / tempo + LAST_OFF
    onset = (LATE_BAR - 1) * beats * 60 / tempo                     # LATE's note: at the start of its bar
    print("populated", populated, "tracks", it.read_tracks(), "last note-off", span, "later onset", onset, flush=True)
    return regions, span, onset, digest


def full_phase(it, check):
    import json
    tidy(TIDY)
    regions, span, onset, digest = prepare(it)
    try:
        for view in VIEWS:
            with independent(it, *[f"{view}-{w}" for w in ("view", "answer", "files", "closed", "unchanged", "starts", "equal")]):
                check(f"{view}-view", set_view(it, view), f"the browser does not show {view}")
                out = it.copy.parent / f"stems-{view}"; out.mkdir()
                p = dict(projects=[str(it.copy)], artifacts=["stem"], collision_policy="fail_if_exists", output_root=str(out))
                regions()
                plan, _ = it.call("project.export_plan", p)
                require(plan.get("status") == "planned", plan)
                before, tracks, saved, opened = regions(), it.read_tracks(), digest(), windows(it)
                t = time.monotonic(); done, _ = it.call("project.export_run", dict(p, confirmed=True)); seconds = time.monotonic() - t
                left = [w for w in windows(it) if w not in opened]
                names = [describe_window(it, w) for w in left]
                print(view, "LEFT after export_run", names, flush=True)
                # What Logic still does after the answer: its windows and the export's folder, until both stand still.
                folders = token_folders(done)
                timeline, still, t_end = [], 0, time.monotonic() + 150
                while time.monotonic() < t_end and still < 4:
                    row = ([describe_window(it, w) for w in windows(it) if w not in opened], {f: token_folder_listing(f) for f in folders})
                    still = still + 1 if timeline and timeline[-1][1:] == row else 0
                    if not timeline or timeline[-1][1:] != row: timeline.append((round(time.monotonic() - t, 1),) + row)
                    time.sleep(1)
                for entry in timeline: print(view, "AFTER", entry, flush=True)
                left = [w for w in windows(it) if w not in opened]
                for w in left:   # a red server leaves its panel: the probe closes it, sheet first, so that the next view runs
                    if it.get(w, "AXIdentifier") != "open-panel": continue
                    for k in sheets(it, w):
                        c = it.get(k, "AXCancelButton")
                        if c is not None: it.ax.perform(c, "AXPress")
                        end = time.time() + 4
                        while time.time() < end and sheets(it, w): time.sleep(.1)
                    close_panel(it, w)
                artifacts = [a for project in done.get("projects", []) for a in project.get("artifacts", [])]
                files = sorted(f for f in out.rglob("*") if f.is_file() and not f.name.startswith("."))
                heard = [sound(f, it.out / f"check-{view}") for f in files if f.suffix.lower() in AUDIO]
                print(view, "export_run", round(seconds, 1), "s", [str(f.relative_to(out)) for f in files], heard,
                      json.dumps(done, ensure_ascii=False)[:1200], flush=True)
                outputs = [o for a in artifacts[:1] for o in (a.get("observed_stem_outputs") or a.get("observedStemOutputs") or [])]
                check(f"{view}-answer", len(artifacts) == 2 and all(a.get("state") == "B" and not a.get("error") for a in artifacts)
                      and done.get("status") != "failed", json.dumps(done, ensure_ascii=False)[:600])
                lengths = [h["seconds"] for h in heard]
                check(f"{view}-files", len(files) == 2 and len(heard) == 2 and all(h["peak"] >= .01 for h in heard)
                      and all(span <= x <= span + 4 for x in lengths),
                      (heard, [str(f) for f in files], "expected", span, "to", span + 4, "outputs", outputs))
                check(f"{view}-closed", not names and len(windows(it)) == len(opened), ("left open at the answer", names))
                check(f"{view}-unchanged", regions() == before and it.read_tracks() == tracks and digest() == saved,
                      "the project changed")
                onsets = sorted(h["onset"] for h in heard if h["onset"] is not None)
                check(f"{view}-starts", len(onsets) == 2 and abs(onsets[1] - onset) <= .05 and onsets[0] < onset - .9,
                      ("onsets", onsets, "expected the later at", onset))
                check(f"{view}-equal", len(lengths) == 2 and max(lengths) - min(lengths) <= .02, ("lengths", lengths))
    finally:
        restored = set_view(it, "list")
    check("restored", restored, "the browser was not put back to list view")


if __name__ == "__main__":
    if PHASE == "press":
        raise SystemExit(run(["census", "press", "closed"], press_phase, timeout=300, surface=False))
    if PHASE == "fast":
        import os; os.environ["LOG_LEVEL"] = "debug"
        raise SystemExit(run(["fast", "server"], fast_phase, timeout=420, surface=False))
    if PHASE == "repeat":
        import os; os.environ["LOG_LEVEL"] = "debug"   # the server's presses with their times, for a red end
        raise SystemExit(run(["repeat"], repeat_phase, timeout=900, surface=False))
    if PHASE == "rows":
        raise SystemExit(run(["rows"], rows_phase, timeout=240, surface=False))
    if PHASE == "where":
        raise SystemExit(run(["where"], where_phase, timeout=300, surface=False))
    if PHASE == "create":
        raise SystemExit(run([f"{v}-create" for v in VIEWS], create_phase, timeout=420, surface=False))
    if PHASE == "all":
        points = [f"{v}-{w}" for v in VIEWS for w in ("view", "answer", "files", "closed", "unchanged", "starts", "equal")] + ["restored"]
        raise SystemExit(run(points, full_phase, timeout=200 + 240 * len(VIEWS), surface=False))
    raise SystemExit(f"unknown phase {PHASE}")
