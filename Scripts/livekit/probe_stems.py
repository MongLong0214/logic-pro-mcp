"""Stem export (File > Export > All Tracks as Audio Files) on a fixture copy.

Default (the whole run): two populated tracks; for each file browser view (--views list,columns) get_regions,
export_plan, get_regions, export_run into an empty folder. Passes with two audio files that both hold sound,
are of equal length and of the expected length, with nothing left open and the project unchanged; the answer
is State B, the designed one for stems. The browser is put back to list view at the end.
--phase press: opens the panel, says which process owns each part of it, presses New Folder and prints
the AXError, how long the press took and when the sheet appeared, then Cancel on the sheet and the panel.
--phase fast: the same press right after the panel came, as the server makes it, then one export_run.
--phase create: for each view, New Folder and Create by hand, then what the browser selects (roles, URLs).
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
    """Logic's windows without its help tags: a tag can come and go under the pointer at any time."""
    return [w for w in it.get(it.app(), "AXWindows") or [] if it.get(w, "AXSubrole") != "AXHelpTag"]


def open_panel(it):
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
        return IDENTIFIERS[view] in ids()
    finally:
        close_panel(it, panel)


def sound(path, scratch):
    """Length, peak and format of an audio file, read after AudioToolbox converted it to 16-bit PCM."""
    import array, wave
    scratch.mkdir(exist_ok=True)
    wav = scratch / (path.stem + ".wav")
    subprocess.run(["/usr/bin/afconvert", "-f", "WAVE", "-d", "LEI16", str(path), str(wav)], check=True, capture_output=True, timeout=60)
    with wave.open(str(wav)) as f:
        frames, rate, channels = f.getnframes(), f.getframerate(), f.getnchannels()
        samples = array.array("h", f.readframes(frames))
    peak = max(max(samples), -min(samples)) / 32768 if samples else 0
    return dict(name=path.name, seconds=round(frames / rate, 4), rate=rate, channels=channels, peak=round(peak, 4))


def full_phase(it, check):
    import hashlib, json, plistlib
    reply, _ = it.call("tracks.record_sequence", {"bar": 1, "notes": "60,0,400;64,500,400;67,1000,400"})
    require(reply.get("verified") is True, ("record_sequence", reply))
    it.osa("save front document"); time.sleep(1.5)
    meta = plistlib.loads((it.copy / "Alternatives/000/MetaData.plist").read_bytes())
    tempo, beats = float(meta["BeatsPerMinute"]), int(meta["SongSignatureNumerator"])
    require(int(meta["SongSignatureDenominator"]) == 4, meta)
    data = it.copy / "Alternatives/000/ProjectData"
    digest = lambda: hashlib.sha256(data.read_bytes()).hexdigest()

    def regions():
        answer, refused = it.call("project.get_regions", {})
        require(not refused and answer.get("complete") is True, answer)
        return sorted((r["trackIndex"], r["startBar"], r["endBar"], r["kind"]) for r in answer["regions"])

    populated = regions()
    require(len({r[0] for r in populated}) == 2, ("two populated tracks", populated))
    span = (max(r[2] for r in populated) - 1) * beats * 60 / tempo   # from bar 1 to the end of the last region
    print("populated", populated, "tempo", tempo, "beats", beats, "span", span, flush=True)
    try:
        for view in VIEWS:
            with independent(it, *[f"{view}-{w}" for w in ("view", "answer", "files", "closed", "unchanged")]):
                check(f"{view}-view", set_view(it, view), f"the browser does not show {view}")
                out = it.copy.parent / f"stems-{view}"; out.mkdir()
                p = dict(projects=[str(it.copy)], artifacts=["stem"], collision_policy="fail_if_exists", output_root=str(out))
                regions()
                plan, _ = it.call("project.export_plan", p)
                require(plan.get("status") == "planned", plan)
                before, tracks, saved, opened = regions(), it.read_tracks(), digest(), windows(it)
                t = time.monotonic(); done, _ = it.call("project.export_run", dict(p, confirmed=True)); seconds = time.monotonic() - t
                left = [w for w in windows(it) if w not in opened]
                names = [(it.get(w, "AXTitle"), [it.get(e, "AXTitle") for k in sheets(it, w) for e, _ in it.ax.walk(k, 4)
                          if it.get(e, "AXRole") == "AXButton"]) for w in left]
                for w in left:   # a red server leaves its panel: the probe closes it, sheet first, so that the next view runs
                    for k in sheets(it, w):
                        c = it.get(k, "AXCancelButton")
                        if c is not None: it.ax.perform(c, "AXPress")
                        end = time.time() + 4
                        while time.time() < end and sheets(it, w): time.sleep(.1)
                    close_panel(it, w)
                artifacts = [a for project in done.get("projects", []) for a in project.get("artifacts", [])]
                import re
                folders = sorted(set(re.findall(r"(/Users/[^,\"]*?/LPM-[0-9A-F]{8}-[0-9A-F]{4}-[0-9A-F]{4}-[0-9A-F]{4}-[0-9A-F]{12})/",
                                                json.dumps(done, ensure_ascii=False))))
                last = 0
                for waited in (0, 2, 5, 8) if folders else ():
                    time.sleep(waited - last); last = waited
                    print(view, "TOKEN FOLDER after", waited, "s", {f: token_folder_listing(f) for f in folders}, flush=True)
                files = sorted(f for f in out.rglob("*") if f.is_file() and not f.name.startswith("."))
                heard = [sound(f, it.out / f"check-{view}") for f in files if f.suffix.lower() in AUDIO]
                print(view, "export_run", round(seconds, 1), "s", [str(f.relative_to(out)) for f in files], heard,
                      json.dumps(done, ensure_ascii=False)[:1200], flush=True)
                outputs = [o for a in artifacts[:1] for o in (a.get("observed_stem_outputs") or a.get("observedStemOutputs") or [])]
                check(f"{view}-answer", len(artifacts) == 2 and all(a.get("state") == "B" and not a.get("error") for a in artifacts)
                      and done.get("status") != "failed", json.dumps(done, ensure_ascii=False)[:600])
                lengths = [h["seconds"] for h in heard]
                check(f"{view}-files", len(files) == 2 and len(heard) == 2 and all(h["peak"] >= .01 for h in heard)
                      and max(lengths) - min(lengths) <= .02 and all(span <= x <= span + 4 for x in lengths),
                      (heard, [str(f) for f in files], "expected", span, "to", span + 4, "outputs", outputs))
                check(f"{view}-closed", not left and len(windows(it)) == len(opened), ("left open", names))
                check(f"{view}-unchanged", regions() == before and it.read_tracks() == tracks and digest() == saved,
                      "the project changed")
    finally:
        restored = set_view(it, "list")
    check("restored", restored, "the browser was not put back to list view")


if __name__ == "__main__":
    if PHASE == "press":
        raise SystemExit(run(["census", "press", "closed"], press_phase, timeout=300, surface=False))
    if PHASE == "fast":
        import os; os.environ["LOG_LEVEL"] = "debug"
        raise SystemExit(run(["fast", "server"], fast_phase, timeout=420, surface=False))
    if PHASE == "create":
        raise SystemExit(run([f"{v}-create" for v in VIEWS], create_phase, timeout=420, surface=False))
    if PHASE == "all":
        points = [f"{v}-{w}" for v in VIEWS for w in ("view", "answer", "files", "closed", "unchanged")] + ["restored"]
        raise SystemExit(run(points, full_phase, timeout=200 + 240 * len(VIEWS), surface=False))
    raise SystemExit(f"unknown phase {PHASE}")
