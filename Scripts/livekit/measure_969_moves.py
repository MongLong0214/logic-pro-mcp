#!/usr/bin/env python3
"""Measure selection, temporary folders, folded rename and folder automation on separate copies."""
from collections import Counter
import hashlib
import shutil

from probe_970 import data, diagnostic, document, edit, press, project, require, run, saved_rows, stopped
from probe_1723 import saved as automation
from probe_slot_kinds import area, select_mode
from recipe_runner import wait_for


def save(it):
    stopped(it)
    if document(it):
        press(it, it.L.label("fileMenuBar")[1], it.L.label("savePanelWindowTitle")[1], "saveDocument:")
        require(wait_for(lambda: not document(it), bool, 15), "still modified")


def observe(it, stage):
    save(it)
    blob = data(it.copy)
    inventory, routes = [], {}
    rows = saved_rows(blob, inventory=inventory, routes=routes)
    names = it.read_tracks()
    strips = it.strips()
    selected = it.read_tracks_selected()
    mixer = area(it)
    children = it.get(mixer, "AXSelectedChildren")
    selection = None if children is None else [i for i, (_, e) in enumerate(it.named_strips(mixer)) if e in children]
    it.note(stage=stage, rows=rows, routes=routes, headers=names, strips=strips, selected=selected,
            selected_strips=selection, inventory=[hashlib.sha256(repr(x).encode()).hexdigest() for x in inventory])
    # A label is no identity: two strips can be saved as "Sub 1".
    it.note(stage=stage, channels=[(k[3].split(b"\0")[0].decode().strip(), k[-1][:16].hex()) for k in inventory
                                   if k[0] == b"OCuA" and k[2] == b"\1\1" and any(k[-1][:16])])
    require(not document(it) and data(it.copy) == blob, "changed during reading")
    return rows, names, routes, Counter(inventory), strips


def create(it, indices):
    stopped(it)
    it.call("tracks.stack", dict(action="create", kind="folder", indices=indices))


def twins(it):
    rows = saved_rows(data(it.seed))
    source = edit(it, it.seed, "Twins", [dict(field="track_name", channel=r["channel"], value="Twin")
                                         for r in rows[:2]])
    with project(it, source, "Twins"):
        select_mode(it, "mixerPresentationTracks")
        before, names, *_ = observe(it, "twins-before")
        require(names[:2] == ["Twin", "Twin"], names)
        for index in (1, 0):
            stopped(it)
            mixer = area(it)
            strips = list(it.named_strips(mixer))
            require([n for n, _ in strips[:4]] == names, "Mixer order")
            require(it.ax.set(mixer, "AXSelectedChildren", [strips[index][1]]) == 0, "selection refused")
            wait_for(it.read_tracks_selected, lambda x: x == [index], 3)
            actual, *_ = observe(it, f"selected-{index}")
            child, = it.get(mixer, "AXSelectedChildren")
            require(actual == before and it.read_tracks_selected() == [index]
                    and child == list(it.named_strips(mixer))[index][1], "selection missed twin")
        create(it, [0, 2])
        after, visible, *_ = observe(it, "twins-grouped")
        require(after[1:] == [dict(before[i], depth=int(i in (0, 2))) for i in (0, 2, 1, 3)]
                and visible == [after[0]["name"], names[1], names[3]], "wrong twin grouped")


def move(it):
    with project(it, it.seed, "Gather"):
        select_mode(it, "mixerPresentationTracks")
        rows, names, routes, inventory, _ = observe(it, "move-before")
        create(it, [1, 3])
        grouped, visible, *_ = observe(it, "move-folder")
        require(len(grouped) == 5 and [r["depth"] for r in grouped] == [0, 0, 1, 1, 0]
                and visible == [names[0], grouped[1]["name"], names[2]], (grouped, visible))
        stopped(it)
        it.call("tracks.stack", dict(action="flatten", stack_index=1))
        after, live, current, seen, _ = observe(it, "move-after")
        select_mode(it, "mixerPresentationAll")
        it.note(after_flatten_all=it.strips(), temporary=grouped[1])
        added, lost = seen - inventory, inventory - seen
        it.note(added=repr(added), lost=repr(lost))
        order = [0, 1, 3, 2]
        require(after == [rows[i] for i in order] and live == [names[i] for i in order], "wrong order")
        require(all(current.get(k) == v for k, v in routes.items()), "routing changed")
        uid = bytes.fromhex(grouped[1]["uuid"])
        require(not lost and all((k[0] == b"OCuA" and k[-1][:16] == uid)
                or (isinstance(k[0], int) and isinstance(k[1], tuple) and k[1][0] == uid) for k in added), "inventory differs; see added/lost")


def rename(it):
    with project(it, it.seed, "Rename"):
        observe(it, "rename-flat")
        create(it, [0, 1])
        rows, names, *_ = observe(it, "rename-folded")
        require(len(names) == 3 and names[0] == rows[0]["name"] and rows[1]["depth"] == 1, names)
        it.call("system.refresh_cache")
        stopped(it)
        reply, refused = it.call("tracks.rename", dict(index=0, name="보컬"))
        it.note(rename_state=reply.get("state"), refused=refused)
        after, live, _, _, strips = observe(it, "rename-after")
        it.note(header=live[0], strip=strips[0]["name"], saved=after[0]["name"])
        require(live == ["보컬"] + names[1:] and after == [dict(rows[0], name="보컬")] + rows[1:], "rename missed")


def lanes(it, header):
    blob = data(it.copy)
    pos, matches = 24, []
    while pos < len(blob):
        end = pos + 36 + int.from_bytes(blob[pos+28:pos+32], "little")
        p = blob[pos+36:end]
        if blob[pos:pos+4] == b"ivnE" and p[-16:].hex() == header["uuid"]:
            matches.append(int.from_bytes(p[16:20], "little"))
        pos = end
    obj, = matches
    points = automation(it.copy).get(obj)
    it.note(header_object=obj, points=repr(points), color=header["color"])
    return points


def folder(it, results):
    base = it.work / "Created.logicx"
    with project(it, it.seed, "Folder"):
        before, *_ = observe(it, "folder-before")
        create(it, [0, 1])
        rows, names, *_ = observe(it, "folder-created")
        require(len(names) == 3 and len(rows) == 5 and rows[1]["depth"] == 1, names)
        header = rows[0]
        it.note(member_colors=[r["color"] for r in before[:2]], created_color=header["color"])
        results["21-header-color"] = True
        initial = lanes(it, header)
        shutil.copytree(it.copy, base)

    source = edit(it, base, "WithPoint", [dict(field="automation_set", channel=header["channel"],
                  parameter="volume", points=[dict(tick=42240, value=-6)])])
    with project(it, source, "Point"):
        rows, *_ = observe(it, "folder-with-point")
        points = lanes(it, rows[0])
        before = data(it.copy)
        visible = it.read_tracks()
        reply, refused = it.call("tracks.stack", dict(action="add", stack_index=0, indices=[len(visible)-1],
                                                      confirmed=True, save=True))
        require(refused and reply.get("error") == "unsupported_state" and reply.get("reason") == "folder_automation"
                and reply.get("write_attempted") is False and data(it.copy) == before and not document(it)
                and it.read_tracks() == visible and lanes(it, rows[0]) == points, "automation refusal or custody failed")
        require(initial == {} and rows[0]["uuid"] == header["uuid"] and points and
                any(p[0] == 42240 for p in points.get((0x50, 7), [])), "folder point not found")


CHECKS = {"23-twins": twins, "20-inventory": move, "22-folded-rename": rename}


def measure(it, results):
    for point, check in CHECKS.items():
        try:
            check(it)
            results[point] = True
        except TimeoutError:
            raise
        except Exception as exc:
            results[point] = diagnostic(exc)
    try:
        folder(it, results)
        results["21-automation"] = True
    except TimeoutError:
        raise
    except Exception as exc:
        reason = diagnostic(exc)
        results.setdefault("21-header-color", reason)
        results["21-automation"] = reason


if __name__ == "__main__":
    raise SystemExit(run([*CHECKS, "21-header-color", "21-automation"], measure, __doc__, timeout_seconds=550))
