"""Build a disposable mixed Logic session. The caller owns folder and the Live server."""
import json
import shutil
import subprocess
import time
from pathlib import Path

from probe_slot_kinds import owned, select_mode
from recipe_runner import FIXTURE

SHARE = ("New Track With Same Channel", "동일한 채널이 있는 새로운 트랙")
HIDE = ("Hide/Show Selected Tracks", "선택한 트랙 가리기/보기")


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
            raise RuntimeError(f"{op} failed: {str(report)[:250]}")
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

    def select(name):
        names = live.read_tracks()
        index, = [i for i, n in enumerate(names) if n == name]
        call("tracks.select", index=index)
        if live.read_tracks_selected() != [index] or live.read_tracks() != names:
            raise RuntimeError(f"could not isolate {name}")
        return index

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
        with live.mixer_for_read():
            select_mode(live, "mixerPresentationAll")
            # The editor cannot create an Aux by assigning a send to an unused bus.
            for label in returns:
                params = dict(track=select(parallel), via="send", name=label, level_db="-12.0")
                preview = call("mixer.ensure_aux_bus_verified", **params)
                if preview.get("will_create_aux") is not True or preview.get("outcome") != "preview":
                    raise RuntimeError("return is not a new allocation")
                call("mixer.ensure_aux_bus_verified", **params, confirmed=True, allow_create_aux=True,
                     confirmed_plan_hash=preview["confirmed_plan_hash"], idempotency_key=preview["idempotency_key"])
                strips = live.strips()
                receiver, = [s for s in strips if s["name"] == label]
                sender, = [s for s in strips if s["name"] == parallel]
                route = receiver["input"]
                if route["kind"] != "bus" or [s[0] for s in sender["sends"]].count(route) != 1:
                    raise RuntimeError("return and send disagree")
                buses.append(route["number"])
        owned(live)
        live.save_rail(force=True)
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
        with live.mixer_for_read():
            select_mode(live, "mixerPresentationAll")
            for name in ("Session Outer", "Session Inner"):
                header = live.headers()[live.read_tracks().index(name)]
                tri, = [e for e in live.ax.children(header) if live.get(e, "AXRole") == "AXDisclosureTriangle"]
                if live.get(tri, "AXValue") == 0:
                    live.ax.perform(tri, "AXPress")
                    time.sleep(.5)
            first = select(shared)
            before = live.strips()
            menu(*SHARE)
            full = live.read_tracks()
            if (len(full) != tracks or full.count(duplicate) != 2 or live.strips() != before
                    or full[:first+1] + full[first+2:] != [r["name"] for r in arranged]):
                raise RuntimeError("shared track changed the mixer or unexpected track count")
            for name in hidden:
                index = select(name)
                expected = live.read_tracks()
                expected.pop(index)
                menu(*HIDE)
                if live.read_tracks() != expected:
                    raise RuntimeError(f"could not hide only {name}")
            select(source)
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
