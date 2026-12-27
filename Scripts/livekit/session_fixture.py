"""Build a disposable mixed Logic session. The caller owns folder and the Live server."""
import json
import shutil
import subprocess
import time
import traceback
from contextlib import contextmanager
from pathlib import Path

from probe_slot_kinds import owned, select_mode
from recipe_runner import FIXTURE

SHARE = ("New Track With Same Channel", "동일한 채널이 있는 새로운 트랙")
HIDE = ("Hide/Show Selected Tracks", "선택한 트랙 가리기/보기")


def _strips(live, area):
    return [e for e in live.ax.children(area) if live.get(e, "AXRole") == "AXLayoutItem"]


def _name(live, strip):
    fields = [e for e in live.ax.children(strip) if live.get(e, "AXRole") == "AXTextField"
              and live.L.matches(live.get(e, "AXDescription"), "mixerStripNameField")]
    return live.get(fields[0], "AXValue") if len(fields) == 1 else None


def _route_sample(live, phase, indices=None):
    area, = live.project_mixers(owned(live))
    rows = _strips(live, area)
    viewport = live.ax.frame(area)
    frames = [live.ax.frame(r) for r in rows]
    slots = []
    # Sample the end of the audio bank, Preview, instruments and Click.
    for i in (range(max(0, len(rows)-10), len(rows)) if indices is None else indices):
        if not 0 <= i < len(rows):
            continue
        buttons = [(live.get(e, "AXDescription"), live.get(e, "AXTitle"), live.get(e, "AXHelp"))
                   for e in live.ax.children(rows[i]) if live.get(e, "AXRole") == "AXButton"]
        slots.append(dict(index=i, name=_name(live, rows[i]), frame=frames[i], buttons=buttons))
    live.note(mixer_routes=dict(phase=phase, viewport=viewport, frames=frames, rows=slots))
    width = frames[0][2] if frames and frames[0] else None
    print("DIAG", phase, "viewport", viewport, "strip_width", width,
          "buttons", [(s["index"], [b[0] for b in s["buttons"]]) for s in slots], flush=True)
    return viewport, width, len(rows)


def prepare_mixer(live):
    """Expose routing labels on the private copy before taking any references."""
    _fit_strips(live)
    _expose_tail(live)


def _expose_tail(live, hit_test=None):
    # Like probe_2012_all_view, discover the bar by hit test. Logic can omit
    # it from AXChildren. Only write the project's own horizontal Mixer bar.
    window = owned(live)
    area, = live.project_mixers(window)
    frame = live.ax.frame(area)
    rows = _strips(live, area)
    tail = live.ax.frame(rows[-1]) if rows else None
    if not frame or not tail or tail[0]+tail[2] <= frame[0]+frame[2]:
        return
    if hit_test is None:
        import objc
        from Foundation import NSBundle
        api = {}
        objc.loadBundleFunctions(NSBundle.bundleWithPath_(live.L.HISERVICES), api,
                                 [("AXUIElementCopyElementAtPosition", b"i@ffo^@")])

        def hit_test(x, y):
            status, hit = api["AXUIElementCopyElementAtPosition"](live.app(), x, y, None)
            return hit if status == 0 else None

    x, y = frame[0]+frame[2]/2, frame[1]+frame[3]-7
    hit = hit_test(x, y)
    bar = hit
    path = []
    for _ in range(5):
        if bar is None or bar == window:
            break
        path.append(live.get(bar, "AXRole"))
        if path[-1] == "AXScrollBar":
            break
        bar = live.get(bar, "AXParent")
    parent = live.get(area, "AXParent")
    live.note(mixer_hit=dict(point=[x, y], roles=path, tail=tail, viewport=frame,
                             bar_frame=live.ax.frame(bar) if path and path[-1] == "AXScrollBar" else None))
    if (not path or path[-1] != "AXScrollBar" or bar is None or parent is None
            or live.get(bar, "AXOrientation") != "AXHorizontalOrientation"
            or live.get(bar, "AXWindow") != window or live.get(bar, "AXParent") != parent):
        return _scroll_outputs(live, window, area, parent)
    rect, value = live.ax.frame(bar), live.get(bar, "AXValue")
    if (rect and rect[0] <= x < rect[0]+rect[2] and rect[1] <= y < rect[1]+rect[3]
            and value is not None and 0 <= value < 1 and live.front() == "com.apple.logic10"
            and owned(live) == window and hit_test(x, y) == hit and live.ax.frame(area) == frame):
        status = live.ax.set(bar, "AXValue", 1.0)
        time.sleep(.5)
        live.note(mixer_scroll=dict(before=value, status=status, after=live.get(bar, "AXValue")))
        _route_sample(live, "right_edge")
        if live.get(bar, "AXValue") == 1:
            return
    _scroll_outputs(live, window, area, parent)


def _scroll_outputs(live, window, area, parent, *, bank="outputs"):
    """Use the embedded Mixer's View menu when Logic hides the native bar."""
    siblings = live.ax.children(parent) if parent is not None else None
    if not isinstance(siblings, list) or area not in siblings:
        return

    def children(e, role):
        return [c for c in live.ax.children(e) if live.get(c, "AXRole") == role]

    def buttons(group, depth):
        for child in live.ax.children(group):
            role = live.get(child, "AXRole")
            if role == "AXMenuButton":
                yield child
            elif depth and child != area and role not in ("AXLayoutItem", "AXMenu"):
                yield from buttons(child, depth-1)

    def labels(e):
        return [live.get(e, k) for k in ("AXTitle", "AXDescription", "AXHelp")]

    def held():
        # Avoid Apple Events while Logic is tracking a native menu.
        return (live.front() == "com.apple.logic10" and live.get(view, "AXWindow") == window
                and live.get(area, "AXParent") == parent and area in live.ax.children(parent)
                and view in buttons(parent, 6))

    controls = list(buttons(parent, 6))
    views = [b for b in controls if any(live.L.matches(t, "viewMenuBar") for t in labels(b))]
    evidence = [dict(labels=labels(b), enabled=live.get(b, "AXEnabled"),
                     same_window=live.get(b, "AXWindow") == window) for b in controls]
    live.note(mixer_view_buttons=evidence)
    print("DIAG mixer_view_buttons", evidence, flush=True)
    if len(views) != 1:
        return
    view, = views
    if owned(live) != window or not held() or not live.get(view, "AXEnabled") or children(view, "AXMenu"):
        return
    opened = live.ax.perform(view, "AXPress")
    for _ in range(20):
        if children(view, "AXMenu"):
            break
        time.sleep(.05)
    roots = children(view, "AXMenu")
    live.note(mixer_scroll_open=dict(status=opened, roots=len(roots)))
    if len(roots) != 1:
        return
    root, = roots

    def items(menu, key):
        rows = children(menu, "AXMenuItem")
        live.note(mixer_scroll_menu=dict(key=key, titles=[live.get(r, "AXTitle") for r in rows]))
        return [r for r in rows if live.L.matches(live.get(r, "AXTitle"), key)]

    try:
        branches = items(root, "mixerScrollToMenuItem")
        sub = children(branches[0], "AXMenu") if len(branches) == 1 else []
        key = {"audio": "mixerTypeFilterAudio", "master": "mixerTypeFilterMasterVCA",
               "outputs": "mixerScrollToOutputsMenuItem"}[bank]
        leaves = items(sub[0], key) if len(sub) == 1 else []
        if (len(leaves) != 1 or not live.get(leaves[0], "AXEnabled") or not held()
                or children(view, "AXMenu") != [root]):
            return
        status = live.ax.perform(leaves[0], "AXPress")
        live.note(mixer_scroll_outputs=dict(status=status, destination=key))
        time.sleep(.6)
    finally:
        if children(view, "AXMenu") == [root] and held():
            live.ax.perform(root, "AXCancel")
            time.sleep(.25)
        if children(view, "AXMenu"):
            raise RuntimeError("Mixer View menu did not close")
    owned(live)
    count = len(_strips(live, area))
    _route_sample(live, f"scroll_{bank}",
                  sorted(set(range(8)) | set(range(count-10, count))))
    return True


def _fit_strips(live):
    select_mode(live, "mixerPresentationAll")
    _route_sample(live, "original_layout")
    for key in ("listEditors", "inspector"):
        owned(live)
        pane = live.pane(key)
        if pane is not None and live.get(pane, "AXValue") == 1 and live.front() == "com.apple.logic10":
            live.ax.perform(pane, "AXPress")
            time.sleep(.6)
    select_mode(live, "mixerPresentationAll")
    frame, width, count = _route_sample(live, "expanded_layout")
    if not frame or not width or width * (count + 2) <= frame[2]:
        return

    def width_controls():
        area, = live.project_mixers(owned(live))
        parent = live.get(area, "AXParent")
        if parent is None:
            return None
        # LB-162: the only two anonymous radios on the Mixer's own toolbar.
        bars = [g for g in live.ax.children(parent) if live.get(g, "AXRole") == "AXGroup"
                and live.L.matches(live.get(g, "AXDescription"), "mixerNamedElement")]
        if len(bars) != 1:
            return None
        groups = [live.ax.children(g) for g in live.ax.children(bars[0]) if live.get(g, "AXRole") == "AXRadioGroup"]
        pairs = [pair for pair in groups if len(pair) == 2 and all(
            live.get(b, "AXRole") == "AXRadioButton" and not live.get(b, "AXDescription") for b in pair)]
        if len(pairs) != 1:
            return None
        values = [live.get(b, "AXValue") for b in pairs[0]]
        if values in ([1, 0], [0, 1]):
            return pairs[0], values.index(1)

    controls = width_controls()
    if not controls or live.front() != "com.apple.logic10":
        return
    pair, original = controls
    live.ax.perform(pair[1-original], "AXPress")
    time.sleep(.6)
    _, alternate, _ = _route_sample(live, "alternate_width")
    if not alternate or alternate >= width:
        current = width_controls()
        if current and current[1] != original and live.front() == "com.apple.logic10":
            live.ax.perform(current[0][original], "AXPress")
            time.sleep(.6)
            _route_sample(live, "restored_width")


def _filter_menu(live, button, hosts):
    """After a refused preview, read the menu without choosing any entry."""
    def menus():
        result = []
        for host in hosts:
            for child in live.ax.children(host):
                if live.get(child, "AXRole") == "AXMenu" and child not in result:
                    result.append(child)
        return result

    owned(live)
    if menus():
        return "menu already open"
    live.ax.perform(button, "AXPress")
    for _ in range(20):
        if menus():
            break
        time.sleep(.05)
    found = menus()
    if len(found) != 1:
        return f"observed {len(found)} menus"
    menu, = found
    try:
        read = live.ax.f["AXUIElementCopyAttributeValue"]
        return [(live.get(item, "AXTitle"), *read(item, "AXMenuItemMarkChar", None))
                for item in live.ax.children(menu)]
    finally:
        if menus() == [menu]:
            live.ax.perform(menu, "AXCancel")
            time.sleep(.25)
        if menus():
            raise RuntimeError("filter menu did not close")


def diagnose(live, phase, **details):
    """Read the actual project window independently, even on a failed command."""
    data = dict(phase=phase, **details)
    try:
        data["front"] = live.front()
        data["windows"] = [live.get(w, "AXTitle") for w in live.get(live.app(), "AXWindows") or []]
        window = owned(live)
        data.update(window=live.get(window, "AXTitle"), frame=live.ax.frame(window),
                    mixer_shown=live.read_mixer_visible())
        areas = list(live.project_mixers(window))
        data["areas"] = len(areas)
        if len(areas) == 1:
            area, = areas
            parent = live.get(area, "AXParent")
            bounds = live.ax.frame(parent) if parent is not None else None
            siblings = live.ax.children(parent) if parent is not None else []
            rows = _strips(live, area)
            selected = live.get(area, "AXSelectedChildren")
            data.update(strips=len(rows), mixer_frame=live.ax.frame(area), viewport=bounds,
                        highlighted=None if selected is None else [i for i, r in enumerate(rows) if r in selected],
                        scroll=[live.get(e, "AXValue") for e in siblings
                                if live.get(e, "AXRole") == "AXScrollBar"])
            names = [next((live.get(c, "AXValue") for c in live.ax.children(row)
                           if live.get(c, "AXRole") == "AXTextField"), None) for row in rows]
            data["unnamed"] = [i for i, n in enumerate(names) if not n]
            data["strip_names"] = names
            if data["mixer_frame"]:
                x, _, width, _ = data["mixer_frame"]
                frames = [live.ax.frame(r) for r in rows]
                data["no_frame"] = [i for i, f in enumerate(frames) if not f]
                data["outside"] = [i for i, f in enumerate(frames) if f and
                                   (f[0]+f[2] <= x or f[0] >= x+width)]
            # Match the toolbar groups the index writer checks, without
            # traversing thousands of unrelated strip controls.
            controls = [c for group in siblings if group != area
                        and live.get(group, "AXRole") == "AXGroup" for c in live.ax.children(group)]
            radios, filters, buttons, widths = [], [], [], []
            for c in controls:
                role = live.get(c, "AXRole")
                if role == "AXMenuButton":
                    buttons.append(c)
                elif role in ("AXRadioGroup", "AXGroup"):
                    members = live.ax.children(c)
                    roles = [live.get(m, "AXRole") for m in members]
                    if roles == ["AXRadioButton"] * 2:
                        widths.append([(live.get(m, "AXDescription"), live.get(m, "AXValue")) for m in members])
                    if roles == ["AXRadioButton"] * 3:
                        radios.append([(live.get(m, "AXDescription"), live.get(m, "AXValue")) for m in members])
                    if roles == ["AXCheckBox"] * 8:
                        filters.append([live.get(m, "AXValue") for m in members])
            data.update(mode_controls=radios, width_controls=widths, filters=filters,
                        menu_buttons=[live.get(b, "AXDescription") for b in buttons],
                        folded=bool(buttons and (not radios or not filters)) if radios or filters or buttons else None,
                        filters_folded=bool(buttons and not filters))
            if (phase == "unexpected" and "original view did not read" in details.get("error", "")
                    and len(buttons) == 1 and not filters and not live.get(buttons[0], "AXTitle")
                    and not live.get(buttons[0], "AXDescription") and data["front"] == "com.apple.logic10"):
                button, = buttons
                toolbar, = [g for g in siblings if g != area and live.get(g, "AXRole") == "AXGroup"
                            and button in live.ax.children(g) and live.L.matches(live.get(g, "AXDescription"), "mixerNamedElement")]
                data["filter_menu"] = _filter_menu(live, button, [button, toolbar, parent, area])
        headers = live.headers()
        data["headers"] = len(headers)
        data["collapsed"] = [i for i, h in enumerate(headers) for e in live.ax.children(h)
                             if live.get(e, "AXRole") == "AXDisclosureTriangle" and live.get(e, "AXValue") == 0]
        data["header_names"] = live.read_tracks()
        data["selected"] = live.read_tracks_selected()
    except TimeoutError:
        raise
    except Exception as error:
        data["read_error"] = repr(error)
    live.note(selection_diagnostic=data)
    print("DIAG", json.dumps(data, default=str, ensure_ascii=False), flush=True)


def unexpected(live, exc):
    frame = traceback.extract_tb(exc.__traceback__)[-1]
    message = f"{Path(frame.filename).name}:{frame.lineno} {exc!r}"
    if not isinstance(exc, TimeoutError) and not getattr(exc, "_window_recorded", False):
        exc._window_recorded = True
        diagnose(live, "unexpected", error=message)
    return message


@contextmanager
def report_window(live):
    # Capture before mixer_for_read restores the borrowed pane.
    try:
        yield
    except Exception as exc:
        unexpected(live, exc)
        raise


def _target(live, name):
    area, = live.project_mixers(owned(live))
    strip, = [row for row in _strips(live, area) if _name(live, row) == name]
    return area, strip


def select_track(live, name, *, flat=False):
    names = live.read_tracks()
    index, = [i for i, n in enumerate(names) if n == name]
    owned(live)
    if flat and live.read_tracks_selected() != [index]:
        # The index writer requires Tracks. All may interleave Preview and Click.
        diagnose(live, "before_view_change", target=index)
        select_mode(live, "mixerPresentationTracks")
        diagnose(live, "before_tracks_select", target=index)
        if live.read_tracks() != names:
            raise RuntimeError("rail changed in Tracks view")
        owned(live)
        with (live.out / "server.stderr").open("rb") as log:
            log.seek(0, 2)
            reply, refused = live.call("tracks.select", dict(index=index))
            attempts = [line for line in log.read().decode(errors="replace").splitlines()
                        if "track_select_ax " in line]
        diagnose(live, "after_tracks_select", target=index, ax_attempts=attempts,
                 refused=refused, error=reply.get("error"))
        owned(live)
        select_mode(live, "mixerPresentationAll")

    # All is required for routing. Shared channels also invalidate ordinal mapping.
    # Only the disposable project's unique target may be selected directly.
    area, strip = _target(live, name)

    def settled():
        return (live.read_tracks_selected() == [index]
                and list(live.get(area, "AXSelectedChildren") or []) == [strip])

    if not settled():
        diagnose(live, "before_direct_selection", target=index)
        window = owned(live)
        if (live.front() != "com.apple.logic10" or live.get(window, "AXSheets")
                or live.read_tracks() != names or _target(live, name) != (area, strip)):
            raise RuntimeError("selection target changed")
        if live.ax.set(area, "AXSelectedChildren", [strip]) != 0:
            raise RuntimeError(f"Mixer refused selection of {name}")
        time.sleep(.25)
    if live.read_tracks() != names or _target(live, name) != (area, strip) or not settled():
        raise RuntimeError(f"could not isolate {name}")
    return index


def _verify_share(live, before, expected, first):
    """Check the one added header and every field of the original Mixer."""
    full = live.read_tracks()
    after = live.strips()
    live.note(shared_track=dict(first=first, expected=expected, headers=full, before=before, after=after))
    if full != expected:
        print("DIAG shared headers", full, "expected", expected, flush=True)
        # The first read can precede the new header. Never press Share twice.
        if full != expected[:first+1] + expected[first+2:]:
            raise RuntimeError("shared header order differs")
        full = live.read_tracks()
        live.note(shared_headers_settled=full)
        if full != expected:
            raise RuntimeError("shared header did not appear in order")
    if before == after:
        return full
    if [r["name"] for r in before] != [r["name"] for r in after]:
        raise RuntimeError("shared track changed Mixer strip count, names or order")
    changes = {i: {k: [a.get(k), b.get(k)] for k in a.keys() | b.keys()
                   if k not in a or k not in b or a[k] != b[k]}
               for i, (a, b) in enumerate(zip(before, after)) if a != b}
    print("DIAG shared strip changes", changes, flush=True)
    _route_sample(live, "after_share", changes)
    window = owned(live)
    area, = live.project_mixers(window)
    rows = _strips(live, area)
    frame = live.ax.frame(area)
    if not frame or len(rows) != len(before):
        raise RuntimeError("shared strip population unavailable")
    first_rect = live.ax.frame(rows[0])
    # Outputs can leave the final stack beyond the right edge as well as
    # clipping the audio bank on the left. Compare each in its own view.
    banks = {"audio": [], "master": []}
    for i in changes:
        rect = live.ax.frame(rows[i])
        if rect and rect[0] + rect[2] <= frame[0]:
            banks["audio"].append(i)
        elif rect and rect[0] >= frame[0] + frame[2]:
            banks["master"].append(i)
        else:
            raise RuntimeError(f"shared track changed drawn strip {i}: {changes[i]}")

    # Master/VCA can stop at Master, leaving a folder strip beyond the
    # right edge. Its missing automation group says nothing about Share.
    unread = {}

    def clipped_stack_mode(i, rect, seen):
        name = before[i]["name"]
        return (rect and rect[0] >= frame[0] + frame[2]
                and name in ("Session Inner", "Session Outer") and name != expected[first]
                and expected.count(name) == 1 and before[i].get("automation") is not None
                and seen == {k: v for k, v in before[i].items() if k != "automation"})

    parent = live.get(area, "AXParent")
    try:
        for bank, indices in banks.items():
            if not indices:
                continue
            if not _scroll_outputs(live, window, area, parent, bank=bank):
                raise RuntimeError(f"could not expose {bank} strip differences")
            if _strips(live, area) != rows:
                raise RuntimeError("shared strip identities changed during exposure")
            for i in indices:
                rect = live.ax.frame(rows[i])
                seen = live.strip(rows[i])
                live.note(shared_exposed=dict(index=i, bank=bank, frame=rect, strip=seen))
                if seen == after[i] and clipped_stack_mode(i, rect, seen):
                    unread[i] = dict(name=seen["name"], field="automation", reason="outside Mixer after Master/VCA")
                    continue
                if not rect or not frame[0] <= rect[0] <= frame[0]+frame[2]-rect[2]:
                    raise RuntimeError(f"strip {i} still clipped in {bank}: {rect} within {frame}, saw {seen}")
                if seen != before[i]:
                    raise RuntimeError(f"shared strip {i} differs in view: {seen}")
    finally:
        if not _scroll_outputs(live, window, area, parent) or _strips(live, area) != rows:
            raise RuntimeError("could not restore Mixer Outputs")
    restored = live.strips()
    live.note(shared_restored=restored, shared_origin_before=first_rect, shared_origin_after=live.ax.frame(rows[0]))
    if unread:
        live.note(shared_unread=unread)
        print("DIAG shared_unread", unread, flush=True)
    if len(restored) != len(before) or live.read_tracks() != expected:
        raise RuntimeError("shared strip or header changed on return to Outputs")
    for i, seen in enumerate(restored):
        if seen != before[i] and not (i in unread and clipped_stack_mode(i, live.ax.frame(rows[i]), seen)):
            raise RuntimeError(f"shared strip {i} changed on return to Outputs: {seen}")
    return full


def _return_bus(live, reply, label, parallel):
    strips = live.strips()
    receivers = [s for s in strips if s["name"] == label]
    senders = [s for s in strips if s["name"] == parallel]
    route = receivers[0]["input"] if len(receivers) == 1 else None
    if (reply.get("state") == "A" and reply.get("verified") is True and reply.get("outcome") == "created"
            and route and route.get("kind") == "bus" and len(senders) == 1
            and [s[0] for s in senders[0]["sends"]].count(route) == 1):
        return route["number"]
    evidence = dict(expected=label, senders=senders, inputs=[
        (s["name"], s.get("input")) for s in strips if (s.get("input") or {}).get("kind") == "bus"])
    live.note(return_readback=evidence)
    print("DIAG return_readback", evidence, flush=True)
    why = reply.get("landing_failure") or reply.get("hint") or "return and send disagree"
    raise RuntimeError(f"{label} creation state {reply.get('state')}: {why}")


def make(live, folder, *, tracks=32):
    """Return (closed project Path, JSON-compatible inventory). Indices are zero-based."""
    folder = Path(folder).resolve()
    folder.mkdir(parents=True, exist_ok=True)
    seed, flat, routed, project = [folder / (name + ".logicx") for name in
                                   ("Seed", "Flat", "Returns", "Session")]
    if live.osa("get count of documents") != "0" or any(p.exists() for p in (seed, flat, routed, project)):
        raise RuntimeError("need Logic with no documents and fresh fixture paths")
    if not live.server:
        live.start()

    def call(op, **params):
        if live.pinned_document:
            owned(live)
        elif live.osa("get count of documents") != "0":
            raise RuntimeError("closed-project edit requires an empty workspace")
        front, start = live.front(), time.monotonic()
        tool, command = op.split(".")
        result = live.send("tools/call", {"name": "logic_" + tool, "arguments": {
            "command": command, "params": params}}, limit=180)["result"]
        report, refused = live.record_reply(op, params, front, start, result)
        if refused or report.get("success") is False:
            if report.get("error") == "routing_dependency_unknown" and live.pinned_document:
                missing = report.get("strips") or []
                print("DIAG unread", missing, flush=True)
                _route_sample(live, "unread_routes", [s["strip_index"] for s in missing
                              if isinstance(s, dict) and isinstance(s.get("strip_index"), int)])
            raise RuntimeError(f"{op} failed: {report.get('error')} {report.get('hint')}")
        return report

    def rows(path):
        # Colour-only planning leaves the names, order and nesting intact.
        return call("project.organize_plan", path=str(path), steps=["color"])["result"]

    def edit(src, dest, edits):
        reply = call("project.offline_edit", source=str(src), destination=str(dest),
                     edits=edits, confirmed=True)
        if reply.get("success") is not True or not dest.is_dir():
            raise RuntimeError("closed-project edit did not produce a verified copy")
        return rows(dest)

    def open_copy(path):
        live.held = None
        live.copy = path
        subprocess.run(["open", "-b", "com.apple.logic10", str(path)], check=True, timeout=20)
        live.bring("com.apple.logic10")
        live.pinned_document = str(path)
        live.ready()
        owned(live)

    def close_copy():
        live.osa(f"close (every document whose path is {json.dumps(str(live.copy))}) saving no")
        if live.osa("get count of documents") != "0":
            raise RuntimeError("fixture did not close")
        live.held = live.pinned_document = None

    def menu(*titles):
        owned(live)
        bar = live.get(live.app(), "AXMenuBar")
        track, = [e for e in live.ax.children(bar) if live.L.matches(live.get(e, "AXTitle"), "trackMenuBar")]
        item, = [e for e, _ in live.ax.walk(track, 6) if live.get(e, "AXRole") == "AXMenuItem"
                 and live.get(e, "AXTitle") in titles and live.get(e, "AXEnabled")]
        live.ax.perform(item, "AXPress")
        time.sleep(.5)
        owned(live)

    live.pinned_document = None
    shutil.copytree(FIXTURE, seed)
    initial = rows(seed)
    # Two folder headers and one shared-channel track are added below.
    count = tracks - len(initial) - 3
    if count < 12 or not initial or any(r["depth"] for r in initial):
        raise RuntimeError("need a flat seed and room for twelve new audio tracks")
    # Explicit names avoid translated default channel names on reopening and
    # give the flat intermediate project a locale-independent, non-sorted order.
    originals = [r["channel"] for r in initial]
    if not all(originals) or len(set(originals)) != len(originals):
        raise RuntimeError("seed tracks must have distinct channels")
    anchor = next(c for c in originals if c.startswith(("Audio ", "Inst ")))
    names = [f"Session {i:03}" for i in range(1, count+1)]
    renames = [dict(field="track_name", channel=c, value=f"Seed {len(initial)-i:03}")
               for i, c in enumerate(originals)]
    population = edit(seed, flat, renames + [dict(field="track_create", value="audio", after=anchor, name=n)
                                             for n in reversed(names)])
    if len(population) != tracks-3 or any(sum(r["name"] == n for r in population) != 1 for n in names):
        raise RuntimeError("unexpected offline track population")
    source, peer, parallel, wrong, shared, *rest = names
    hidden = rest[:2]
    duplicate = "Session Twin"
    members = rest[2:5]
    twins = rest[5:7]
    shutil.copytree(flat, routed)
    buses = []
    returns = ["Session Room", "Session Delay"]
    try:
        open_copy(routed)
        with live.mixer_for_read(), report_window(live):
            prepare_mixer(live)
            # The editor cannot create an Aux by assigning a send to an unused bus.
            for label in returns:
                params = dict(track=select_track(live, parallel, flat=not buses), via="send", name=label, level_db="-12.0")
                # Tracks → All can scroll back to the selected channel.
                _expose_tail(live)
                _route_sample(live, "before_aux_preview")
                if live.read_tracks_selected() != [params["track"]]:
                    raise RuntimeError("track selection changed while exposing routing controls")
                preview = call("mixer.ensure_aux_bus_verified", **params)
                if preview.get("will_create_aux") is not True or preview.get("outcome") != "preview":
                    raise RuntimeError("return is not a new allocation")
                reply = call("mixer.ensure_aux_bus_verified", **params, confirmed=True, allow_create_aux=True,
                             confirmed_plan_hash=preview["confirmed_plan_hash"], idempotency_key=preview["idempotency_key"])
                buses.append(_return_bus(live, reply, label, parallel))
        owned(live)
        live.save_rail(force=True)
    except Exception as exc:
        unexpected(live, exc)
        raise
    finally:
        close_copy()

    channels = {r["name"]: r["channel"] for r in rows(routed) if r["name"] in names}
    if set(channels) != set(names) or len(set(channels.values())) != count or None in channels.values():
        raise RuntimeError("audio channel identity changed")
    edits = [dict(field="output", channel=channels[wrong], value=f"Bus {buses[0]}"),
             dict(field="send_add", channel=channels[twins[0]], value=buses[1], level_db=-12),
             *[dict(field="track_name", channel=channels[n], value=duplicate) for n in twins],
             dict(field="track_stack", value="Session Outer", members=[channels[n] for n in members]),
             dict(field="track_stack", value="Session Inner", members=[channels[n] for n in members[:2]])]
    arranged = edit(routed, project, edits)
    if len(arranged) != tracks-1 or sum(r["depth"] == 2 for r in arranged if r["name"] in members) != 2:
        raise RuntimeError("nested stack was not saved")
    try:
        open_copy(project)
        with live.mixer_for_read(), report_window(live):
            prepare_mixer(live)
            for name in ("Session Outer", "Session Inner"):
                header = live.headers()[live.read_tracks().index(name)]
                tri, = [e for e in live.ax.children(header) if live.get(e, "AXRole") == "AXDisclosureTriangle"]
                if live.get(tri, "AXValue") == 0:
                    live.ax.perform(tri, "AXPress")
                    time.sleep(.5)
            first = select_track(live, shared)
            before = live.strips()
            menu(*SHARE)
            expected = [r["name"] for r in arranged]
            expected.insert(first+1, shared)
            if len(expected) != tracks or expected.count(duplicate) != 2 or expected[first] != shared:
                raise RuntimeError("invalid shared track inventory")
            full = _verify_share(live, before, expected, first)
            for name in hidden:
                index = select_track(live, name)
                expected = live.read_tracks()
                expected.pop(index)
                menu(*HIDE)
                if live.read_tracks() != expected:
                    raise RuntimeError(f"could not hide only {name}")
            select_track(live, source)
            strips = live.strips()
            by_name = {n: [s for s in strips if s["name"] == n] for n in (source, peer, parallel, wrong)}
            src, other, sender, bad = (v[0] for v in by_name.values() if len(v) == 1)
            routes = [dict(kind="bus", number=b) for b in buses]
            destinations = [send[0] for send in sender["sends"]]
            if (src["output"] != dict(kind="stereo_output") or src["sends"] or other["output"] != src["output"]
                    or bad["output"] != routes[0] or len(destinations) != 2 or buses[0] == buses[1]
                    or any(destinations.count(r) != 1 for r in routes)):
                raise RuntimeError("unexpected source, output or parallel sends")
            for label, route in zip(returns, routes):
                receiver, = [s for s in strips if s["input"] == route]
                if receiver["name"] != label or label in full:
                    raise RuntimeError(f"{label} is not a mixer-only return")
            occupied = [r for s in strips for r in [s["input"], s["output"], *[x[0] for x in s["sends"]]]]
            missing = next(b for b in range(7, 257) if dict(kind="bus", number=b) not in occupied)
            visible = live.read_tracks()
            if visible != [n for n in full if n not in hidden]:
                raise RuntimeError("hidden headers differ from the requested pair")
        owned(live)
        live.save_rail(force=True)
    except Exception as exc:
        unexpected(live, exc)
        raise
    finally:
        close_copy()
    saved = rows(project)
    if (len(saved) != tracks or [r for i, r in enumerate(saved) if i != first+1] != arranged
            or saved[first]["channel"] != channels[shared]
            or saved[first+1]["channel"] != channels[shared] or [r["name"] for r in saved] != full):
        raise RuntimeError("saved shared channel or track inventory differs")
    info = dict(tracks=tracks, rows=saved, visible=visible, hidden=hidden, duplicate=duplicate,
                stacks=["Session Outer", "Session Inner"], shared_indices=[first, first+1],
                source=source, peer=peer, parallel=parallel, buses=buses, missing_bus=missing,
                shared_channel=channels[shared], returns=dict(zip(returns, buses)), strips=strips,
                wrong_route=dict(track=wrong, actual=routes[0], expected=src["output"]),
                missing_subgroup=dict(track=source, bus=missing), flat=str(flat),
                flat_names=[r["name"] for r in population])
    live.note(session_fixture=info)
    return project, info
