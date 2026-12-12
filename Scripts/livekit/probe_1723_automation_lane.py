#!/usr/bin/env python3
"""#1723 probe: what the Accessibility tree exposes for a track automation lane on Logic 13.

    python3 Scripts/livekit/probe_1723_automation_lane.py <LogicProMCP> <lproj ko|en> <out.json>

Needs Logic with a disposable copy of the R11 qualification fixture frontmost (run inside
logic-run.sh in the Aqua tmux). It inserts a Gain plug-in on track 1 through the server, shows
automation, selects the Gain parameter in track 1's lane, creates two points at region borders and
records, as raw AX rows: the automation elements of the arrange window, the parameter menu, the
automation-mode menu, the whole-window census difference made by the points, and every menu-bar
item whose title names an event list or a trim/relative edit. Close the copy without saving.
"""
import ctypes, json, os, subprocess, sys, time
HERE = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.dirname(os.path.dirname(HERE))
sys.path.insert(0, os.path.join(REPO, "Scripts", "verify"))
from live import cfbridge as cb, mcp

BIN, LPROJ, OUT = sys.argv[1:4]
pid = int(subprocess.run(["pgrep", "-x", "Logic Pro"], capture_output=True, text=True).stdout.split()[0])
ax = cb.AX(pid)
ATTRS = ["AXRole", "AXSubrole", "AXDescription", "AXTitle", "AXValue", "AXHelp", "AXIdentifier",
         "AXRoleDescription", "AXEnabled", "AXSelected"]


def canon(ref):
    r = subprocess.run(["python3", os.path.join(REPO, "Scripts", "logic_canon.py"), "resolve", ref],
                       capture_output=True, text=True)
    return (r.stdout.splitlines() or [""])[0]


LS = "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/"
PARENT = canon(f"{LS}{LPROJ}/Create%20Track%20Automation#value")
LEAF = canon(f"logic-canon://quickhelp/QuickHelp/{LPROJ}/GMM_007_2AutoPointRegionBorders#Title")
KEYWORDS = {"ko": ["오토메이션", "이벤트 목록", "트림", "상대", "오프셋"],
            "en": ["Automation", "Event List", "Trim", "Relative", "Offset"]}[LPROJ]


def v(el, a):
    return ax.value(el, a)["value"]


def row(el, path=""):
    r = {"path": path}
    for a in ATTRS:
        x = ax.value(el, a)
        if x["status"] == 0 and x["value"] not in (None, ""):
            r[a] = x["value"] if isinstance(x["value"], (str, int, float, bool)) else str(x["value"])
    names = ctypes.c_void_p()
    ax.ax.AXUIElementCopyActionNames.argtypes = [ctypes.c_void_p, ctypes.POINTER(ctypes.c_void_p)]
    r["actions"] = cb.to_python(names.value) if ax.ax.AXUIElementCopyActionNames(el, ctypes.byref(names)) == 0 and names.value else []
    return r


def kids(el):
    return ax.elements(el, "AXChildren")["elements"] or []


def census(root, depth=0, path="", out=None, limit=22):
    out = [] if out is None else out
    out.append(row(root, path))
    if depth < limit:
        for i, c in enumerate(kids(root)):
            census(c, depth + 1, f"{path}/{v(c, 'AXRole')}[{i}]", out, limit)
    return out


def main_window():
    for w in ax.elements(ax.app, "AXWindows")["elements"] or []:
        if v(w, "AXMain"):
            return w
    return (ax.elements(ax.app, "AXWindows")["elements"] or [None])[0]


def menubar_titles():
    found = []
    def walk(el, depth, trail):
        for c in kids(el):
            t = v(c, "AXTitle") or ""
            tr = trail + ([t] if t else [])
            if t and any(k.lower() in t.lower() for k in KEYWORDS):
                found.append({"trail": tr, "enabled": v(c, "AXEnabled"),
                              "cmd_char": v(c, "AXMenuItemCmdChar"), "cmd_mods": v(c, "AXMenuItemCmdModifiers")})
            if depth < 5:
                walk(c, depth + 1, tr)
    mb = ax.copy(ax.app, "AXMenuBar")[1]
    walk(mb, 0, [])
    return found


def menu_by_trail(trail):
    el = ax.copy(ax.app, "AXMenuBar")[1]
    for t in trail:
        nxt = None
        for c in kids(el):
            if v(c, "AXTitle") == t:
                nxt = c; break
            for m in kids(c):
                if v(m, "AXRole") == "AXMenu":
                    for i in kids(m):
                        if v(i, "AXTitle") == t:
                            nxt = i; break
                if nxt: break
            if nxt: break
        if nxt is None:
            return None
        el = nxt
    return el


def open_menu_rows(extra=None):
    rows = [{"popup_child_menu": [row(i) for i in kids(c)]} for c in kids(extra) if v(c, "AXRole") == "AXMenu"] if extra else []
    def find(el, depth):
        for c in kids(el):
            r = v(c, "AXRole")
            if r == "AXMenuBar":
                continue
            if r == "AXMenu":
                rows.append([row(i) for i in kids(c)])
                for i in kids(c):  # one level of submenu
                    for m in kids(i):
                        if v(m, "AXRole") == "AXMenu":
                            rows.append({"submenu_of": v(i, "AXTitle"), "items": [row(x) for x in kids(m)]})
            elif depth < 3:
                find(c, depth + 1)
    find(ax.app, 0)
    return rows


def open_menus(extra=None):
    out = [c for c in kids(extra) if v(c, "AXRole") == "AXMenu"] if extra else []
    def find(el, depth):
        for c in kids(el):
            r = v(c, "AXRole")
            if r == "AXMenu":
                out.append(c)
            elif r != "AXMenuBar" and depth < 3:
                find(c, depth + 1)
    find(ax.app, 0)
    return out


def cancel_menus():
    for _ in range(3):
        ms = open_menus()
        if not ms:
            return True
        ax.perform(ms[-1], "AXCancel"); time.sleep(0.4)
    return not open_menus()


cg = ctypes.CDLL("/System/Library/Frameworks/ApplicationServices.framework/ApplicationServices")
cg.CGEventCreateKeyboardEvent.restype = ctypes.c_void_p
cg.CGEventCreateKeyboardEvent.argtypes = [ctypes.c_void_p, ctypes.c_uint16, ctypes.c_bool]
cg.CGEventSetFlags.argtypes = [ctypes.c_void_p, ctypes.c_uint64]
cg.CGEventPost.argtypes = [ctypes.c_uint32, ctypes.c_void_p]
cg.CFRelease.argtypes = [ctypes.c_void_p]


def key(code, flags=0):
    for down in (True, False):
        e = cg.CGEventCreateKeyboardEvent(None, code, down)
        if flags:
            cg.CGEventSetFlags(e, flags)
        cg.CGEventPost(0, e); cg.CFRelease(e); time.sleep(0.05)


res = {"lproj": LPROJ, "labels": {"parent": PARENT, "leaf": LEAF}, "steps": {}}
S = res["steps"]
try:
    server = mcp.Server(BIN); server.start()
    S["insert_gain"] = server.tool("logic_mixer", "insert_plugin",
                                   {"track": 0, "plugin_name": "Gain", "configuration": {"ko": "모노", "en": "Mono"}[LPROJ], "confirmed": True})
    time.sleep(2)
    # close any plug-in editor window the insert opened
    for w in ax.elements(ax.app, "AXWindows")["elements"] or []:
        if not v(w, "AXMain"):
            btn = ax.copy(w, "AXCloseButton")[1]
            if btn:
                S.setdefault("closed_windows", []).append(v(w, "AXTitle")); ax.perform(btn, "AXPress")
    time.sleep(1)
    win = main_window()
    S["automation_elements_view_off"] = [r for r in census(win) if any(
        k.lower() in str(r.get("AXDescription", "")).lower() for k in KEYWORDS[:1])]
    key(0)  # 'a' = Show/Hide Automation
    time.sleep(1.5)
    before = census(win)
    auto = [r for r in before if any(k.lower() in str(r.get("AXDescription", "")).lower() for k in KEYWORDS[:1])]
    S["automation_elements_view_on"] = auto
    S["census_size_view_on"] = len(before)

    # the parameter popup and mode popup of the FIRST track: the first two popups by path order
    popups = [r for r in auto if r.get("AXRole") == "AXPopUpButton"]
    def el_of(path):
        el = win
        for part in path.strip("/").split("/"):
            i = int(part.rsplit("[", 1)[1][:-1]); el = kids(el)[i]
        return el
    for r in popups[:2]:
        el = el_of(r["path"])
        S.setdefault("popup_menus", []).append({"popup": r, "press": ax.perform(el, "AXPress")})
        time.sleep(1.0)
        S["popup_menus"][-1]["menu"] = open_menu_rows(el)
        cancel_menus(); time.sleep(0.5)

    # choose Gain in the parameter popup if a Gain submenu exists
    param = next((r for r in popups if r.get("AXValue") and r is not None and "Read" not in str(r.get("AXValue"))), None)
    S["param_popup_chosen"] = param
    if param:
        el = el_of(param["path"]); ax.perform(el, "AXPress"); time.sleep(1.0)
        pick = None
        for m in open_menus(el):
            for it in kids(m):
                t = v(it, "AXTitle") or ""
                S.setdefault("param_menu_titles", []).append(t)
                if "Gain" in t:
                    for sm in kids(it):
                        if v(sm, "AXRole") == "AXMenu":
                            S["gain_submenu"] = [row(x) for x in kids(sm)]
                            for x in kids(sm):
                                if (v(x, "AXTitle") or "").strip() in ("Gain", "게인"):
                                    pick = x
                    if pick is None and v(it, "AXRole") == "AXMenuItem" and not kids(it):
                        pick = it
        S["gain_pick"] = row(pick) if pick else None
        S["gain_pick_press"] = ax.perform(pick, "AXPress") if pick else None
        time.sleep(1.0); cancel_menus()
        S["param_popup_after"] = row(el)

    # create points: Select All (Edit menu item with cmd char A, no modifiers) then the leaf
    mb = ax.copy(ax.app, "AXMenuBar")[1]
    sel = None
    for top in kids(mb):
        for m in kids(top):
            for it in kids(m):
                if v(it, "AXMenuItemCmdChar") == "A" and v(it, "AXMenuItemCmdModifiers") == 0:
                    sel = it
    S["select_all"] = {"item": row(sel) if sel else None, "press": ax.perform(sel, "AXPress") if sel else None}
    time.sleep(1.0)
    leaf = None
    for top in kids(mb):
        for m in kids(top):
            for it in kids(m):
                if v(it, "AXTitle") == PARENT:
                    for sm in kids(it):
                        S["create_submenu"] = [row(x) for x in kids(sm)]
                        for x in kids(sm):
                            if v(x, "AXTitle") == LEAF:
                                leaf = x
    S["create_points"] = {"press": ax.perform(leaf, "AXPress") if leaf else None}
    time.sleep(2.0)
    edit = kids(mb)[3] if len(kids(mb)) > 3 else None
    S["undo_label_after_create"] = v(kids(kids(edit)[0])[0], "AXTitle") if edit else None
    after = census(win)
    key_of = lambda r: json.dumps({k: r.get(k) for k in ("path", "AXRole", "AXDescription", "AXTitle", "AXValue", "AXHelp")}, ensure_ascii=False, sort_keys=True)
    bk = {key_of(r) for r in before}; ak = {key_of(r) for r in after}
    S["census_size_after_points"] = len(after)
    S["rows_only_after_points"] = [json.loads(k) for k in sorted(ak - bk)][:80]
    S["rows_only_before_points"] = [json.loads(k) for k in sorted(bk - ak)][:80]
    S["automation_elements_after_points"] = [r for r in after if any(
        k.lower() in str(r.get("AXDescription", "")).lower() for k in KEYWORDS[:1])]
    S["menubar_keyword_items"] = menubar_titles()
    # the event list: the menu item whose shortcut is Cmd-7 (mods 0) and title names the event list
    ev = None
    for top in kids(mb):
        for m in kids(top):
            for it in kids(m):
                if v(it, "AXMenuItemCmdChar") == "7" and v(it, "AXMenuItemCmdModifiers") == 0:
                    ev = it
    wins0 = len(ax.elements(ax.app, "AXWindows")["elements"] or [])
    S["event_list"] = {"item": row(ev) if ev else None, "press": ax.perform(ev, "AXPress") if ev else None}
    time.sleep(2.0)
    wl = ax.elements(ax.app, "AXWindows")["elements"] or []
    S["event_list"]["windows_before_after"] = [wins0, len(wl)]
    allrows = []
    for i, w in enumerate(wl):
        allrows += [dict(r, window=i, window_title=v(w, "AXTitle")) for r in census(w, limit=16)]
    S["event_list"]["table_rows"] = [r for r in allrows if r.get("AXRole") in ("AXTable", "AXOutline", "AXRow", "AXCell", "AXStaticText", "AXTextField")
                                     and r["path"].count("AXRow") + r["path"].count("AXTable") + r["path"].count("AXOutline") > 0][:200]
    S["event_list"]["census_sizes"] = len(allrows)
    if ev and len(wl) > wins0:
        for w in wl:
            if not v(w, "AXMain"):
                b = ax.copy(w, "AXCloseButton")[1]
                if b: ax.perform(b, "AXPress")
    elif ev:
        ax.perform(ev, "AXPress")  # toggle the editor pane back
    time.sleep(1.0)
    S["menus_left_open"] = not cancel_menus()
    server.stop()
except Exception as e:
    res["error"] = repr(e)
    cancel_menus()
finally:
    json.dump(res, open(OUT, "w"), ensure_ascii=False, indent=1)
    ax.close()
