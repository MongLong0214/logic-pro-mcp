#!/usr/bin/env python3
"""#2069: a project shown with Logic's Browser has the keyboard focus in the Browser's empty search field. Reads
have to answer past it, and select and rename have to act, moving the focus out of the field first; with a letter
typed into the field they refuse and the letter stays. Run inside logic-run.sh, in Korean and in English."""
import json
import time

from probe_299 import independent, require, run

READ = dict(domains=["tracks"], allow_ui_navigation=False)
# A table's rows are never walked: the Browser's file table is large (#1565).
PRUNE = {"AXTable", "AXOutline", "AXBrowser", "AXRow", "AXCell"}


def ancestry(it, element, steps=10):
    rows = []
    while element is not None and len(rows) < steps:
        rows.append({k: it.get(element, k) for k in ("AXRole", "AXSubrole", "AXIdentifier", "AXValue")})
        element = it.get(element, "AXParent")
    return rows


def focus(it):
    element = it.get(it.app(), "AXFocusedUIElement")
    if element is None:
        return None, (None, None, None)
    return element, (it.get(element, "AXRole"), it.get(element, "AXSubrole"), it.get(element, "AXValue"))


def into(it, field):
    """Put the focus into the search field, as the project's opening does, and say how it got there."""
    element, _ = focus(it)
    if element != field:
        it.ax.set(field, "AXFocused", True)
        end = time.monotonic() + 1.5
        while focus(it)[0] != field and time.monotonic() < end:
            time.sleep(.05)
    element, shape = focus(it)
    require(element == field, ("the search field did not take the focus", shape))
    return shape


def tracks_resource(it):
    """logic://tracks as a client reads it: no refresh asked first (the runner's `resource` asks for one)."""
    reply = it.send("resources/read", {"uri": "logic://tracks"})
    body = json.loads(reply["result"]["contents"][0]["text"])
    it.note(resource="logic://tracks", body={k: v for k, v in body.items() if k != "data"},
            names=[row.get("name") for row in body.get("data", [])])
    return body


def post_letter(it):
    import Quartz as Q
    for down in (True, False):
        event = Q.CGEventCreateKeyboardEvent(None, 40, down)
        Q.CGEventKeyboardSetUnicodeString(event, 1, "k")
        Q.CGEventPost(Q.kCGHIDEventTap, event)
    time.sleep(.5)


def census(it, root, limit=400):
    """The elements under `root`, breadth first, without the rows of a table or the strips of a layout area."""
    rows, queue = [], [(root, 0, "")]
    while queue and len(rows) < limit:
        element, depth, path = queue.pop(0)
        role = it.get(element, "AXRole")
        row = dict(path=f"{path}/{role}", subrole=it.get(element, "AXSubrole"), identifier=it.get(element, "AXIdentifier"),
                   title=it.get(element, "AXTitle"), description=it.get(element, "AXDescription"),
                   value=str(it.get(element, "AXValue"))[:40], frame=it.ax.frame(element))
        rows.append((element, role, row))
        if role not in PRUNE | {"AXLayoutArea"} and depth < 10:
            queue.extend((child, depth + 1, row["path"]) for child in it.ax.children(element))
    return rows


def is_search(role, row):
    return role == "AXSearchField" or (role == "AXTextField" and row["subrole"] == "AXSearchField")


def measure(it, check):
    names = it.read_tracks()
    require(len(names) >= 2, names)
    it.bring(it.L.LOGIC_BUNDLE)
    button = it.pane("browsers")
    require(button is not None, "no Browser button in the control bar")
    hidden = it.get(button, "AXValue") != 1
    if hidden:
        it.ax.perform(button, "AXPress")
        end = time.monotonic() + 3
        while it.get(button, "AXValue") != 1 and time.monotonic() < end:
            time.sleep(.1)
        time.sleep(1)
    held, shape = focus(it)
    print("after the Browser opened the focus was", shape, flush=True)
    it.note(browser_was_hidden=hidden, focus_after_browser=shape, focus_ancestry=ancestry(it, held))
    # The Browser is found from what took the focus when it opened: the window's child that holds it.
    chain, element = [], held
    while element is not None and it.get(element, "AXRole") not in ("AXWindow", "AXApplication"):
        chain.append(element)
        element = it.get(element, "AXParent")
    require(chain, ("nothing in the window took the focus when the Browser opened", shape))
    pane, span = chain[-1], it.ax.frame(held)

    def pane_rows():
        rows = census(it, pane)
        return rows, [(e, role, row) for e, role, row in rows if is_search(role, row)]

    rows, found = pane_rows()
    tabs = [(e, row) for e, role, row in rows if role == "AXRadioButton"
            and span and row["frame"] and abs(row["frame"][0] - span[0]) < span[2]]
    home = next((e for e, row in tabs if row["value"] == "1"), None)
    tab = None
    for e, row in tabs:
        if found:
            break
        it.ax.perform(e, "AXPress")
        end = time.monotonic() + 2
        while not found and time.monotonic() < end:
            time.sleep(.2)
            rows, found = pane_rows()
        tab = row if found else None
    shown = [row for e, role, row in rows if span and row["frame"] and abs(row["frame"][0] - span[0]) < span[2]]
    it.note(browser_tabs=[row for _, row in tabs], browser_tab=tab, browser_census=shown)
    for row in shown:
        print("browser:", row, flush=True)
    print("search field after tab", tab, ":", [row for _, _, row in found], flush=True)
    require(len(found) == 1, ("the Browser's search field is not one", len(found), hidden, shape, len(tabs)))
    field = found[0][0]
    try:
        shape = into(it, field)
        print("focus:", shape, flush=True)
        check("the empty search field holds the focus", shape[:2] == ("AXTextField", "AXSearchField") and shape[2] == "",
              shape)
        with independent(it, "tracks, regions and inspect read past the empty search field"):
            # Past the resource's live bound (5 s), logic://tracks is what the background loop read meanwhile.
            time.sleep(6)
            body = tracks_resource(it)
            rows = body.get("data", [])
            print("logic://tracks:", body.get("source"), body.get("readable"), [r.get("name") for r in rows], flush=True)
            read, refused = it.call("project.inspect_session", READ)
            regions = it.send("resources/read", {"uri": "logic://tracks/0/regions"})
            regions_text = json.dumps(regions, ensure_ascii=False)
            print("inspect:", {k: read.get(k) for k in ("error", "hint", "navigation_performed")}, flush=True)
            check("tracks, regions and inspect read past the empty search field",
                  body.get("source") == "ax_live" and body.get("readable") is True
                  and [r.get("name") for r in rows] == names and not any(r.get("placeholder") for r in rows)
                  and not refused and "unsafe_focus_for_synthetic_key" not in regions_text,
                  (body.get("source"), body.get("readable"), read, regions_text[:300]))
        with independent(it, "the reads leave the search field focused"):
            check("the reads leave the search field focused", focus(it)[0] == field, focus(it)[1])

        with independent(it, "select leaves the empty search field and selects"):
            into(it, field)
            selected, refused = it.call("tracks.select", {"index": 1})
            now = focus(it)[1]
            print("select:", refused, selected.get("state"), selected.get("error"), "focus", now, flush=True)
            check("select leaves the empty search field and selects",
                  not refused and selected.get("state", "A") == "A" and it.read_tracks_selected() == [1]
                  and now[1] != "AXSearchField", (selected, now))

        with independent(it, "rename and rename back act from the empty search field"):
            renamed = f"{names[1]} S"
            into(it, field)
            reply, refused = it.call("tracks.rename", {"index": 1, "name": renamed})
            print("rename:", refused, reply.get("state"), reply.get("error"), flush=True)
            first = it.read_tracks()
            into(it, field)
            back, refused_back = it.call("tracks.rename", {"index": 1, "name": names[1]})
            print("rename back:", refused_back, back.get("state"), back.get("error"), flush=True)
            check("rename and rename back act from the empty search field",
                  not refused and first[1] == renamed and not refused_back and it.read_tracks() == names,
                  (reply, first, back, it.read_tracks()))

        # Typed text stays Logic's: select and rename refuse, and the letter is still there.
        into(it, field)
        post_letter(it)
        typed = focus(it)
        require(typed[0] == field and typed[1][2], ("no letter reached the search field", typed[1]))
        selection = it.read_tracks_selected()
        select_typed, select_refused = it.call("tracks.select", {"index": 0})
        rename_typed, rename_refused = it.call("tracks.rename", {"index": 0, "name": f"{names[0]} S"})
        print("typed:", typed[1], select_typed.get("error"), rename_typed.get("error"), flush=True)
        check("text in the search field refuses select and rename",
              select_refused and select_typed.get("error") == "unsafe_focus_for_synthetic_key" and rename_refused
              and it.read_tracks_selected() == selection and it.read_tracks() == names,
              (select_typed, rename_typed, it.read_tracks()))
        check("the typed letter stays", focus(it)[0] == field and focus(it)[1][2] == typed[1][2],
              (focus(it)[1], typed[1]))
    finally:
        if it.get(field, "AXValue"):
            it.ax.set(field, "AXValue", "")
            time.sleep(.3)
            if it.get(field, "AXValue"):
                import Quartz as Q
                for down in (True, False):
                    Q.CGEventPost(Q.kCGHIDEventTap, Q.CGEventCreateKeyboardEvent(None, 51, down))
                time.sleep(.3)
            require(not it.get(field, "AXValue"), ("the letter was not removed", it.get(field, "AXValue")))
        if home is not None and tab is not None:
            it.ax.perform(home, "AXPress")
        if hidden and it.get(button, "AXValue") == 1:
            it.ax.perform(button, "AXPress")


if __name__ == "__main__":
    raise SystemExit(run(["the empty search field holds the focus",
                          "tracks, regions and inspect read past the empty search field",
                          "the reads leave the search field focused",
                          "select leaves the empty search field and selects",
                          "rename and rename back act from the empty search field",
                          "text in the search field refuses select and rename",
                          "the typed letter stays"], measure, timeout=300))
