"""Use a private copy of a closed session_build cache."""
import json
import shutil
import hashlib
import time
import traceback
from contextlib import contextmanager, nullcontext
from pathlib import Path

from probe_slot_kinds import owned, modes, require
from recipe_runner import sha256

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
    # Selecting a header can leave the first bank unpainted. Expose both
    # ends on the disposable copy before asking for a passive snapshot.
    window = owned(live)
    area, = live.project_mixers(window)
    rows = _strips(live, area)
    frame = live.ax.frame(area)
    first = live.ax.frame(rows[0]) if rows else None
    if frame and first and first[0] < frame[0]:
        _scroll_outputs(live, window, area, live.get(area, "AXParent"), "mixerTypeFilterAudio")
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
        live.note(mixer_scroll=dict(before=value, status=status, after=live.get(bar, "AXValue")))

        if live.get(bar, "AXValue") == 1:
            return
    _scroll_outputs(live, window, area, parent)


def _scroll_outputs(live, window, area, parent, key="mixerScrollToOutputsMenuItem"):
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
        leaves = items(sub[0], key) if len(sub) == 1 else []
        if (len(leaves) != 1 or not live.get(leaves[0], "AXEnabled") or not held()
                or children(view, "AXMenu") != [root]):
            return
        status = live.ax.perform(leaves[0], "AXPress")
        live.note(mixer_scroll_outputs=dict(status=status, destination=key))
        wait_for(lambda: not children(view, "AXMenu"), "Mixer View menu")
    finally:
        if children(view, "AXMenu") == [root] and held():
            live.ax.perform(root, "AXCancel")
            wait_for(lambda: not children(view, "AXMenu"), "Mixer View dismissal")
    owned(live)
    return True


def _fit_strips(live):
    select_mode(live, "mixerPresentationAll")
    _route_sample(live, "original_layout")
    for key in ("listEditors", "inspector"):
        owned(live)
        pane = live.pane(key)
        if pane is not None and live.get(pane, "AXValue") == 1 and live.front() == "com.apple.logic10":
            live.ax.perform(pane, "AXPress")
            wait_for(lambda: live.get(live.pane(key), "AXValue") == 0, key)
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
    wait_for(lambda: live.get(pair[1-original], "AXValue") == 1, "Mixer strip width")
    _, alternate, _ = _route_sample(live, "alternate_width")
    if not alternate or alternate >= width:
        current = width_controls()
        if current and current[1] != original and live.front() == "com.apple.logic10":
            live.ax.perform(current[0][original], "AXPress")
            wait_for(lambda: live.get(current[0][original], "AXValue") == 1, "original strip width")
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
            wait_for(lambda: not menus(), "filter dismissal")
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


DEFAULT = Path.home() / ".hermes/cache/logic-cto/astra/session-fx"


def wait_for(predicate, what):
    limit = time.monotonic() + 5
    while not predicate():
        if time.monotonic() >= limit:
            raise RuntimeError(f"{what} did not settle")
        time.sleep(.05)


def select_mode(live, key):
    current, controls = modes(live)
    if current != key:
        live.ax.perform(controls[key], "AXPress")
        wait_for(lambda: modes(live)[0] == key, key)


def set_mixer(live, visible):
    owned(live)

    def confirmed():
        button = live.pane("mixer")
        return button is not None and live.get(button, "AXValue") == visible

    if not confirmed():
        reply, refused = live.call("navigate.toggle_view", dict(view="mixer", visible=visible))
        if refused:
            raise RuntimeError(f"Mixer visibility: {reply}")
        wait_for(confirmed, "Mixer pane button")
    owned(live)


def reveal_headers(it, saved, *, show=True):
    def switches():
        return [it.get(e, "AXValue") for e, _ in it.ax.walk(it.window(), 12)
                if it.get(e, "AXRole") == "AXCheckBox"
                and it.L.matches((it.get(e, "AXDescription") or "").split("   ")[0], "trackHiddenViewControl")]

    owned(it)
    require(switches() == [int(not show)], "unexpected initial hidden view switch")
    bar = it.get(it.app(), "AXMenuBar")
    track, = [e for e in it.ax.children(bar) if it.L.matches(it.get(e, "AXTitle"), "trackMenuBar")]
    leaf, = [e for menu in it.ax.children(track) for e in it.ax.children(menu)
             if it.get(e, "AXRole") == "AXMenuItem" and it.L.matches(it.get(e, "AXTitle"), "toggleHideViewMenuItem")]
    require(it.get(it.app(), "AXFocusedWindow") == it.window() and it.get(leaf, "AXEnabled") == 1,
            "Toggle Hide View unavailable")
    status = it.ax.perform(leaf, "AXPress")
    end = time.monotonic() + 5
    while True:
        tracks = it.read_tracks()
        if tracks == saved or time.monotonic() >= end:
            values = switches()
            it.note(hidden_view=dict(press_status=status, switches=values, headers=tracks))
            if tracks == saved and values == [int(show)]:
                return tracks
            if time.monotonic() >= end:
                raise RuntimeError(f"Toggle Hide View AXPress={status}, switches={values}, headers={tracks}")
        time.sleep(.12)


def header_visible(live, index):
    rows = live.headers()
    if not 0 <= index < len(rows):
        return False
    row = rows[index]
    rail = live.get(row, "AXParent")
    viewport = live.get(rail, "AXParent") if rail is not None else None
    if viewport is None or live.get(viewport, "AXRole") != "AXScrollArea":
        return False
    rect, bounds = live.ax.frame(row), live.ax.frame(viewport)
    if not rect or not bounds:
        return False
    x, y, w, h = rect
    left, top, width, height = bounds
    return w > 0 and h > 0 and left <= x and top <= y and x+w <= left+width and y+h <= top+height


@contextmanager
def rail_access(live, index=None):
    owned(live)
    button = live.pane("mixer")
    value = live.get(button, "AXValue") if button is not None else None
    if value not in (0, 1):
        raise RuntimeError("unreadable Mixer pane button")
    restore = value == 1 and (index is None or not header_visible(live, index))
    if restore:
        set_mixer(live, False)
    try:
        yield
    finally:
        if restore:
            set_mixer(live, True)


def select_track(live, name, *, rail_only=False):
    owned(live)
    if rail_only:
        set_mixer(live, False)
    names = live.read_tracks()
    index, = [i for i, n in enumerate(names) if n == name]
    with nullcontext() if rail_only else rail_access(live, index):
        if not rail_only and live.read_mixer_visible():
            select_mode(live, "mixerPresentationTracks")
        if live.read_tracks() != names:
            raise RuntimeError("rail changed before selection")
        if live.read_tracks_selected() != [index]:
            reply, refused = live.call("tracks.select", dict(index=index))
            if refused:
                raise RuntimeError(f"tracks.select {name}: {reply}")
    if not rail_only:
        select_mode(live, "mixerPresentationAll")
    wait_for(lambda: live.read_tracks_selected() == [index], f"selection of {name}")
    owned(live)
    if live.read_tracks() != names:
        raise RuntimeError("rail changed during selection")
    return index


def digest(project):
    return sha256(project / "Alternatives/000/ProjectData")


def seal(info):
    return hashlib.sha256(json.dumps(info, sort_keys=True).encode()).hexdigest()


def inventory(project):
    info = json.loads(project.with_suffix(".json").read_text())
    checksum = info.pop("inventory_sha256", None)
    if (info.get("stage") != project.stem or checksum != seal(info)
            or info.get("sha256") != digest(project)):
        raise RuntimeError(f"inventory or ProjectData mismatch for {project}")
    return info


def copy(folder, session=None):
    """Return the private Session and its inventory with a private Flat for sorting."""
    root = Path(session or DEFAULT).expanduser()
    if root.name == "Session.logicx":
        root = root.parent
    root = root.resolve()
    folder = Path(folder).resolve()
    folder.mkdir(parents=True, exist_ok=True)
    project, flat = root / "Session.logicx", root / "Flat.logicx"
    info = inventory(project)
    if inventory(flat)["sha256"] != info["flat_sha256"]:
        raise RuntimeError("Flat differs from the Session inventory")
    if any((folder / p.name).exists() for p in (project, flat)):
        raise RuntimeError("need fresh fixture paths")
    for src, expected in ((project, info["sha256"]), (flat, info["flat_sha256"])):
        dest = folder / src.name
        shutil.copytree(src, dest)
        if digest(dest) != expected:
            raise RuntimeError(f"ProjectData changed while copying {src}")
    info["flat"] = str(folder / flat.name)
    return folder / project.name, info
