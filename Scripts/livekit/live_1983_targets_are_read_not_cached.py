#!/usr/bin/env python3
"""Every live check of #1983 in one Logic session: a cached value neither proves a result nor picks a target.

Usage:  LPM_EVIDENCE_ROOT=/abs/path/outside/repo \
        python3 live_1983_targets_are_read_not_cached.py <worktree> <full-40-char-head-sha>

Needs `<worktree>/.build/release/LogicProMCP` already built at that head, and the qualification fixture (or
any DISPOSABLE project with at least two tracks, none armed, and the Marker List closed). It compiles and
bounces nothing. Close the project WITHOUT saving afterwards: the master fader has no reading outside its
own echo, so its first position cannot be put back.

WHAT IT CHECKS
--------------
1. `set_master_volume` still reaches State A now that only the master's own echo counts.
2. `select {name}` finds the row in the live headers and selects it; an unknown name sends nothing.
3. `goto_marker` with the Marker List closed and Finder in front: the playhead arrives, the list is closed
   again, and Logic is never the front application. The front application is sampled about every 50 ms.
4. A name several markers contain goes to the one with exactly that name; with no exact match it is
   refused with the candidates and the playhead stays.
5. `goto_marker` with the list already open leaves it open.
6. What the open, read and close cost: `goto_marker` against `goto_bar` to the same bar, three pairs each
   for the closed and the open list. Recorded as a note, not judged.
7. Whether Navigate > Open Marker List and > Create Marker are enabled with Logic in front, in the
   background and hidden, with the list closed and open, and whether `goto_marker` works while Logic is
   hidden. Recorded as a note: it decides whether `create_marker` can use the same AX press.
8. The three harnesses #1983 changed (1704, 543, 549), each as its own process and evidence document.

NOT FORCEABLE HERE: a track moved between the name check and the press, and a ninth-track echo at the
instant of a master write. Unit tests hold both.
"""
import os
import statistics
import subprocess
import sys
import threading
import time

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import evidence as E  # noqa: E402
import logic_live_ax as L  # noqa: E402

if len(sys.argv) < 3 or len(sys.argv[2]) != 40:
    sys.exit(__doc__)

WT, HEAD = os.path.abspath(sys.argv[1]), sys.argv[2]
E.REPO = WT
E.BIN = f"{WT}/.build/release/LogicProMCP"
if not os.path.exists(E.BIN):
    sys.exit(f"cannot run: no built binary at {E.BIN}")

LOGIC = L.LOGIC_BUNDLE
PREFIX = "LPM1983"
ONE, ONE_MORE, TWO = f"{PREFIX} one", f"{PREFIX} one more", f"{PREFIX} two"
BARS = {ONE: 5, ONE_MORE: 9, TWO: 13}
HARNESSES = ["live_1704_arm_only_missing_target_writes_nothing.py", "live_543_lookup_names_the_step.py",
             "live_549_receipt_names_the_node.py"]


def osa(script):
    done = subprocess.run(["/usr/bin/osascript", "-e", script], capture_output=True, text=True, timeout=15)
    return done.stdout.strip() if done.returncode == 0 else None


def front_app():
    """The front application's bundle id, from LaunchServices: no Accessibility or Apple event."""
    asn = subprocess.run(["lsappinfo", "front"], capture_output=True, text=True).stdout.strip()
    line = subprocess.run(["lsappinfo", "info", "-only", "bundleid", asn], capture_output=True, text=True).stdout
    return line.split("=")[-1].strip().strip('"') or None


class FrontWatch:
    """Every application seen in front while the block ran."""

    def __enter__(self):
        self.seen = [front_app()]
        self._stop = threading.Event()
        self._thread = threading.Thread(target=self._run, daemon=True)
        self._thread.start()
        return self

    def _run(self):
        while not self._stop.wait(0.05):
            self.seen.append(front_app())

    def __exit__(self, *_):
        self._stop.set()
        self._thread.join()
        self.seen.append(front_app())


def go(params):
    return d.tool("logic_navigate", "goto_marker", params) or {}


def bar_of(position):
    head = str(position or "").split(".")[0]
    return int(head) if head.isdigit() else None


def playhead():
    """The playhead's position from a live transport read, or None when the answer is not live."""
    body = d.resource("logic://transport/state")
    data = body.get("data") or {}
    return (data.get("state") or data).get("position") if body.get("source") == "ax_live" else None


def windows():
    names = osa('tell application "System Events" to tell process "Logic Pro" to get name of every window')
    return [] if names is None else [n.strip() for n in names.split(",")]


def shown(names, listing):
    present = [n.strip() for n in (listing or "").split(",")]
    return next((n for n in names if n in present), None)


def open_list():
    """Open the Marker List outside the product; returns the new window's name."""
    before = windows()
    process = 'tell application "System Events" to tell process "Logic Pro" to '
    bar = shown(L.label("navigateMenuBar")[1], osa(process + "get name of every menu bar item of menu bar 1"))
    menu = f'menu 1 of menu bar item "{bar}" of menu bar 1'
    item = shown(L.label("openMarkerListMenuItem")[1], osa(process + f"get name of every menu item of {menu}"))
    osa(process + f'click menu item "{item}" of {menu}')
    for _ in range(40):
        new = [w for w in windows() if w not in before]
        if new:
            return new[0]
        time.sleep(0.05)
    return None


def close_window(name):
    osa('tell application "System Events" to tell process "Logic Pro" to click '
        f'(first button of window "{name}" whose subrole is "AXCloseButton")')
    time.sleep(0.4)
    return name not in windows()


def menu_enabled():
    """AXEnabled of both Navigate items as Logic answers it now; None when unread. Opens no menu."""
    app = ax.f["AXUIElementCreateApplication"](L.logic_pid())
    found = {"openMarkerListMenuItem": None, "createMarkerMenuItem": None}
    for bar_item in ax.children(ax.value(app, "AXMenuBar")):
        if not L.matches(ax.value(bar_item, "AXTitle"), "navigateMenuBar"):
            continue
        for item in (row for menu in ax.children(bar_item) for row in ax.children(menu)):
            for key in found:
                if L.matches(ax.value(item, "AXTitle"), key):
                    enabled = ax.value(item, "AXEnabled")
                    found[key] = None if enabled is None else bool(enabled)
    return found


def set_hidden(hidden):
    osa('tell application "System Events" to set visible of process "Logic Pro" to '
        + ("false" if hidden else "true"))
    time.sleep(1)


def menu_states():
    """`menu_enabled` with Logic in front, behind Finder, and hidden, each with the state it was read in."""
    def read():
        app = ax.f["AXUIElementCreateApplication"](L.logic_pid())
        return {"front": front_app(), "hidden": ax.value(app, "AXHidden"), "enabled": menu_enabled()}

    L.activate_logic()
    states = {"frontmost": read()}
    osa('tell application "Finder" to activate')
    time.sleep(1)
    states["background"] = read()
    set_hidden(True)
    try:
        states["hidden"] = read()
        reply = go({"name": TWO})
        states["goto_marker while hidden"] = {k: reply.get(k) for k in ("state", "error", "hint", "observed")}
    finally:
        set_hidden(False)
    return states


def timed(call):
    d.tool("logic_navigate", "goto_bar", {"bar": 1})
    started = time.monotonic()
    call()
    return (time.monotonic() - started) * 1000


def cost():
    """Median milliseconds `goto_marker` takes beyond `goto_bar` to the same bar."""
    marker = [timed(lambda: go({"name": TWO})) for _ in range(3)]
    bar = [timed(lambda: d.tool("logic_navigate", "goto_bar", {"bar": BARS[TWO]})) for _ in range(3)]
    return {"goto_marker_ms": [round(v) for v in marker], "goto_bar_ms": [round(v) for v in bar],
            "extra_ms": round(statistics.median(marker) - statistics.median(bar))}


def arrived(o):
    return o["state"] == "A" and o["bar"] == o["want"]


ev = E.Evidence(HEAD, os.environ["LPM_EVIDENCE_ROOT"], surface="non_ui")
d = E.Driver()
ax = L.AX()
created, listed = [], None
try:
    # 1. master fader
    master = [d.tool("logic_mixer", "set_master_volume", {"value": v}) or {} for v in (0.6, 0.7)]
    ev.falsifiable("1983/master-volume-is-confirmed-by-its-own-echo",
                   lambda states: states == ["A", "A"], [m.get("state") for m in master], ["B", "B"],
                   "two master writes are each confirmed by the master fader's echo",
                   mutation="drop channel 8 pitch bend in MCUFeedbackParser")

    # 2. select by name
    names = [r.get("name") or "" for r in d.fresh_tracks()[0]]
    target = next((i for i in reversed(range(len(names)))
                   if names[i] and sum(names[i].lower() in n.lower() for n in names) == 1), None)
    chosen = (d.tool("logic_tracks", "select", {"name": names[target]}) or {}) if target is not None else {}
    selected = [i for i, r in enumerate(d.fresh_tracks()[0]) if r.get("isSelected")]
    ev.falsifiable("1983/select-by-name-selects-that-track",
                   lambda o: o["state"] == "A" and o["selected"] == [o["want"]],
                   {"state": chosen.get("state"), "selected": selected, "want": target},
                   {"state": "A", "selected": [0], "want": 1},
                   "the only track selected afterwards is the row carrying the requested name",
                   mutation="resolve the name against StateCache in TrackDispatcher select")
    absent = d.tool("logic_tracks", "select", {"name": f"{PREFIX} no such track"}) or {}
    ev.check("1983/an-unknown-track-name-is-refused", absent.get("error") == "element_not_found",
             "a name no live header carries is refused", f"{absent.get('state')} {absent.get('error')}", None)

    # markers to go to
    markers_before = go({"name": f"{PREFIX} none"}).get("marker_count")
    for name, bar in BARS.items():
        d.tool("logic_navigate", "goto_bar", {"bar": bar})
        created.append((d.tool("logic_navigate", "create_marker", {"name": name}) or {}).get("state"))
    ev.check("1983/precondition-three-markers", created == ["A"] * 3,
             "three named markers were created and read back", f"{created}", None)

    menu = {"list closed": menu_states()}

    # 3. closed list, another application in front
    d.tool("logic_navigate", "goto_bar", {"bar": 1})
    before_windows = windows()
    osa('tell application "Finder" to activate')
    time.sleep(1)
    with FrontWatch() as watch:
        body = go({"name": TWO})
    ev.note("closed list, Finder in front", {"response": body, "front": sorted(set(map(str, watch.seen)))})
    ev.falsifiable("1983/goto-marker-arrives-from-the-background", arrived,
                   {"state": body.get("state"), "bar": bar_of(body.get("observed")), "want": BARS[TWO]},
                   {"state": "C", "bar": None, "want": BARS[TWO]},
                   "with the list closed and Finder in front, the playhead reaches the marker's bar",
                   mutation="refuse the menu press unless Logic is frontmost")
    ev.falsifiable("1983/goto-marker-never-brings-logic-to-the-front",
                   lambda seen: len(seen) > 2 and LOGIC not in seen, watch.seen,
                   ["com.apple.finder", LOGIC, LOGIC],
                   "Logic is never the front application while the list is opened, read and closed",
                   mutation="route nav.open_marker_list without keep_front_app")
    ev.check("1983/the-list-is-closed-again",
             body.get("marker_list_closed") is True and sorted(windows()) == sorted(before_windows),
             "the response says the list was closed and Logic's windows are the ones from before",
             f"closed={body.get('marker_list_closed')} windows={windows()}", None)
    ev.check("1983/focus-inside-logic-is-restored", body.get("ui_restored") is True,
             "Logic's focused window and element read as before the call",
             f"{body.get('ui_restored')} {body.get('ui_restore_reason')}", None)

    # 4. several matches
    exact = go({"name": ONE})
    ev.falsifiable("1983/an-exact-name-wins", arrived,
                   {"state": exact.get("state"), "bar": bar_of(exact.get("observed")), "want": BARS[ONE]},
                   {"state": "C", "bar": None, "want": BARS[ONE]},
                   "the marker with exactly that name is used although another name contains it",
                   mutation="drop the exact-name preference in goto_marker")
    at = playhead()
    several = go({"name": PREFIX})
    listed = several.get("ambiguous_marker_indices")
    ev.falsifiable("1983/several-matches-move-nothing",
                   lambda o: (o["error"] == "ambiguous_target_name" and o["names"] == sorted(BARS)
                              and o["before"] is not None and o["before"] == o["after"]),
                   {"error": several.get("error"), "before": at, "after": playhead(),
                    "names": sorted(m.get("name", "") for m in several.get("ambiguous_markers") or [])},
                   {"error": "ambiguous_target_name", "names": sorted(BARS), "before": "5.1.1.1",
                    "after": "9.1.1.1"},
                   "a name three markers contain is refused with all three and the playhead stays",
                   mutation="take the first match in goto_marker")

    # 5 and 6. cost, closed and open
    closed_cost = cost()
    window = open_list()
    held = go({"name": TWO}) if window else {}
    ev.check("1983/an-open-list-stays-open",
             window is not None and held.get("state") == "A" and "marker_list_closed" not in held
             and window in windows(),
             "a list that was already open is read and left alone",
             f"window={window!r} state={held.get('state')} windows={windows()}", None)
    ev.note("cost of reading the list (ms)", {"closed": closed_cost, "open": cost() if window else None})
    menu["list open"] = menu_states() if window else None
    ev.note("Navigate menu items enabled", menu)
    read = [s["enabled"]["openMarkerListMenuItem"] for case in menu.values() if case
            for name, s in case.items() if "enabled" in s]
    ev.check("1983/the-menu-state-was-read-in-every-case", len(read) == 6 and None not in read,
             "AXEnabled answered for Logic in front, behind and hidden, with the list closed and open",
             f"{menu}", None)
    if window:
        ev.restored("1983/marker-list-closed-by-the-harness", close_window(window), window)
finally:
    try:
        if created:
            if listed is None:
                listed = go({"name": PREFIX}).get("ambiguous_marker_indices") or []
            deleted = [(d.tool("logic_navigate", "delete_marker", {"index": i}) or {}).get("state")
                       for i in sorted(listed, reverse=True)]
            left = go({"name": PREFIX})
            ev.restored("1983/markers-removed",
                        left.get("error") == "element_not_found" and left.get("marker_count") == markers_before,
                        f"deleted={deleted} then goto_marker says {left.get('error')}, markers "
                        f"{markers_before} -> {left.get('marker_count')}")
    finally:
        d.close()

# 8. the harnesses this change edited, one at a time: each starts its own server
results = {}
for harness in HARNESSES:
    results[harness] = subprocess.run([sys.executable, os.path.join(HERE, harness), WT, HEAD],
                                      stdout=subprocess.DEVNULL).returncode
ev.check("1983/the-edited-harnesses-pass", all(code == 0 for code in results.values()),
         "1704, 543 and 549 each exit clean on rows their own refresh wrote", f"{results}", None)

out = ev.write()
print(out)
sys.exit(0 if E.is_clean(out) else 1)
