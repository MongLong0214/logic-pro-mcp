"""Assign a verified portable Sampler to an owned MIDI region in the running Logic UI."""

import ctypes
import json
from pathlib import Path
import re
import time
from Scripts import ui_flows
from ..score_project.populated import writable
from .logic import untitled_tracks, Q, axb, check_lock, ensure, one, quoted, wait, sha, note, private


def bank_entry(s, k, bank):
    check_lock()
    ensure(bank == s.instruments and k in s.titles, "unowned import")
    root = private(bank / s.titles[k])
    expected = s.hashes[k]
    ensure(set(x.name for x in root.iterdir()) == set(expected), "instrument changed")
    for name, identity in expected.items():
        path = private(root / name)
        ensure(
            path.parent == root and path.stat().st_nlink == 1 and sha(path) == identity, "sample integrity"
        )
    patch_file = root / (s.titles[k] + ".exs")
    ensure(patch_file.name in expected, "unverified patch")
    return patch_file


patch = "Solid Soul Electric Bass"


def browser(s, show):
    w = s.project()
    if bool(s.find(w, "Group", ui_flows.label('브라우저', 'Browser', s.locale), depth=1)) != show:
        bar = s.el(s.ax.app, "MenuBar")
        entries = s.kids(s.get(s.get(bar, "MenuBarItem", ui_flows.label('보기', 'View', s.locale), depth=1), "Menu", depth=1))
        label = one(
            [
                s.v(e, "Title")
                for e in entries
                if s.v(e, "Title") in (ui_flows.label('브라우저 보기', 'Show Browser', s.locale), ui_flows.label('브라우저 가리기', 'Hide Browser', s.locale), ui_flows.label('브라우저 숨기기', 'Hide Browser', s.locale), ui_flows.label('브라우저', 'Browser', s.locale))
            ],
            "browser toggle",
        )
        s.menu(ui_flows.label("보기", "View", s.locale), label)
        time.sleep(0.63)
    ensure(bool(s.find(w, "Group", ui_flows.label('브라우저', 'Browser', s.locale), depth=1)) == show, "browser state")
    if show:
        return s.get(w, "Group", ui_flows.label('브라우저', 'Browser', s.locale), depth=1)


def headers(s):
    return {k: s.v(r, "Description") for k, (r, a) in s.mapping().items()}


def focus_ok(s, k):
    mapping = s.mapping()
    focused = [
        n for n, (row, e) in mapping.items() if s.v(s.get(row, "RadioButton", ui_flows.find("track_focus", s.locale)["title"]), "Value") == 1
    ]
    selected = [n for n, (row, e) in mapping.items() if s.v(e, "Selected")]
    ensure(focused == [k] and selected == [k], "focus/region mismatch " + str([focused, selected, k]))


def make(s, k):
    browser(s, False)
    s.focus(k)
    focus_ok(s, k)
    w = s.project()
    before = headers(s)
    ensure(patch not in before[k], "already a Sampler preset")
    panel = browser(s, True)
    for label in [ui_flows.label("선택 부분에 연결", "Link to selection", s.locale), ui_flows.label("선택 부분에서 대치", "Replace on selection", s.locale)]:
        ensure(s.v(browser_one(s, panel, "CheckBox", label), "Value") == 1, "link state " + label)
    search = one(
        [e for e in browser_matches(s, panel, "TextField") if s.v(e, "Subrole") == "AXSearchField"],
        "browser search",
    )
    ensure(not s.v(search, "Value"), "prior search")
    focus_ok(s, k)
    s.set(search, patch, w)
    s.press(search, w, "AXConfirm")
    time.sleep(1.2)
    focus_ok(s, k)
    ensure(headers(s) == before, "header changed during search")
    alternate(s, k)
    note("factory", k, headers(s)[k])


def deep(s, node, depth=12):
    if depth <= 0:
        return
    for e in s.kids(node):
        role = s.v(e, "Role")
        yield e, role
        if role in (
            "AXGroup",
            "AXLayoutItem",
            "AXLayoutArea",
            "AXScrollArea",
            "AXSplitGroup",
            "AXCell",
            "AXRow",
            "AXList",
        ):
            yield from deep(s, e, depth - 1)


def inspector(s):
    root = s.get(s.project(), "Group", ui_flows.label('인스펙터', 'Inspector', s.locale), depth=1)
    return root


def texts(s, details):
    """The texts of the Inspector. On 13.0.1 the headers of the Region and the Track box are buttons with their texts inside."""
    return ([s.v(e, "Value") for e, role in details if role == "AXStaticText"]
            + [s.v(t, "Value") for e, role in details if role == "AXButton" for t in s.find(e, "StaticText", depth=1)])


def slots(s):
    root = inspector(s)
    groups = []
    for e, role in deep(s, root):
        if role == "AXGroup" and s.find(e, "Button", ui_flows.label('열기', 'open', s.locale), depth=1):
            groups.append((e, s.v(e, "Description") or s.v(e, "Title")))
    return groups


def samwin(s):
    w = s.front()
    s.at(w)
    ensure(s.fresh(w) and not s.same(w, s.own) and s.v(w, "Subrole") == "AXDialog", "not a plug-in dialog")
    ensure(any(s.v(t, "Value") == "Sampler" for t in s.find(w, "StaticText", depth=5)), "not Sampler")
    return w


def switch(s, button):
    """The word on a strip's button. Logic writes it small there ("off", "aus"), and large in its dialogs."""
    return (s.v(button, "Value") or "").casefold()


def switch_words(s):
    """Off and on as a strip's buttons say them: French has "désactivé" there and "Non" in the dialogs."""
    if s.locale in ui_flows.LOCALES:
        return ui_flows.label("끔", "Off", s.locale).casefold(), ui_flows.label("켬", "On", s.locale).casefold()
    return ui_flows.label("끔", "off", s.locale).casefold(), ui_flows.label("켬", "on", s.locale).casefold()


def strip_muted(s, tree):
    label = ui_flows.find("mixer_mute", s.locale)["description"]
    mute = one([e for e, role in tree if role == "AXButton"
                and label in (s.v(e, "Description"), s.v(e, "Title"))], "strip mute")
    value = switch(s, mute)
    off, on = switch_words(s)
    ensure(value in (off, on), "unknown strip mute")
    return value == on


def fader_readback(s, strip):
    slider = one([e for e, role in deep(s, strip) if role == "AXSlider"
                  and ui_flows.find("mixer_fader", s.locale)["description"] in (s.v(e, "Description"), s.v(e, "Title"))], "volume fader")
    return s.v(slider, "Value"), s.v(slider, "ValueDescription")


def verify_strip(s, k, name, levels=None):
    focus_ok(s, k)
    header = headers(s)[k]
    ensure(quoted(header) == name, "header " + header + " vs " + name)
    details = list(deep(s, inspector(s)))
    names = texts(s, details)
    ensure(name in names and k in names, "independent strip labels " + str(names[:7]))
    items = [e for e, role in details if role == "AXLayoutItem"]
    # Strip preset and current plug-in setting have distinct identities.
    rebound = not writable(s)
    identity = name if rebound else patch
    strip = one([e for e in items if identity in s.desc(e)], "verified Sampler strip")
    ensure(any("Stereo Out" in s.desc(e) for e in items), "missing stereo output")
    instruments = {
        s.v(e, "Description") or s.v(e, "Title"): e
        for e, role in deep(s, strip)
        if role == "AXGroup" and s.find(e, "Button", ui_flows.label('열기', 'open', s.locale), depth=1)
    }
    ensure(set(instruments) == {"Sampler", "Channel EQ"}, "unexpected inserts " + str(instruments.keys()))
    ensure(s.v(s.get(instruments["Sampler"], "CheckBox", ui_flows.find("eq_bypass", s.locale)["title"]), "Value") == False, "bypassed Sampler")
    if levels is not None:
        output = one([e for e in items if "Stereo Out" in s.desc(e)], "stereo output")
        ensure(rebound and not s.same(strip, output), "unexpected reopened strip")
        ensure(fader_readback(s, output) == (173., "0.0 dB"), "reopened output is not at unity")
        levels[k] = list(fader_readback(s, strip))
    return instruments


def open_slot(s, w, button):
    """AXPress on the slot's open control. On 13.0.1 the point of the button belongs to another element, so a click cannot
    be aimed at it, and the first press on a slot can be answered without opening anything."""
    before = s.windows()
    for _ in range(3):
        s.press(button, w)
        end = time.monotonic() + 1.5
        while time.monotonic() < end:
            if any(not any(s.same(new, old) for old in before) for new in s.windows()):
                time.sleep(.6)
                return
            time.sleep(.1)
    raise RuntimeError("plug-in window did not open")


def prepare(s, k):
    a = verify_strip(s, k, patch)
    w = s.project()
    eq = s.get(a["Channel EQ"], "CheckBox", ui_flows.find("eq_bypass", s.locale)["title"])
    if s.v(eq, "Value") == False:
        s.drive_toggle("eq_bypass", w, lambda: eq, 1)
        time.sleep(0.4)
    a = verify_strip(s, k, patch)
    ensure(s.v(s.get(a["Channel EQ"], "CheckBox", ui_flows.find("eq_bypass", s.locale)["title"]), "Value") == True, "EQ still active")
    s.log("bypass checked", dict(lane=k, eq=True, sampler=False))
    s.bank_inflight = (k, headers(s))
    open_slot(s, w, s.get(a["Sampler"], "Button", ui_flows.label('열기', 'open', s.locale)))
    samwin(s)


def preset_popup(s, w, name):
    return one(
        [e for e in s.find(w, "PopUpButton", depth=5) if s.v(e, "Value") == name], "Sampler preset " + name
    )


def preset_menu(s):
    w = samwin(s)
    ensure(getattr(s, "bank_inflight", None) and s.v(w, "Title") == patch, "unexpected plugin")
    pop = preset_popup(s, w, patch)
    if not s.find(w, "Menu", depth=1):
        s.click(w, pop)
        time.sleep(0.42)
    menu = s.get(w, "Menu", depth=1)
    note("SAM load", [(s.v(item, "Title"), s.v(item, "Enabled")) for item in s.kids(menu)[:9]])
    return menu


def load_sample(s, bank, k):
    ensure(s.bank_inflight[0] == k, "different strip")
    path = bank_entry(s, k, bank)
    menu = preset_menu(s)
    w = samwin(s)
    load = s.get(menu, "MenuItem", ui_flows.label('불러오기…', 'Load…', s.locale), depth=1)
    ensure(s.v(load, "Enabled"), "load disabled")
    s.press(load, w)
    w = s.dialog("open-panel")
    time.sleep(0.38)
    s.knownpanels.add(w)
    s.key(w, True)
    f = one(wait(lambda: s.find(w, "TextField", ident="PathTextField"), "folder field"))
    s.set(f, str(path.parent), w)
    time.sleep(0.95)
    folder_choice(s, bank, k, do=True)


def finish_open(s, bank, k):
    ensure(s.bank_inflight[0] == k and writable(s), "inflight mismatch")
    path = bank_entry(s, k, bank)
    resolve_here(s, bank, k)
    w = samwin(s)
    title = s.v(w, "Title")
    vals = [s.v(e, "Value") for e in s.find(w, "PopUpButton", depth=5)]
    note("SAM result", title, vals)
    ensure(
        title == path.stem and path.stem in vals and path == bank_entry(s, k, bank),
        "unexpected sampler setting",
    )
    s.log("instrument observed", dict(key=k, model=path.stem, sha=sha(path), plugin=title))
    close_loaded(s, bank, k)


def close_loaded(s, bank, k):
    path = bank_entry(s, k, bank)
    w = samwin(s)
    ensure(s.v(w, "Title") == path.stem and preset_popup(s, w, path.stem), "plugin changed")
    s.press(s.el(w, "CloseButton"), w, closes=True)
    wait(s.in_project, "return to tracks", 10)
    time.sleep(0.38)
    confirm(s, bank, k)


def confirm(s, bank, k):
    ensure(s.bank_inflight[0] == k, "unowned")
    before = s.bank_inflight[1]
    path = bank_entry(s, k, bank)
    after = headers(s)
    note("SAM headers", after)
    ensure(all(after[n] == before[n] for n in before if n != k), "another header changed")
    active = verify_strip(s, k, path.stem)
    ensure(s.v(s.get(active["Channel EQ"], "CheckBox", ui_flows.find("eq_bypass", s.locale)["title"]), "Value") == True, "insert reset")
    s.log("loaded Sampler", dict(key=k, voice=path.stem, header=after[k], digest=sha(path)))
    s.bank_inflight = None
    note("loaded", k, path.stem)


def alternate(s, k):
    w = s.project()
    focus_ok(s, k)
    before = headers(s)
    ensure(patch not in before[k], "already loaded")
    panel = browser(s, True)
    for name in [ui_flows.label("선택 부분에 연결", "Link to selection", s.locale), ui_flows.label("선택 부분에서 대치", "Replace on selection", s.locale)]:
        ensure(s.v(browser_one(s, panel, "CheckBox", name), "Value") == 1, "off " + name)
    for name in ["Vintage Soul", patch]:
        focus_ok(s, k)
        matches = []
        for table in browser_matches(s, panel, "Table"):
            rows = s.kids(table, "Rows")
            for row in rows[:70]:
                if any(s.v(t, "Value") == name for t in s.find(row, "StaticText", depth=2)):
                    matches.append(row)
        row = one(matches, "exact localized row " + name)
        if s.v(row, "Selected") and name == "Vintage Soul":
            continue
        ensure(not s.v(row, "Selected"), "no state change")
        s.set(row, True, w, "Selected")
        time.sleep(1.8)
        focus_ok(s, k)
        after = headers(s)
        note("alternate", name, after)
        ensure(
            name in after[k] and all(before[n] == after[n] for n in before if n != k),
            "alternate did not bind " + name,
        )
    s.press(browser_one(s, panel, "Button", ui_flows.label("모든 활성 필터 제거", "Remove All Active Filters", s.locale)), w)
    browser(s, False)
    focus_ok(s, k)
    s.log("alternate factory", dict(lane=k, fromHeader=before[k], toHeader=after[k]))


def conflict(s, bank, k):
    ensure(s.bank_inflight[0] == k and writable(s), "not our strip")
    exs = bank_entry(s, k, bank)
    w = s.front()
    s.at(w)
    ensure(
        s.v(w, "Title") == ui_flows.label("파일 경로 선택", "File Path Select", s.locale) and s.v(w, "Modal") == 1 and s.v(w, "Subrole") == "AXDialog",
        "no path choice",
    )
    names = [s.v(e, "Value") for e in s.find(w, "StaticText")]
    ensure(ui_flows.label("다음 파일에 대해 여러 개의 일치 항목이 발견됨", "Multiple matches found for file:", s.locale) in names, "not ambiguity")
    file = one([x for x in names if x and x.endswith(".wav")], "one sample")
    wanted = exs.parent / file
    ensure(
        wanted.name == file
        and file.startswith(exs.stem + " Key ")
        and wanted.is_file()
        and wanted.resolve() == wanted,
        "sample identity",
    )
    table = s.get(w, "Table")
    return w, table, wanted


def resolve_here(s, bank, k):
    exs = bank_entry(s, k, bank)
    seen = set()
    for _ in range(len(list(exs.parent.glob("*.wav"))) + 1):
        if s.v(s.front(), "Title") != ui_flows.label("파일 경로 선택", "File Path Select", s.locale):
            return
        w, table, wanted = conflict(s, bank, k)
        ensure(wanted not in seen, "repeated unresolved reference")
        seen.add(wanted)

        def correct():
            rows = s.kids(table, "Rows")

            def refers(r):
                return str(wanted.parent) in [s.v(t, "Value") for t in s.find(r, "StaticText", depth=3)]

            row = one([r for r in rows if refers(r)], "one exact sample folder")
            if not s.v(row, "Selected"):
                s.set(row, True, w, "Selected")
                time.sleep(0.25)
            ensure(
                s.v(row, "Selected")
                and s.same(row, one(s.kids(table, "SelectedRows"), "unambiguous selection"))
                and refers(row),
                "unbound selection",
            )

        correct()
        ensure(
            bank_entry(s, k, bank) == exs and s.same(w, conflict(s, bank, k)[0]), "sample or dialog changed"
        )
        correct()
        s.press(s.get(w, "Button", ui_flows.label('확인', 'OK', s.locale)), w)
        s.log("bound exact copy", dict(lane=k, file=wanted.name, bank=exs.stem, digest=sha(wanted)))
        time.sleep(1.15)
    raise RuntimeError("too many references")


def complete_panel(s, bank, k):
    ensure(s.bank_inflight[0] == k and writable(s), "unknown target")
    path = bank_entry(s, k, bank)
    w = s.front()
    s.at(w)
    ensure(
        s.v(w, "Identifier") == "open-panel" and any(s.same(w, p) for p in s.knownpanels), "not owned panel"
    )
    if s.find(w, "Sheet", depth=1):
        sheet = s.get(w, "Sheet", depth=1)
        ensure(s.v(sheet, "Identifier") == "GoToWindow", "unexpected sheet")
        f = s.get(sheet, "TextField", ident="PathTextField")
        ensure(s.v(f, "Value") == str(path), "unexpected path")
        s.key(w, False)
        wait(lambda: not s.find(w, "Sheet", depth=1), "commit after delay", 6)
    for _ in range(2):
        time.sleep(0.52)
        s.at(w)
        ensure(
            not s.find(w, "Sheet", depth=1)
            and s.v(s.get(w, "PopUpButton", ident="where popup"), "Value") == path.parent.name,
            "unexpected folder",
        )
        listing = s.get(w, "Outline", ident="ListView")
        row = one(s.kids(listing, "SelectedRows"), "selected input")
        ensure(
            path.name in [s.v(e, "Value") for e in s.find(row, "TextField")]
            and bank_entry(s, k, bank) == path,
            "selection",
        )
    s.press(s.get(w, "Button", ui_flows.label('열기', 'Open', s.locale), ident="OKButton"), w)
    wait(lambda: s.done(w), "panel close", 30)
    s.last = None
    time.sleep(1.35)
    if sum(1 for _ in path.parent.iterdir()) > 265:
        # Some banks have thousands of zones. Only wait inside the verified
        # host and this plug-in. An unexpected window must stop the action.
        def settled():
            front = s.front()
            s.at(front)
            if s.v(front, "Title") == ui_flows.label("파일 경로 선택", "File Path Select", s.locale):
                return True
            ensure(s.v(front, "Subrole") == "AXDialog" and not s.same(front, s.own), "unexpected load window")
            return s.v(front, "Title") == path.stem and any(
                s.v(e, "Value") == path.stem for e in s.find(front, "PopUpButton", depth=5)
            )

        wait(settled, "Sampler has not loaded the selected program", 45, 0.4)
    finish_open(s, bank, k)


def folder_select(s, bank, k):
    path = bank_entry(s, k, bank)
    w = s.front()
    s.at(w)
    ensure(s.bank_inflight[0] == k and writable(s) and any(s.same(w, p) for p in s.knownpanels), "identifier")
    ensure(s.v(w, "Identifier") == "open-panel" and not s.find(w, "Sheet", depth=1), "unexpected sheet")
    ensure(s.v(s.get(w, "PopUpButton", ident="where popup"), "Value") == path.parent.name, "folder")
    # Large instruments can publish their outline in batches. Read only
    # the owned panel, rescan an empty result, and refuse any ambiguous row.
    expected = {p.name for p in path.parent.iterdir()}
    ensure([e for e in expected if e.endswith(".exs")] == [path.name], "not the single staged program")

    def candidate():
        check_lock()
        s.at(w)
        ensure(s.v(w, "Identifier") == "open-panel" and not s.find(w, "Sheet", depth=1), "changed sheet")
        ensure(
            s.v(s.get(w, "PopUpButton", ident="where popup"), "Value") == path.parent.name, "changed folder"
        )
        table = s.get(w, "Outline", ident="ListView")
        rows = s.kids(table, "Rows")
        hits = []
        for start in range(0, len(rows), 120):
            s.at(w)
            for r in rows[start : start + 120]:
                labels = [s.v(t, "Value") for t in s.find(r, "TextField")]
                if path.name in labels:
                    hits.append(r)
        if not hits:
            return None
        return one(hits, "file in folder")

    row = wait(candidate, "owned folder listing did not show the exact program", 45, 0.47)
    ensure(bank_entry(s, k, bank) == path, "program changed while reading listing")
    s.at(w)
    ensure(path.name in [s.v(t, "Value") for t in s.find(row, "TextField")], "program row moved")
    if not s.v(row, "Selected"):
        s.set(row, True, w, "Selected")
        time.sleep(0.32)
    complete_panel(s, bank, k)


def folder_choice(s, bank, k, do=False):
    path = bank_entry(s, k, bank)
    w = s.front()
    s.at(w)
    ensure(s.bank_inflight[0] == k and writable(s) and any(s.same(w, p) for p in s.knownpanels), "identifier")
    sheet = s.get(w, "Sheet", depth=1)
    ensure(
        s.v(w, "Identifier") == "open-panel" and s.v(sheet, "Identifier") == "GoToWindow", "unexpected sheet"
    )
    f = s.get(sheet, "TextField", ident="PathTextField")
    ensure(s.v(f, "Value").rstrip("/") == str(path.parent), "different field")
    table = s.get(sheet, "Table")
    row = one([r for r in s.kids(table, "Rows") if s.v(r, "Selected")], "one path")
    item = s.get(row, "List")
    note(
        "directory",
        s.v(f, "Focused"),
        s.desc(item),
        s.v(item, "Position"),
        s.v(item, "Size"),
        s.v(item, "Title") == str(path.parent),
        s.v(w, "Focused"),
        s.same(s.el(s.ax.app, "FocusedWindow"), w),
    )
    for e in s.kids(item):
        x = s.v(e, "Title") or s.v(e, "Description") or s.v(e, "Value")
        note(
            "component",
            s.desc(e)[:1],
            Path(str(x)).name in path.parent.parts,
            s.v(e, "Position"),
            s.v(e, "Size"),
        )
    if not do:
        return
    parts = [s.v(e, "Title") or s.v(e, "Description") or s.v(e, "Value") for e in s.kids(item)]
    note(
        "match",
        s.v(f, "Value") == str(path.parent),
        s.v(f, "Focused"),
        len(path.parent.parts),
        [
            (path.parent.parts.index(x) if x in path.parent.parts else ("disk" if i == 0 else "other"))
            for i, x in enumerate(parts)
        ],
    )
    ensure(
        s.v(f, "Value") == str(path.parent)
        and tuple(parts[1:]) == path.parent.parts[2:]
        and parts[0] in ("…", *users_names())
        and path.parent.parts[1] == "Users"
        and s.v(f, "Focused"),
        "unexpected selected directory",
    )
    choose_pathrow(s, w, sheet, f, table, row, item, path)
    wait(lambda: not s.find(w, "Sheet", depth=1), "folder confirm", 4)
    folder_select(s, bank, k)


def users_names():
    """What macOS calls /Users in each of its languages; the panel shows the one of Logic's."""
    import plistlib

    tables = Path("/System/Library/CoreServices/SystemFolderLocalizations").glob("*.lproj/SystemFolderLocalizations.strings")
    return {"Users"} | {plistlib.loads(table.read_bytes()).get("Users", "Users") for table in tables}


def choose_pathrow(s, w, sheet, f, table, row, item, path):
    from AppKit import NSWorkspace

    flow = ui_flows.score_flow("sampler_choose_path", s.locale)
    ensure(flow["fallback"] and s.v(f, "Identifier") == flow["find"]["identifier"], "path flow")
    desktop = s.ax.ax.AXUIElementCreateSystemWide()
    ensure(desktop, "no AX")
    try:
        target = s.kids(item)[-1]
        a = s.v(target, "Position")
        b = s.v(target, "Size")
        pos = (int(a["x"] + b["w"] / 2), int(a["y"] + b["h"] / 2))

        def verify():
            s.at(w)
            s.raise_window(w)
            _, _, rect, clip, _ = s.measure(lambda: target, w)
            ensure(ui_flows.inside(rect, clip) and ui_flows.inside(rect, s.frame(w)), "clipped path component")
            ensure(
                s.same(s.el(s.ax.app, "FocusedWindow"), sheet)
                and s.v(f, "Value") == str(path.parent)
                and s.v(row, "Selected"),
                "path lost",
            )
            ensure(NSWorkspace.sharedWorkspace().frontmostApplication().processIdentifier() == s.pid, "focus")
            for root in (s.ax.app, desktop):
                hit = ctypes.c_void_p()
                try:
                    rc = s.ax.ax.AXUIElementCopyElementAtPosition(root, *pos, ctypes.byref(hit))
                    allowed = [target, item, table, row, *s.kids(row)] + ([sheet] if root != desktop else [])
                    ensure(
                        rc == 0 and any(s.same(hit.value, e) for e in allowed),
                        "unrelated hit " + str(s.v(hit.value, "Role") if hit.value else None),
                    )
                finally:
                    if hit.value:
                        s.ax.cf.CFRelease(hit.value)

        for n in (1, 2):
            verify()
            for kind in ("kCGEventLeftMouseDown", "kCGEventLeftMouseUp"):
                evt = Q.CGEventCreateMouseEvent(kind, pos)
                ensure(evt is not None, "mouse event")
                Q.CGEventSetIntegerValueField(evt, n)
                Q.CGEventPost(evt)
                time.sleep(0.048)
            if not s.find(w, "Sheet", depth=1):
                break
    finally:
        s.ax.cf.CFRelease(desktop)


def browser_matches(s, panel, role, name=None):
    # Read group children only. Leaf controls and rendered rows have no subtree
    # in this query. In particular, the result list is observed only via AXRows.
    w = s.project()
    s.at(w)
    ensure(s.same(s.get(w, "Group", ui_flows.label('브라우저', 'Browser', s.locale), depth=1), panel), "browser has changed")

    def items(e, depth):
        ensure(depth <= 10, "unexpectedly deep browser")
        for c in s.kids(e):
            r = s.v(c, "Role")
            if r == "AX" + role and (name is None or name in (s.v(c, "Description"), s.v(c, "Title"))):
                yield c
            if r in ("AXGroup", "AXSplitGroup", "AXScrollArea", "AXToolbar", "AXTabGroup"):
                yield from items(c, depth + 1)

    result = list(items(panel, 0))
    s.at(w)
    return result


def browser_one(s, panel, role, name=None):
    return one(browser_matches(s, panel, role, name), "browser " + role + " " + str(name))


def check_take(s, w):
    check_lock()
    ensure(s.same(w, s.project()) and s.fresh(w) and s.same(w, s.own), "not an owned project")
    ensure(writable(s) and s.path == s.doc(w) and s.v(w, "Document") not in s.prevdocs, "unowned draft")
    ensure(
        (not s.created or untitled_tracks(s, w)) and s.meta["digest"] == sha(s.src),
        "expected a fresh MIDI import",
    )
    ensure(
        not s.output and not s.opening and not s.policy and not getattr(s, "bank_inflight", None),
        "pending state",
    )
    ensure(
        not (s.root / "disconnected.json").exists() and not s.package.exists(),
        "saved copy must never be changed",
    )


def readings(s, w, key, voice):
    check_take(s, w)
    focus_ok(s, key)
    items = [e for e, r in deep(s, inspector(s)) if r == "AXLayoutItem"]
    # The newly inserted strip still displays the factory patch. After
    # leaving it and returning, the strip displays the EXS program name.
    strip = one([e for e in items if patch in s.desc(e) or voice in s.desc(e)], "draft sampler")
    if patch in s.desc(strip):
        plug = verify_strip(s, key, voice)
    else:
        ensure(quoted(headers(s)[key]) == voice, "changed header")
        details = list(deep(s, inspector(s)))
        labels = texts(s, details)
        ensure(key in labels and voice in labels, "missing track and exact program")
        plug = {
            s.v(e, "Description") or s.v(e, "Title"): e
            for e, r in deep(s, strip)
            if r == "AXGroup" and s.find(e, "Button", ui_flows.label('열기', 'open', s.locale), depth=1)
        }
        ensure(
            set(plug) == {"Sampler", "Channel EQ"}
            and s.v(s.get(plug["Sampler"], "CheckBox", ui_flows.find("eq_bypass", s.locale)["title"]), "Value") == False,
            "unexpected sampler strip",
        )
    ensure(s.v(s.get(plug["Channel EQ"], "CheckBox", ui_flows.find("eq_bypass", s.locale)["title"]), "Value") == 1, "expected no EQ")
    output = one([e for e in items if "Stereo Out" in s.desc(e)], "stereo output")
    ensure(not s.same(strip, output), "output collision")

    def fields(owned):
        tree = list(deep(s, owned))

        def item(kind, desc):
            return one(
                [e for e, r in tree if r == kind and desc in (s.v(e, "Description"), s.v(e, "Title"))], desc
            )

        fader = item("AXSlider", ui_flows.find("mixer_fader", s.locale)["description"])
        pan = item("AXSlider", ui_flows.label('패닝', 'pan', s.locale))
        solo = item("AXButton", ui_flows.label('솔로', 'solo', s.locale))
        ensure(
            s.v(pan, "Value") == 0.0 and switch(s, solo) == switch_words(s)[0] and not strip_muted(s, tree),
            "unexpected channel settings",
        )
        return fader, (s.v(fader, "Value"), s.v(fader, "ValueDescription"))

    slider, z = fields(strip)
    outs = one(
        [e for e, r in deep(s, output) if r == "AXSlider" and s.v(e, "Description") == ui_flows.find("mixer_fader", s.locale)["description"]],
        "output level",
    )
    ensure(
        not s.same(slider, outs) and (s.v(outs, "Value"), s.v(outs, "ValueDescription")) == (173.0, "0.0 dB"),
        "output is not at unity",
    )
    ensure(not s.mute_state()[key] and s.same(w, s.project()), "unexpected state")
    return slider, z


def level_label(label):
    """dB value of a fader label ('-0.4 dB', '+0.4 dB', '0.0 dB'), or None for anything else."""
    return float(label.split(" ")[0]) if re.fullmatch("[+-]?[0-9]+[.][0-9]+ dB", label or "") else None


def level_agrees(reading):
    """A near-unity (raw, label) pair whose dB sign matches the raw offset from unity (173)."""
    db = level_label(reading[1])
    return db is not None and abs(db) <= 1.0 and (reading[0] - 173) * db > 0


def set_unity(s, w, key, voice, earlier):
    """Bring a fresh strip's default level to unity, step by step (walk_level); Logic may report the slider disabled meanwhile."""
    _, now = steady_level(s, w, key, voice)
    seen = "channel fader %s: previous %s now %s" % (key, earlier, now)
    ensure(now == earlier and now[0] != 173.0 and abs(now[0] - 173.0) <= 9.0, "unexpected default level, " + seen)
    ensure(level_agrees(now), "raw and dB conflict, " + seen)
    after = walk_level(s, w, key, voice, now, 173.0)
    ensure(after == (173.0, "0.0 dB"), "unity not observed, channel fader %s: previous %s now %s" % (key, now, after))
    s.log("fresh instrument level", dict(key=key, before=now, after=after, voice=voice))
    note("new strip unity", key, now, after)


def write_level(s, w, key, voice, element, previous, raw):
    # NSNumber rather than synthesized keystrokes or a mouse drag.
    cf = s.ax.cf
    factory = ctypes.CFUNCTYPE(ctypes.c_void_p, ctypes.c_void_p, ctypes.c_long, ctypes.c_void_p)(
        ("CFNumberCreate", cf)
    )
    scalar = ctypes.c_double(raw)
    number = factory(None, 6, ctypes.byref(scalar))
    ensure(number, "fader parameter")
    attr = axb.cfstring("AXValue")
    try:
        check_take(s, w)
        focus_ok(s, key)
        s.at(w)
        ensure(
            s.v(element, "Value") == previous[0] and s.v(element, "Description") == ui_flows.find("mixer_fader", s.locale)["description"],
            "stale slider",
        )
        rc = s.ax.ax.AXUIElementSetAttributeValue(element, attr, number)
        ensure(rc in (0, axb.AX_CANNOT_COMPLETE), "level write " + str(rc))
    finally:
        cf.CFRelease(attr)
        cf.CFRelease(number)
    time.sleep(0.38)
    _, after = readings(s, w, key, voice)
    return after


def steady_level(s, w, key, voice, hold=0.4, limit=3.0, every=0.1):
    """The strip's reading once value and label agree and nothing has changed for hold seconds; bounded."""
    start, earlier, last, since = time.monotonic(), None, None, 0.
    while True:
        element, now = readings(s, w, key, voice)
        clock = time.monotonic()
        if now != last:
            earlier, last, since = last, now, clock
        db = level_label(now[1])
        agrees = db is not None and ((now[0] - 173) * db > 0 or now[0] - 173 == db == 0)
        if agrees and clock - since >= hold:
            return element, now
        ensure(clock - start < limit, "unsettled channel fader %s: previous %s now %s" % (key, earlier, now))
        time.sleep(every)


def walk_level(s, w, key, voice, previous, raw):
    """Set the fader to raw. Logic moves a strip slider ONE step toward the value written, so write until it is there.
    AXEnabled is not a precondition: the inspector slider can read disabled for minutes while writes take effect
    (LB-5, measured 2026-12-22), so every step is judged by its own readback."""
    while True:
        element, now = steady_level(s, w, key, voice)
        ensure(now == previous, "changed channel fader %s: previous %s now %s" % (key, previous, now))
        if now[0] == raw:
            return now
        low, high = s.v(element, "MinValue"), s.v(element, "MaxValue")
        ensure(low <= raw <= high, "fader range %s: %s not in %s..%s" % (key, raw, low, high))
        write_level(s, w, key, voice, element, now, raw)
        _, after = steady_level(s, w, key, voice)
        ensure(min(now[0], raw) <= after[0] <= max(now[0], raw) and after[0] != now[0],
               "fader did not move toward %s on %s: previous %s now %s" % (raw, key, now, after))
        previous = after


def match_level(s, w, key, voice, target):
    from .unattended import seek_level
    previous = (173., "0.0 dB")

    def move(raw):
        nonlocal previous
        previous = walk_level(s, w, key, voice, previous, raw)
        note("fader", key, raw, previous)
        return previous

    fader, _ = readings(s, w, key, voice)
    return seek_level(target, move, s.v(fader, "MinValue"), s.v(fader, "MaxValue"))


def set_levels(s):
    w = s.project()
    check_take(s, w)
    want = s.titles
    history = [json.loads(x) for x in (s.root / "session.jsonl").read_text().splitlines()]
    by = lambda k: [r["payload"] for r in history if r["event"] == k]
    ensure(by("verified all banks") == [want] and not by("saved") and not by("request"), "not before save")
    ensure(len(by("loaded Sampler")) == len(want) and not any(s.mute_state().values()), "unverified strips")
    changed = []
    browser(s, False)
    for rep in range(2):
        seen = {}
        for k, v in want.items():
            check_take(s, w)
            s.focus(k)
            _, z = readings(s, w, k, v)
            if z != (173.0, "0.0 dB"):
                ensure(rep == 0, "unexpected second change")
                note("inspector deviation", k, z)
                time.sleep(0.42)
                _, z2 = readings(s, w, k, v)
                if z2 != (173.0, "0.0 dB"):
                    ensure(z2 == z, "unstable level")
                    set_unity(s, w, k, v, z)
                    changed.append(k)
                _, z = readings(s, w, k, v)
            ensure(z == (173.0, "0.0 dB"), "strip not ready")
            seen[k] = z
        ensure(set(seen) == set(want) and not any(s.mute_state().values()), "missing confirmation")
        if not changed:
            break
    s.log("verified draft levels", dict(seen=seen, changed=changed, rounds=rep + 1))
    note("all draft levels verified", len(seen), changed, rep + 1)


def install(s, targets):
    check_take(s, s.project())
    ensure(list(s.mapping()) == list(s.titles), "track order changed")
    for region in s.titles:
        make(s, region)
        prepare(s, region)
        load_sample(s, s.instruments, region)
    s.log("verified all banks", s.titles)
    set_levels(s)
    expected = dict.fromkeys(s.titles, (173., "0.0 dB"))
    if targets:
        w = s.project()
        for key, target in targets.items():
            check_take(s, w)
            s.focus(key)
            expected[key] = match_level(s, w, key, s.titles[key], target)
        for key, voice in s.titles.items():
            check_take(s, w)
            s.focus(key)
            ensure(readings(s, w, key, voice)[1] == expected[key], "level changed before save")
        s.log("verified channel levels", expected)
    return {k: list(v) for k, v in expected.items()}
