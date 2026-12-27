#!/usr/bin/env python3
"""Under LIVE.lock, with no documents open. Repeat in en-US and ko-KR.

Use --measure stack, collation, automatic or undo for a single host trial.
Each trial opens the disposable R11 copy afresh and discards its edits.
"""
import argparse
import json
import re
import shutil
import signal
import subprocess
import traceback
import time
from pathlib import Path

from probe_slot_kinds import area, owned, require, select_mode
from recipe_runner import FIXTURE, Live, wait_for


def observe_legend(it, passed):
    def sample(stage):
        groups = []
        for node, _ in it.ax.walk(owned(it), 12):
            if it.get(node, "AXRole") != "AXGroup":
                continue
            children = it.ax.children(node)
            if any(it.get(c, "AXRole") == "AXCheckBox" and
                   (it.get(c, "AXDescription") or "").split("   ")[0] in
                   ("Show/Hide Global Tracks", "글로벌 트랙 보기/가리기") for c in children):
                groups.append(children)
        controls, = groups
        facts = [dict(role=it.get(c, "AXRole"), description=it.get(c, "AXDescription"),
                      value=it.get(c, "AXValue")) for c in controls]
        it.note(legend=stage, controls=facts)
        print("LEGEND", stage, json.dumps(facts, ensure_ascii=False, default=str), flush=True)
        return [c["value"] for c in facts if c["role"] == "AXCheckBox"
                and it.L.matches((c["description"] or "").split("   ")[0], "trackHiddenViewControl")]

    require(sample("initial") == [], "fixture already has hidden tracks")
    before = it.read_tracks()
    selected, = it.read_tracks_selected()
    require(len(before) == 4 and it.get(it.pane("play"), "AXValue") == 0, "expected stopped R11")
    track, = [c for c in it.ax.children(it.get(it.app(), "AXMenuBar"))
              if it.L.matches(it.get(c, "AXTitle"), "trackMenuBar")]
    hide, = [c for menu in it.ax.children(track) for c in it.ax.children(menu)
             if it.get(c, "AXTitle") in ("Hide/Show Selected Tracks", "선택한 트랙 가리기/보기")]
    owned(it)
    require(it.get(hide, "AXEnabled") and it.read_tracks_selected() == [selected], "selection changed")
    it.ax.perform(hide, "AXPress")
    expected = before[:selected] + before[selected+1:]
    observed = it.settle("tracks", lambda names: names == expected)
    require(sample("after-hide-selected") == [0] and observed == expected,
            f"unexpected hidden-track state {observed}")
    passed.add("hidden-track-legend")


def failure(it, error):
    frames = traceback.extract_tb(error.__traceback__)
    frame = next((f for f in reversed(frames) if Path(f.filename).name == Path(__file__).name), frames[-1])
    seen = it.window_evidence()
    it.note(error=str(error), frames=traceback.format_list(frames), window=seen)
    return f"{frame.filename}:{frame.lineno} {type(error).__name__} {error} window={json.dumps(seen, ensure_ascii=False, default=str)}"


def observe_move_surface(it, headers):
    """Record native capabilities only. Never invoke a candidate action."""
    import objc
    from Foundation import NSBundle
    api = {}
    objc.loadBundleFunctions(NSBundle.bundleWithPath_(it.L.HISERVICES), api, [
        ("AXUIElementCopyActionNames", b"i@o^@"), ("AXUIElementCopyAttributeNames", b"i@o^@"),
        ("AXUIElementIsAttributeSettable", b"i@@o^Z")])

    def inspect(element):
        action_status, actions = api["AXUIElementCopyActionNames"](element, None)
        attribute_status, attributes = api["AXUIElementCopyAttributeNames"](element, None)
        writable = {}
        if attribute_status == 0 and attributes is not None:
            for key in attributes:
                status, value = api["AXUIElementIsAttributeSettable"](element, key, None)
                writable[key] = dict(status=status, settable=bool(value) if status == 0 and value is not None else None)
        return dict(role=it.get(element, "AXRole"), label=it.get(element, "AXDescription"),
                    action_status=action_status, actions=list(actions) if action_status == 0 and actions is not None else None,
                    attribute_status=attribute_status, attributes=writable)

    owned(it)
    target, anchor = headers[3], headers[2]
    rail = it.get(target, "AXParent")
    require(rail and it.get(anchor, "AXParent") == rail and it.headers() == headers, "sibling rail changed")
    # A known checkbox supplies a positive control for action discovery.
    control = next((c for c in it.ax.children(target) if it.get(c, "AXRole") == "AXCheckBox"), None)
    items = dict(rail=rail, target=target, anchor=anchor)
    if control is not None:
        items["control"] = control
    readings = {name: inspect(element) for name, element in items.items()}
    it.note(move_surface=readings, tracks=it.read_tracks(), target_index=3, anchor_index=2)
    require(control is not None and "AXPress" in (readings["control"]["actions"] or []), "AXPress control unread")
    return {name: dict(actions=row["actions"], attribute_status=row["attribute_status"],
                       writable=[key for key, v in row["attributes"].items() if v["settable"]],
                       unread=[key for key, v in row["attributes"].items() if v["settable"] is None])
            for name, row in readings.items() if name != "control"}


def observe_header_menu(it):
    """Census the selected header's context menu on this build. Press no leaf."""
    window = owned(it)
    headers, tracks = it.headers(), it.read_tracks()
    index, = it.read_tracks_selected()
    header = headers[index]
    before = it.strips()

    def roots():
        menus = []
        for item in it.ax.children(header) + it.overlays():
            if isinstance(item, tuple) or it.get(item, "AXRole") != "AXMenu" or item in menus:
                continue
            parent = it.get(item, "AXParent")
            if parent is None or it.get(parent, "AXRole") != "AXMenuItem":
                menus.append(item)
        return menus

    require(not it.overlays() and not roots() and it.front() == it.L.LOGIC_BUNDLE
            and all(it.get(it.pane(key), "AXValue") == 0 for key in ("play", "record"))
            and it.window() == window and it.headers() == headers and it.read_tracks_selected() == [index],
            "expected a stopped project with one selected header and no menu")
    status = it.ax.perform(header, "AXShowMenu")
    menus = wait_for(roots, bool, 2)
    it.note(header_menu_open=status, selected=index, tracks=tracks, roots=len(menus))
    menu, = menus
    rows = []
    try:
        for element, depth in it.ax.walk(menu, 16):
            rows.append(dict(depth=depth, role=it.get(element, "AXRole"),
                             title=it.get(element, "AXTitle"), enabled=it.get(element, "AXEnabled")))
        it.note(header_menu=rows)
    finally:
        cancel = it.ax.perform(menu, "AXCancel")
        closed = not wait_for(it.overlays, lambda pending: not pending, 2) and not roots()
        it.note(header_menu_cancel=cancel, closed=closed)
        require(closed, "header menu did not close")
    require(owned(it) == window and it.headers() == headers and it.read_tracks() == tracks
            and it.read_tracks_selected() == [index] and it.strips() == before,
            "project, order, selection or Mixer changed during header menu inspection")
    items = [row for row in rows if row["role"] == "AXMenuItem"]
    require(items and all(row["role"] and row["depth"] < 16 for row in rows),
            "header menu empty, truncated or unreadable")
    return f'{len(items)} exposed menu items for {tracks[index]}, see header_menu in records.jsonl'


def disclose(it, index, name):
    owned(it)
    strips = [e for e in it.ax.children(area(it)) if it.get(e, "AXRole") == "AXLayoutItem"]
    strip = strips[index]
    require(it.strip(strip)["name"] == name, "stack strip changed")
    switch, = [e for e in it.ax.children(strip) if it.get(e, "AXRole") == "AXButton"
               and it.L.matches(it.get(e, "AXDescription"), "mixerTrackStackSwitch")]
    it.ax.perform(switch, "AXPress")


def stopped(it):
    owned(it)
    require(all(it.get(it.pane(key), "AXValue") == 0 for key in ("play", "record")),
            "transport not stopped")


def rename(it, names, index, desired):
    stopped(it)
    require(it.read_tracks() == names and desired not in names, "changed or ambiguous rename target")
    expected = names.copy()
    expected[index] = desired
    reply, refused = it.call("tracks.rename", dict(index=index, name=desired))
    actual = it.settle("tracks", lambda rows: rows == expected)
    require(not refused and reply.get("verified") and actual == expected,
            f"rename {index} to {desired!r} failed, observed {actual}")
    return actual


def native_sort(it, names):
    # Measure the host directly where the shipped flat-only verifier cannot run.
    stopped(it)
    require(it.read_tracks() == names, "rail changed before sort")
    it.press_menu(["trackMenuBar", "sortTracksByMenuItem", "sortTracksByTrackNameMenuItem"])
    after = it.settle("tracks", lambda rows: rows != names and sorted(rows) == sorted(names), 3)
    time.sleep(.4)
    settled = it.read_tracks()
    it.note(native_sort=names, first=after, settled=settled, undo=it.read_undo_title())
    require(after != names and settled == after and sorted(after) == sorted(names), f"unstable sort: {after} -> {settled}")
    return settled


LEVELS = [-6, -9, -12, -15]


def mark_tracks(it, original):
    for index, level in enumerate(LEVELS):
        owned(it)
        require(it.get(it.pane("play"), "AXValue") == 0 and it.read_tracks() == original
                and [s["name"] for s in it.strips()[:4]] == original, "marker target changed")
        it.call("mixer.set_volume", dict(track=index, level_db=f"{level:.1f}"))
        observed = it.strips()[index].get("volume")
        it.note(marker=index, requested_db=level, observed=observed)
        require(observed and float(observed.split()[0].replace(",", ".").replace("−", "-")) == level,
                f"marker {index} expected {level} dB, observed {observed}")


def check_markers(it, names, order, actual=None):
    if actual is None:
        actual = it.strips()
    stage = "marker check"
    it.note(marker_order=order, tracks=names, strips=actual)
    require(it.read_tracks() == names and [row["name"] for row in actual[:len(names)]] == names,
            "rail and Mixer disagree")
    for i, source in enumerate(order):
        if source is None:
            continue
        value = actual[i].get("volume") or ""
        require(value and
                float(value.split()[0].replace(",", ".").replace("−", "-")) == LEVELS[source],
                f"{stage} row {i} expected source {source}, {LEVELS[source]} dB, saw {actual[i]}")


def stack_sort(it, names):
    mark_tracks(it, names)
    # Reverse the children. Give the two outside rows a reason to move too.
    for index, name in enumerate(["Zebra", "0010 Bass", "0001 Keys", "Alpha"]):
        names = rename(it, names, index, name)
    stopped(it)
    it.call("tracks.stack", dict(action="create", kind="folder", indices=[1, 2]))
    closed = it.read_tracks()
    require(len(closed) == 3 and closed[::2] == names[::3] and closed[1] not in names, f"folder: {closed}")
    folder = closed[1]
    disclose(it, 1, folder)
    expected = names[:1] + [folder] + names[1:]
    require(it.settle("tracks", lambda rows: rows == expected) == expected, "folder did not open")
    check_markers(it, expected, [0, None, 1, 2, 3])
    after = native_sort(it, expected)
    check_markers(it, after, [0, None, 2, 1, 3])
    index = after.index(folder)
    disclose(it, index, folder)
    folded = it.settle("tracks", lambda rows: len(rows) == 3)
    it.note(after_sort=after, folded=folded, header_index=index, members=after[index+1:index+3])
    require(folded == after[:index+1] + after[index+3:], f"membership changed: {folded}")
    disclose(it, index, folder)
    require(it.settle("tracks", lambda rows: rows == after) == after, "reopen changed order")
    check_markers(it, after, [0, None, 2, 1, 3])
    print("STACK", expected, after, folded, flush=True)
    require(after == expected[:2] + expected[2:4][::-1] + expected[4:],
            f"not a member-only sort: {after}")


def collation(it, names):
    for index, name in enumerate(["0010 A", "0001 z", "0003 가", "0002 あ"]):
        names = rename(it, names, index, name)
    numbers = native_sort(it, names)
    it.note(prefix_order=numbers, locale=it.locale())
    names = numbers
    for index, name in enumerate(["B", "a", "가", "あ"]):
        names = rename(it, names, index, name)
    # Independent macOS collation for Logic's language, not the shell locale.
    from functools import cmp_to_key
    from Foundation import NSCaseInsensitiveSearch, NSLocale, NSString
    locale = NSLocale.localeWithLocaleIdentifier_(it.locale())

    def compare(left, right):
        text = NSString.stringWithString_(left)
        return text.compare_options_range_locale_(right, NSCaseInsensitiveSearch, (0, text.length()), locale)

    expected = sorted(names, key=cmp_to_key(compare))
    mixed = native_sort(it, names)
    it.note(expected_mixed=expected, observed_mixed=mixed)
    require(mixed == expected, f"{it.locale()} expected {expected}, observed {mixed}")
    print("COLLATION", it.locale(), numbers, mixed, flush=True)
    require(numbers == sorted(numbers), f"prefix comparison: {numbers}")


def automatic_result(it, preserved, recovered):
    it.note(automatic_preserved=preserved, automatic_recovered=recovered)
    require(preserved, f"retyping fixed the name; clearing restored automatic naming: {recovered}")


def automatic(it, names):
    index = 2
    require(names[index] == "Deluxe Classic", f"unexpected instrument: {names}")
    it.call("tracks.select", dict(index=index))
    require(it.read_tracks_selected() == [index], "instrument not selected")

    def load(path, before):
        stopped(it)
        require(it.read_tracks() == before and it.read_tracks_selected() == [index], "patch target changed")
        it.call("tracks.set_instrument", dict(index=index, expected_name=before[index], path=path))
        patch = path.split("/")[-1]

        def settings():
            strips = list(it.named_strips(area(it)))
            if len(strips) < 4 or [name for name, _ in strips[:4]] != it.read_tracks():
                return []
            strip = strips[index][1]
            return [it.get(c, "AXDescription") for c in it.ax.children(strip) if it.get(c, "AXRole") == "AXButton"]

        buttons = wait_for(settings, lambda values: patch in values, 4)
        time.sleep(.5)
        after = it.read_tracks()
        it.note(patch=patch, settings=buttons, before=before, after=after)
        require(patch in buttons and len(after) == 4 and after[:2]+after[3:] == before[:2]+before[3:],
                f"patch load unproved: {buttons}, {after}")
        return after

    control = load("Bass/Punchy Bottom", names)
    require(control[index] == "Punchy Bottom", f"no automatic-name positive control: {control}")
    tagged = rename(it, control, index, "0001 " + control[index])
    restored = rename(it, tagged, index, control[index])
    changed = load("Acoustic Piano/Vintage Upright", restored)
    print("AUTO after retyping", changed, flush=True)
    if changed[index] == "Vintage Upright":
        return automatic_result(it, preserved=True, recovered=None)
    it.note(automatic_preserved=False, automatic_recovered=None)
    require(changed == restored and it.read_tracks_selected() == [index], "unexpected name after patch")
    stopped(it)
    header = it.headers()[index]
    field, = [c for c in it.ax.children(header) if it.get(c, "AXRole") == "AXTextField"]
    it.ax.perform(field, "AXPress")
    require(it.headers()[index] == header and it.get(field, "AXDescription") == restored[index]
            and it.read_tracks_selected() == [index], "changed editor")
    status = it.ax.set(field, "AXValue", "")
    confirm = it.ax.perform(field, "AXConfirm")
    cleared = it.settle("tracks", lambda rows: len(rows) == 4 and rows[index] == "Vintage Upright")
    it.note(clear_status=status, confirm=confirm, cleared=cleared)
    if cleared != restored[:index] + ["Vintage Upright"] + restored[index+1:]:
        return automatic_result(it, preserved=False, recovered=False)
    final = load("Bass/Punchy Bottom", cleared)
    print("AUTO after clearing", final, flush=True)
    automatic_result(it, preserved=False, recovered=final == control)


def undo_state(it):
    headers = it.headers()
    flags = [[(it.get(c, "AXDescription"), it.get(c, "AXValue")) for c in it.ax.children(h)
              if it.get(c, "AXRole") == "AXCheckBox"] for h in headers]
    clip, = it.regions()
    label = it.get(it.get(clip, "AXParent"), "AXDescription")
    owner, = [i for i, h in enumerate(headers) if it.get(h, "AXDescription") == label]
    detail, = it.region_details([clip])
    strips = it.strips()
    names = it.read_tracks()
    title = it.read_undo_title()
    require(title and label and all(detail) and len(headers) == len(names) == 4
            and all(flags) and all(k and v is not None for row in flags for k, v in row)
            and [row["name"] for row in strips[:4]] == names and all(row.get("volume") for row in strips[:4])
            and headers == it.headers(), "incomplete Undo observation")
    return dict(names=names, flags=flags, strips=strips, owner=owner, region=detail, title=title)


def undo_once(it, expected):
    stopped(it)
    current = undo_state(it)
    require(current == expected, f"external edit before Undo: expected {expected}, saw {current}")
    _, refused = it.call("edit.undo")
    require(not refused, "Undo refused")


def undo_count(it, names):
    base = undo_state(it)
    require(base["names"] == names, "fixture changed before Undo trial")
    original, before = names, base["strips"]
    history = [base]

    def record(expected_names, permutation):
        state = undo_state(it)
        expected = dict(base, names=expected_names, owner=permutation.index(base["owner"]),
                        flags=[base["flags"][i] for i in permutation], title=state["title"],
                        strips=[dict(before[i], name=n) for i, n in zip(permutation, expected_names)] + before[4:])
        it.note(undo_checkpoint=state)
        require(state == expected, f"unexpected intermediate edit: expected {expected}, saw {state}")
        history.append(state)

    order = [1, 3, 2, 0]
    tagged = [f"{order.index(i)+1:04d} {name}" for i, name in enumerate(names)]
    it.note(original_names=original, temporary_names=tagged, order=order)
    start = time.monotonic()
    for i, name in enumerate(tagged):
        names = rename(it, names, i, name)
        record(names, list(range(4)))
    desired = [tagged[i] for i in order]
    rows = it.resource("logic://tracks")["data"]
    require([row["name"] for row in rows] == names, "reference population changed")
    refs = [rows[i]["track_ref"] for i in order]
    require(all(refs) and len(set(refs)) == 4, "missing sort references")
    stopped(it)
    reply, refused = it.call("tracks.sort_verified", dict(criterion="track_name", expected_order=refs, confirmed=True))
    it.note(dirty_sort_refused=refused, sort_reason=reply.get("reason"), after_sort=it.read_tracks())
    if refused and reply.get("write_attempted") is False and reply.get("reason") == "before_order_unreadable":
        # Characterize native Undo separately. Never save prefixed names to make the proof pass.
        names = native_sort(it, names)
    else:
        names = it.settle("tracks", lambda values: values == desired)
    require(names == desired, f"unexpected sorted order: {names}")
    record(names, order)
    for i, source in enumerate(order):
        names = rename(it, names, i, original[source])
        record(names, order)
    actual = it.strips()
    it.note(restored_names=names, before=before, after=actual, seconds=time.monotonic()-start)
    require(actual == [before[i] for i in order] + before[4:], f"changed strips: {actual}")
    # Only walk back this copy's observed edits. Never undo past the original state.
    for step in range(1, len(history)):
        undo_once(it, history[-1])
        previous = [state["names"] for state in history[:-1]]
        now = it.settle("tracks", lambda values: values in previous, 2)
        it.note(undo_step=step, title=history[-1]["title"], names=now)
        require(now in previous, f"unexpected Undo state: {now}")
        history = history[:previous.index(now)+1]
        observed = undo_state(it)
        require(observed == history[-1], f"unexpected state after Undo: {observed}")
        if now == original:
            print("UNDO", step, "sort_verified_refused", refused, flush=True)
            return
    raise RuntimeError("Undo never reached the initial order")


MEASUREMENTS = {"stack": stack_sort, "collation": collation, "automatic": automatic, "undo": undo_count}


def measure(it, passed, errors, summing):
    def stack(**params):
        owned(it)
        require(it.get(it.pane("play"), "AXValue") == 0, "transport not stopped")
        _, refused = it.call("tracks.stack", params)
        require(not refused, f"{params} refused, AX tracks {it.read_tracks()}")

    def read_order(expected):
        owned(it)
        names = it.settle("tracks", lambda rows: rows == expected)
        it.note(expected=expected, observed=names)
        require(names == expected, f"AX order {names}, expected {expected}")

    def region(owner):
        clip, = it.regions()
        lane = it.get(clip, "AXParent")
        label = it.get(lane, "AXDescription")
        matching = [h for h in it.headers() if it.get(h, "AXDescription") == label]
        require(label and matching == [owner], f"region owner changed: {label}")
        help_text = it.get(clip, "AXHelp") or ""
        bars = re.search(r"starts at\s+(\d+)\s+bars?\s+and ends at\s+(\d+)\s+bars?\b"
                         r"|리전은\s*(\d+)\s*마디\s*에서 시작하여\s*(\d+)\s*마디\s*에서 끝", help_text, re.I)
        require(bars, f"cannot read exact region bar range: {help_text}")
        start, end = [int(n) for n in bars.groups() if n]
        require(end > start, f"invalid duration: {help_text}")
        description = it.get(clip, "AXDescription")
        it.note(region=description, owner=label, start_bar=start, duration_bars=end-start, help=help_text)
        return description, start, end-start, help_text

    select_mode(it, "mixerPresentationTracks")
    original = it.read_tracks()
    require(len(original) == 4 and all(original) and len(set(original)) == 4,
            f"expected the four R11 tracks: {original}")
    # AX objects are rebuilt across disclosure. Give each disposable source
    # an independently readable fader value and follow it through both views.
    headers = it.headers()
    mark_tracks(it, original)

    def verify(stage, order):
        owned(it)
        current = it.headers()
        actual = it.strips()
        names = it.read_tracks()
        matched = [[j for j, old in enumerate(headers) if old == h] for h in current]
        it.note(stage=stage, headers=names, original_header_matches=matched, strips=actual, order=order)
        require(len(current) == len(order) == len(names) and [s["name"] for s in actual[:len(order)]] == names,
                f"{stage} rail/Mixer disagree: {names} {actual}")
        check_markers(it, names, order, actual)
        require(all(source is None or names[i] == original[source] for i, source in enumerate(order)),
                f"{stage} source order changed: {names}")
        return current, actual

    initial, strips = verify("baseline", list(range(4)))
    if not summing:
        try:
            surface = observe_move_surface(it, initial)
            errors["L2-anchor-move"] = "no qualified mover, observed " + json.dumps(surface, ensure_ascii=False)
        except TimeoutError:
            raise
        except Exception as error:
            errors["L2-anchor-move"] = failure(it, error)
        point = "observed-routes-and-regions"

        retained = []
        baseline = None

        def preservation(owner, actual, order, folder, *, expanded):
            # Read the region on every transition, even after a Mixer mismatch.
            try:
                observed = region(owner)
                require(observed == baseline, f"region changed: {baseline} -> {observed}")
            except TimeoutError:
                raise
            except Exception as error:
                errors.setdefault(point, failure(it, error))
            try:
                expected = [strips[i] for i in order] + strips[4:] + retained
                if expanded:
                    # In the expanded rail the new main strip precedes the members.
                    expected.insert(1, folder)
                elif len(actual) == len(expected) + 1:
                    # Logic 13.0 can leave the former folder after Master. Accept
                    # only this exact observed strip, once, with no signal path.
                    require(folder["input"] is None and folder["output"] is None
                            and not folder["inserts"] and not folder["sends"] and not folder["levels"]
                            and folder["pan"] is None and folder["sliders"] == 1
                            and all(s["name"] != folder["name"] for s in expected)
                            and actual[-1] == folder, f"unexpected Mixer tail: {actual[-1]}, folder: {folder}")
                    retained.append(folder)
                    expected.append(folder)
                    it.note(retained_folder_strips=retained)
                    print("MIXER retained after Flatten", json.dumps(folder, ensure_ascii=False), flush=True)
                require(len(actual) == len(expected), f"Mixer count {len(actual)}, expected {len(expected)}")
                for i, (before, after) in enumerate(zip(expected, actual)):
                    require(before == after, f"Mixer strip {i} changed: {before} -> {after}")
            except TimeoutError:
                raise
            except Exception as error:
                errors.setdefault(point, failure(it, error))

        try:
            baseline = region(it.headers()[3])
            require(all(s["output"] for s in strips[:4]), "missing track output")
        except TimeoutError:
            raise
        except Exception as error:
            errors[point] = failure(it, error)
        for inverse in (False, True):
            before = it.read_tracks()
            order = [0, 1, 2, 3] if inverse else [0, 1, 3, 2]
            expected = [original[i] for i in order]
            stack(action="create", kind="folder", indices=[1, 3])
            folded = it.read_tracks()
            require(len(folded) == 3 and folded[1] and folded[1] not in before
                    and folded[::2] == [before[0], before[2]], f"folded rail {folded}")
            _, closed = verify("folded", [0, None, order[3]])
            disclose(it, 1, folded[1])
            read_order(expected[:1] + [folded[1]] + expected[1:])
            current, expanded = verify("expanded", [0, None] + order[1:])
            passed.add("L3-exact-folder-members")
            preservation(current[order.index(3) + 1], expanded, order, closed[1], expanded=True)
            stack(action="flatten", stack_index=1)
            read_order(expected)
            current, flattened = verify("flattened", order)
            preservation(current[order.index(3)], flattened, order, expanded[1], expanded=False)
        errors["L4-owned-inverse"] = ("neither Flatten supplied a creation receipt, retained Mixer strips "
                                      + repr([s["name"] for s in retained]))
        passed.add("folder-round-trip")
        if point not in errors:
            passed.add(point)
        return

    stack(action="create", kind="summing", indices=[0, 1])
    names = it.read_tracks()
    actual = it.strips()
    it.note(summing=actual, tracks=names)
    require(names[1:] == original and len(actual) == len(strips)+1
            and [s["name"] for s in actual[:len(names)]] == names, f"summing population {names}")
    bus = actual[0]["input"]
    require(bus and bus.get("kind") == "bus" and actual[1]["output"] == actual[2]["output"] == bus
            and actual[0]["output"] == strips[0]["output"] == strips[1]["output"]
            and sum(s["input"] == bus for s in actual) == 1, f"unexpected bus routing {actual[:3]}")
    require(all(actual[i+1]["sends"] == strips[i]["sends"] for i in range(len(strips))),
            "sends changed during summing")
    verify("summing", [None, 0, 1, 2, 3])
    disclose(it, 0, names[0])
    read_order(names[:1] + original[2:])
    verify("summing folded", [None, 2, 3])
    disclose(it, 0, names[0])
    read_order(names)
    verify("summing reopened", [None, 0, 1, 2, 3])
    passed.add("L3-one-summing-return")


def mixer_phase(it, phase, passed, errors):
    pending = set()
    failure_in_phase = None
    with it.mixer_for_read():
        if phase in MEASUREMENTS:
            stopped(it)
            select_mode(it, "mixerPresentationTracks")
            names = it.read_tracks()
            require(len(names) == 4 and all(names) and len(set(names)) == 4
                    and [s["name"] for s in it.strips()[:4]] == names,
                    f"unexpected fixture: {names}")
            MEASUREMENTS[phase](it, names)
            pending.add(phase)
        else:
            try:
                measure(it, pending, errors, phase == "summing")
            except Exception as error:
                failure_in_phase = error
    passed.update(pending)
    if failure_in_phase is not None:
        raise failure_in_phase


def run(args, passed, errors):
    out = args.out.resolve()
    out.mkdir(parents=True)
    it = Live(args.binary, out, False)
    it.copy = out / "Order969.logicx"
    opened = False
    try:
        count = subprocess.run(["osascript", "-e", 'if application "Logic Pro" is running then tell '
                                'application "Logic Pro" to get count of documents'],
                               check=True, capture_output=True, text=True, timeout=15)
        require(count.stdout.strip() in ("", "0"), "another project is open")
        shutil.copytree(FIXTURE, it.copy)
        opened = True
        it.pinned_document = str(it.copy)
        phases = [
            ("legend", ["hidden-track-legend"]),
            ("folder", ["L3-exact-folder-members", "folder-round-trip", "observed-routes-and-regions"]),
            ("summing", ["L3-one-summing-return"]),
            ("header-menu", ["L2-anchor-move"]),
        ]
        for phase, points in ([(args.measure, [args.measure])] if args.measure else phases):
            it.held = None
            subprocess.run(["open", "-b", it.L.LOGIC_BUNDLE, str(it.copy)], check=True, timeout=30)
            it.bring(it.L.LOGIC_BUNDLE)
            it.ready()
            owned(it)
            it.note(phase=phase, locale=it.locale())
            try:
                if phase == "legend":
                    observe_legend(it, passed)
                elif phase == "header-menu":
                    with it.mixer_for_read():
                        detail = observe_header_menu(it)
                    errors[points[0]] = errors.get(points[0], "no qualified mover") + "; " + detail
                else:
                    if not it.server:
                        it.start()
                    mixer_phase(it, phase, passed, errors)
            except TimeoutError:
                raise
            except Exception as error:
                detail = failure(it, error)
                for point in points:
                    if point not in passed:
                        errors[point] = (errors[point] + "; " if point in errors else "") + detail
            owned(it)
            if phase in MEASUREMENTS:
                remaining = [n for n in it.read_tracks() if n and re.match(r"^\d{4} ", n)]
                it.note(discarding=phase, prefixed_before_discard=remaining)
            it.close_own()
    except Exception as error:
        raise RuntimeError(failure(it, error)) from error
    finally:
        signal.alarm(75)
        try:
            if it.server:
                it.server.stdin.close()
                try:
                    it.server.wait(10)
                except subprocess.TimeoutExpired:
                    it.server.kill()
                    it.server.wait(5)
        finally:
            try:
                if opened and it.read_document_count():
                    owned(it)
                    it.close_own()
                if opened and it.copy.exists():
                    shutil.rmtree(it.copy)
                passed.add("cleanup")
            except Exception as error:
                errors["cleanup"] = failure(it, error)
            finally:
                it.record.close()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--binary", required=True)
    parser.add_argument("--out", required=True, type=Path)
    parser.add_argument("--measure", choices=MEASUREMENTS)
    args = parser.parse_args()
    points = ("hidden-track-legend", "L3-exact-folder-members", "L2-anchor-move", "L4-owned-inverse", "folder-round-trip",
              "observed-routes-and-regions", "L3-one-summing-return", "cleanup")
    if args.measure:
        points = (args.measure, "cleanup")
    passed, errors = set(), {}

    def stop(*_):
        raise TimeoutError("probe interrupted or timed out")

    for sig in (signal.SIGALRM, signal.SIGINT, signal.SIGTERM):
        signal.signal(sig, stop)
    signal.alarm(510)
    reason = "not measured"
    try:
        run(args, passed, errors)
    except Exception as error:
        if len(passed) == len(points):
            passed.discard("cleanup")
        reason = " ".join(f"{type(error).__name__} {error}".split())
    finally:
        signal.alarm(0)
    blocked = {"L2-anchor-move": "native capability observations incomplete, no qualified mover",
               "L4-owned-inverse": "blocked, folder round trip is not caller-owned compensation"}
    for point in points:
        reason_seen = errors.get(point, blocked.get(point, reason))
        reason_seen = " ".join(reason_seen.splitlines())
        print(f"PASS {point}" if point in passed else f"FAIL {point} {reason_seen}")
    print(f"RESULT {len(passed)}/{len(points)}")
    return int(len(passed) != len(points))


if __name__ == "__main__":
    raise SystemExit(main())
