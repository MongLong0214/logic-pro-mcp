"""Korean Logic arrangement operations. Only an empty-host, owned import is editable."""

from itertools import groupby
import re
import time

from Scripts import ui_flows
from .storage import require


def sections(score):
    """Only adjacent instrument families with more than one part need a bus."""
    groups = [
        (name, [line.region for line in members])
        for name, members in groupby(score.lines, key=lambda line: line.stack)
    ]
    require(len({name for name, _ in groups}) == len(groups), "split_stack")
    return {name: members for name, members in groups if name and len(members) > 1}


def header_order(score):
    groups = sections(score)
    order = []
    for line in score.lines:
        if line.stack in groups and groups[line.stack][0] == line.region:
            order.append((line.stack, True))
        order.append((line.name, False))
    return order


def draft(s):
    from .logic import check_lock

    check_lock()
    w = s.project()
    require(
        s.created
        and s.same(w, s.own)
        and not s.initial
        and s.path == s.doc(w)
        and not s.package.exists()
        and not s.opening
        and not s.output
        and re.fullmatch(ui_flows.label('무제(?: \\d+)? - 트랙', 'Untitled(?: \\d+)? - Tracks', s.locale), s.v(w, "Title") or ""),
        "not_owned_draft",
    )
    require(len(s.windows()) == 1, "unexpected_window")
    return w


def select(s, regions):
    w = draft(s)
    mapping = s.mapping()
    require(regions and set(regions) <= set(mapping), "unknown_selection")
    for name, (_, region) in mapping.items():
        if bool(s.v(region, "Selected")) != (name in regions):
            s.set(region, name in regions, w, "Selected")
    actual = {k for k, (_, region) in s.mapping().items() if s.v(region, "Selected")}
    require(actual == set(regions), "region_selection_changed")


def positions(s):
    """Read the marker table independently of the imported file."""
    from .logic import wait

    project = s.project()
    previous = s.windows()
    s.menu("탐색", "마커 목록 열기")

    def opened():
        w = s.front()
        if (
            w
            and s.fresh(w)
            and not any(s.same(w, v) for v in previous)
            and ui_flows.label('마커 목록', 'Marker List', s.locale) in (s.v(w, "Title") or "")
        ):
            return w

    w = wait(opened, "marker list", 10)
    try:
        s.at(w)
        time.sleep(0.45)
        table = s.get(s.get(w, "Group", ui_flows.label('마커', 'Marker', s.locale), depth=1), "Table")

        def values(e, depth=5):
            if not depth:
                return []
            out = [s.desc(e) or ""]
            if s.v(e, "Role") in ("AXRow", "AXCell", "AXGroup"):
                try:
                    children = s.kids(e)
                except RuntimeError as exc:
                    if str(exc) == "list Children: -25200" and s.v(e, "Role") in ("AXCell", "AXGroup"):
                        return out
                    raise
                for child in children:
                    out.extend(values(child, depth - 1))
            return out

        result = [values(row) for row in s.kids(table, "Rows")]
        s.log("marker table", result)
        return result
    finally:
        s.at(w)
        s.press(s.el(w, "CloseButton"), w, closes=True)
        wait(s.in_project, "marker list closed")
        require(s.same(project, s.project()), "project_changed")


# Korean labels for Navigate > Other > "Create Markers from Region Selection". Logic 13 (measured
# 2026-12-18, menu-diag-1749.json) shows the first; the second is the earlier label. Both are in
# docs/canon/ledger/presence.tsv.
MARKERS_FROM_SELECTION = ("리전 선택 범위에 대한 마커 생성", "리전/마키의 선택 범위에 대한 마커 생성")


def menu_any(s, path, labels):
    """Press the first of `labels` that exists under `path`; refuse if none does."""
    last = None
    for label in labels:
        try:
            return s.menu(*path, label)
        except RuntimeError as exc:
            if "observed 0" not in str(exc):
                raise
            last = exc
    raise last


def missing_markers(labels, rows):
    require(labels and len(labels) == len(set(labels)), "ambiguous_sections")
    present = []
    for row in rows:
        matches = [name for name in labels if any(name in cell for cell in row)]
        require(len(matches) == 1 and matches[0] not in present, "unexpected_initial_markers")
        present.append(matches[0])
    require(present == [name for name in labels if name in present], "marker_order")
    return [name for name in labels if name not in present]


def convert_markers(s, retry):
    from .storage import Refuse
    try:
        markers(s, verify_cleanup=True)
    except Refuse as error:
        if str(error) != "native_markers_changed":
            raise
        retry()
        markers(s, verify_cleanup=True, retain=True)


def markers(s, *, verify_cleanup=False, retain=False):
    from .logic import wait
    from ..score_project.exchange import _markers, _read
    from ..score_project.populated import check_cleanup

    draft(s)
    labels = [name for _, name in s.score.markers]
<<<<<<< HEAD
    missing = missing_markers(labels, positions(s))
    if missing:
        s.focus(missing[0])
        select(s, missing)
        menu_any(s, ("탐색", "기타"), MARKERS_FROM_SELECTION)
        time.sleep(0.7)
=======
    require(labels and not positions(s), "unexpected_initial_markers")
    # Closing the marker list can leave the command disabled until a track has focus.
    s.focus(labels[0])
    select(s, labels)
    if s.locale == "en-US":
        menu_any(s, ("탐색", "기타"), MARKERS_FROM_SELECTION[1:])
    else:
        menu_any(s, ("탐색", "기타"), MARKERS_FROM_SELECTION)
    time.sleep(0.7)
>>>>>>> 48e51f6b98b7435f5e8e9ddec1204c4899c12a4a
    rows = positions(s)
    require(not missing_markers(labels, rows), "incomplete_marker_conversion")
    if verify_cleanup:
        before = s.export_bytes("with-helpers")
        require(tuple((2*t,n) for t,n in _markers(_read(before))) == tuple(s.score.markers),
                "wrong_native_markers")
    if retain:
        require(verify_cleanup and list(s.mapping()) == [*s.titles, *labels], "helper_order")
        s.set_mutes({name: name in labels for name in s.mapping()})
        s.meta["isolated"] = tuple(labels)
        s.meta["lanes"] = dict(s.titles)
        require(positions(s) == rows, "native_markers_changed")
        s.mapping()
        check_cleanup(before, s.export_bytes("isolated"), s.score.markers)
        return
    # Before deleting anything, re-read every selected region, including the
    # negative controls (all instrumental regions must be deselected).
    select(s, labels)
    s.menu("편집", "삭제")
    wait(lambda: set(s.mapping(False)) == set(s.titles), "temporary regions removed")
    s.meta["lanes"] = dict(s.titles)
    s.mapping()
    if verify_cleanup:
        after = s.export_bytes("without-helpers")
        require(positions(s) == rows and _markers(_read(after)) == _markers(_read(before)),
                "native_markers_changed")
        check_cleanup(before, after, s.score.markers)


# Edit > Cut/Insert Time > "Cut Section Between Locators", read from Logic 13's menu.
CUT_SECTION = ("편집", "시간 오려두기/삽입", "로케이터 사이의 섹션 오려두기")


def cut_lead(s):
    """Take the bar that midi.host_import put in front of a pickup out again, with its tempo and time signature."""
    from .logic import wait
    from .midi import LEAD

    w = draft(s)

    def regions():
        # Logic puts the bar on the track of a part that starts after it, so a row can hold two regions here (mapping() refuses that).
        return [((s.v(e, "Description") or "").split(",")[0].strip(), e) for area in s.rows()[1]
                for e in s.find(area, "LayoutItem", depth=1)]

    require(sorted(name for name, _ in regions()) == sorted(s.meta["lanes"]), "incomplete_import")
    # Without a focused track the Edit menu holds only the commands every window has. Focus comes first: it selects the regions of the track.
    first = next(row for row in s.rows()[0] if s.v(row, "Description") == next(
        s.v(area, "Description") for area in s.rows()[1] if any(
            (s.v(e, "Description") or "").split(",")[0].strip() == LEAD for e in s.find(area, "LayoutItem", depth=1))))
<<<<<<< HEAD
    radio = s.get(first, "RadioButton", ui_flows.find("track_focus")["title"])
=======
    radio = s.get(first, "RadioButton", ui_flows.find("track_focus", s.locale)["title"])
>>>>>>> 48e51f6b98b7435f5e8e9ddec1204c4899c12a4a
    s.press(radio, w)
    time.sleep(0.4)
    if ui_flows.needs_focus_click(s.v(radio, "Value")):
        s.click(w, radio)
    require(s.v(radio, "Value") == 1, "track_not_focused")
    for name, region in regions():
        if bool(s.v(region, "Selected")) != (name == LEAD):
            s.set(region, name == LEAD, w, "Selected")
    require([name for name, region in regions() if s.v(region, "Selected")] == [LEAD], "region_selection_changed")
    s.menu("탐색", "선택 범위로 로케이터 설정 및 사이클 활성화")
    time.sleep(0.6)
    cut = ui_flows.pipeline_menu(CUT_SECTION, s.locale)
    edit = s.get(s.get(s.el(s.ax.app, "MenuBar"), "MenuBarItem", cut[0], depth=1), "Menu", depth=1)
    for _ in range(8):
        titles = [s.v(item, "Title") for item in s.kids(edit)]
        if cut[1] in titles:
            break
        time.sleep(0.5)
    s.log("edit menu", titles)
    s.menu(*ui_flows.pipeline_menu(CUT_SECTION, s.locale))
    del s.meta["lanes"][LEAD]
    wait(lambda: sorted(name for name, _ in regions()) == sorted(s.meta["lanes"]), "bar before the pickup removed")
    s.select_all()          # also turns the cycle off that setting the locators turned on


def remove_empty(s, *, isolated=()):
    from .logic import wait

    draft(s)
    require(list(s.mapping()) == list(s.titles), "missing_music")
    count = len(s.titles) + len(isolated)
    if len(s.rows()[0]) > count:
        # Logic preserves the focused track even if its region was removed.
        s.focus(next(iter(s.titles)))
        s.menu("트랙", "사용하지 않는 트랙 삭제")
        wait(lambda: len(s.rows()[0]) == count, "empty tracks removed")
    require(len(s.rows()[0]) == count and list(s.mapping()) == list(s.titles), "unaccounted_tracks")


def read_headers(s):
    s.project()
    headers = []
    for row in s.rows()[0]:
        arrows = s.find(row, "DisclosureTriangle")
        require(len(arrows) <= 1, "ambiguous_stack")
        title = s.v(row, "Description") or ""
        match = re.search("‘([^’]+)’", title)
        require(match, "unreadable_track_header")
        headers.append((match.group(1), bool(arrows)))
    isolated = s.meta.get("isolated", ())
    if isolated:
        s.mapping()
        require(len(headers) == len(s.titles)+len(isolated) and
                not any(group for _,group in headers[-len(isolated):]), "helper_headers")
        headers = headers[:-len(isolated)]
    return headers


def verify_headers(s):
    actual = read_headers(s)
    s.log("track order", actual)
    require(actual == header_order(s.score) and list(s.mapping()) == list(s.titles), "routing_layout_changed")
    return actual


def choose_tracks(s, members):
    """Select contiguous headers via the named command for selected regions."""
    from .logic import one

    import time
    for attempt in range(3):
        # A slow Logic may not have enabled the menu command yet: re-select and re-read, bounded.
        select(s, members)
        bar = s.el(s.ax.app, "MenuBar")
        edit = s.get(bar, "MenuBarItem", ui_flows.label('편집', 'Edit', s.locale), depth=1)
        root = s.get(edit, "Menu", depth=1)
        permitted = {ui_flows.label('선택한 리전/셀/폴더의 트랙 선택', 'Select Tracks of Selected Regions/Cells/Folders', s.locale), ui_flows.label('선택한 리전/폴더의 트랙 선택', 'Select Tracks of Selected Regions/Folders', s.locale)}
        choices = []
        for item in s.kids(root):
            if s.v(item, "Title") in permitted:
                choices.append(item)
            if s.v(item, "Title") in (ui_flows.label('선택', 'Select', s.locale), ui_flows.label('선택 항목', 'Selection', s.locale)):
                for menu in s.find(item, "Menu", depth=1):
                    choices.extend(e for e in s.kids(menu) if s.v(e, "Title") in permitted)
        enabled = [e for e in choices if s.v(e, "Enabled")]
        if len(enabled) == 1 or attempt == 2:
            break
        time.sleep(0.8)
    command = one(enabled, "track selection by region")
    s.press(command, draft(s))
    actual = {k for k, (_, region) in s.mapping().items() if s.v(region, "Selected")}
    require(actual == set(members), "selection_changed")


def create_submix(s, name, members):
    from .logic import one, wait

    before = read_headers(s)
    first = before.index((s.titles[members[0]], False))
    expected = [(s.titles[k], False) for k in members]
    require(before[first : first + len(expected)] == expected, "noncontiguous_tracks")
    choose_tracks(s, members)
    w = draft(s)
    s.menu("트랙", "Track Stack 생성…")

    def options():
        front = s.front()
        if front and not s.same(front, w) and s.fresh(front) and s.v(front, "Title") == ui_flows.label('새로운 Track Stack', 'New Track Stack', s.locale):
            return front, front
        if s.same(front, w):
            sheets = s.find(w, "Sheet", depth=1)
            if len(sheets) == 1 and s.find(sheets[0], "Button", ui_flows.label('생성', 'Create', s.locale)):
                return w, sheets[0]

    owner, sheet = wait(options, "summing stack sheet", 12)
    try:
        radio = one(
            [
                r
                for r in s.find(sheet, "RadioButton")
                if s.v(r, "Title") in (ui_flows.label('서밍 스택', 'Summing Stack', s.locale), ui_flows.label('서밍', 'Summing', s.locale)) or s.v(r, "Description") in (ui_flows.label('서밍 스택', 'Summing Stack', s.locale), ui_flows.label('서밍', 'Summing', s.locale))
            ],
            "summing mode",
        )
        if s.v(radio, "Value") == 0:
            s.press(radio, owner)
        require(s.v(radio, "Value") == 1 and s.same(s.own, w), "unconfirmed_summing_mode")
        button = s.get(sheet, "Button", ui_flows.label('생성', 'Create', s.locale))
    except Exception:
        s.press(s.get(sheet, "Button", ui_flows.label('취소', 'Cancel', s.locale)), owner)
        raise
    s.press(button, owner)
    wait(s.in_project, "return to arrangement")
    wait(lambda: len(s.rows()[0]) == len(before) + 1, "one new submix")
    after = read_headers(s)
    require(after[first][1] and after[:first] + after[first + 1 :] == before, "stack_children_changed")
    main = s.rows()[0][first]
    require(s.v(s.get(main, "RadioButton", ui_flows.find("track_focus", s.locale)["title"]), "Value") == 1, "stack_focus_changed")
    s.menu("트랙", "트랙 이름 변경")

    def rename_field():
        fields = [
            e
            for e in s.find(s.project(), "TextField")
            if s.v(e, "Focused") and s.v(e, "Value") == after[first][0]
        ]
        for e in s.find(s.rows()[0][first], "TextField"):
            if (
                s.v(e, "Focused")
                and s.v(e, "Value") == after[first][0]
                and not any(s.same(e, f) for f in fields)
            ):
                fields.append(e)
        return one(fields, "submix name field") if fields else None

    field = wait(rename_field, "submix name")
    s.set(field, name, w)
    s.press(field, w, "AXConfirm")
    target = before[:first] + [(name, True)] + before[first:]
    wait(lambda: read_headers(s) == target, "named submix")
    s.log("submix", dict(name=name, members=members))


def assemble(s):
    draft(s)
    for name, members in reversed(list(sections(s.score).items())):
        create_submix(s, name, members)
    return verify_headers(s)


def verify_members(s):
    """Only the declared children may vanish when each stack is collapsed."""
    from .logic import wait

    expected = verify_headers(s)
    result = {}
    for name, members in sections(s.score).items():
        index = expected.index((name, True))
        collapsed = expected[: index + 1] + expected[index + 1 + len(members) :]

        def toggle(order):
            require(read_headers(s) == order, "header_order_changed")
            row = s.rows()[0][index]
            arrow = s.get(row, "DisclosureTriangle")
            s.click(s.project(), arrow)

        toggle(expected)
        wait(lambda: read_headers(s) == collapsed, "confirm stack membership")
        toggle(collapsed)
        wait(lambda: read_headers(s) == expected, "restore stack")
        result[name] = members
    require(verify_headers(s) == expected, "stack_layout_changed")
    s.log("verified membership", result)
    return result
