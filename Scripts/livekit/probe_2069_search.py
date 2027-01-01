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


def text_fields(it):
    """Every text field of the window with what identifies it apart from a label: role, subrole, identifier, the
    roles above it. Recorded, so that what the Browser exposes is known even when the search field is not found."""
    found, stack = [], [(it.window(), 0, ())]
    while stack:
        element, depth, path = stack.pop()
        role = it.get(element, "AXRole")
        if role in ("AXTextField", "AXSearchField"):
            found.append((element, dict(role=role, subrole=it.get(element, "AXSubrole"), value=it.get(element, "AXValue"),
                                        identifier=it.get(element, "AXIdentifier"), path="/".join(path + (role,)),
                                        frame=it.ax.frame(element))))
        elif role not in PRUNE and depth < 18:
            step = path + (f"{role}:{it.get(element, 'AXSubrole') or ''}:{it.get(element, 'AXIdentifier') or ''}",)
            stack.extend((child, depth + 1, step) for child in it.ax.children(element))
    return found


def search_fields(it):
    """The window's search fields, by subrole: no label of one language."""
    return [e for e, shape in text_fields(it) if shape["role"] == "AXSearchField" or shape["subrole"] == "AXSearchField"]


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


def measure(it, check):
    names = it.read_tracks()
    require(len(names) >= 2, names)
    it.bring(it.L.LOGIC_BUNDLE)
    button = it.pane("browsers")
    require(button is not None, "no Browser button in the control bar")
    before = [e for e, _ in text_fields(it)]
    hidden = it.get(button, "AXValue") != 1
    if hidden:
        it.ax.perform(button, "AXPress")
        end = time.monotonic() + 4
        while not [e for e, _ in text_fields(it) if e not in before] and time.monotonic() < end:
            time.sleep(.2)
        time.sleep(.5)
    held, shape = focus(it)
    fields = text_fields(it)
    print("after the Browser opened the focus was", shape, flush=True)
    it.note(browser_was_hidden=hidden, focus_after_browser=shape, focus_ancestry=ancestry(it, held),
            text_fields=[dict(new=e not in before, **row) for e, row in fields])
    for e, row in fields:
        print("text field:", "new" if e not in before else "old", row, flush=True)
    fresh = [e for e in search_fields(it) if e not in before] or search_fields(it)
    require(len(fresh) == 1, ("the Browser's search field is not one", len(fresh), hidden, shape))
    field = fresh[0]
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
        if search_fields(it).count(field) and it.get(field, "AXValue"):
            it.ax.set(field, "AXValue", "")
            time.sleep(.3)
            if it.get(field, "AXValue"):
                import Quartz as Q
                for down in (True, False):
                    Q.CGEventPost(Q.kCGHIDEventTap, Q.CGEventCreateKeyboardEvent(None, 51, down))
                time.sleep(.3)
            require(not it.get(field, "AXValue"), ("the letter was not removed", it.get(field, "AXValue")))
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
