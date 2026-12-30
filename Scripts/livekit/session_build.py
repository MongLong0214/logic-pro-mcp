#!/usr/bin/env python3
"""Build reusable closed stages under LIVE.lock with Logic running and no documents."""
import argparse
import os
from contextlib import contextmanager
import json
import shutil
import signal
import subprocess
import tempfile
import time
from pathlib import Path
from types import SimpleNamespace

from probe_1906 import records
from recipe_runner import FIXTURE, Live, label_matches, level_db
from session_fixture import (SHARE, HIDE, _expose_tail, owned, report_window, select_mode,
                             select_track, set_mixer, unexpected, wait_for, digest, seal, inventory)


@contextmanager
def workspace(live, folder):
    work = Path(tempfile.mkdtemp(dir=folder))
    try:
        yield work
    finally:
        if work.exists():
            try:
                closed = live.osa("get count of documents") == "0"
            except Exception:
                closed = False
            if closed:
                shutil.rmtree(work)
            else:
                print("Retained unresolved Logic workspace", work, flush=True)


def publish(work, project):
    # Both relative links become live together when the directory appears.
    destination = project.with_suffix(".stage")
    if destination.exists() or destination.is_symlink():
        raise RuntimeError(f"existing stage {destination}")
    for link in (project, project.with_suffix(".json")):
        target = Path(destination.name) / link.name
        if link.is_symlink() and Path(os.readlink(link)) == target:
            continue
        link.symlink_to(target)
    work.rename(destination)


def same_original_rows(saved, arranged, inserted):
    return saved[:inserted] + saved[inserted+1:] == arranged


def verify_returns(strips, source, labels, buses):
    senders = [s for s in strips if s["name"] == source]
    if len(senders) != 1:
        raise RuntimeError(f"ambiguous sender {senders}")
    sender, = senders
    routes = [dict(kind="bus", number=b) for b in buses]
    if (len(sender["sends"]) != len(routes)
            or any(sender["sends"].count([route, False]) != 1 for route in routes)
            or [level_db(v) for v in sender["levels"]] != ["-12"] * len(routes)):
        raise RuntimeError(f"expected active -12 dB sends to {routes}, saw {sender}")
    for label, route in zip(labels, routes):
        receivers = [s["name"] for s in strips if s.get("input") == route]
        if receivers != [label]:
            raise RuntimeError(f"expected {label} on {route}, saw {receivers}")


def prepare_tracks(live):
    set_mixer(live, True)
    try:
        select_mode(live, "mixerPresentationTracks")
    finally:
        set_mixer(live, False)


def build(live, folder, *, tracks=32):
    folder = Path(folder).resolve()
    folder.mkdir(parents=True, exist_ok=True)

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
            raise RuntimeError(f"{op} failed: {report.get('error')} {report.get('hint')}")
        return report

    def rows(path):
        # Colour-only planning leaves the names, order and nesting intact.
        return call("project.organize_plan", path=str(path), steps=["color"])["result"]

    def edit(src, dest, edits):
        reply = call("project.offline_edit", source=str(src.resolve()), destination=str(dest),
                     edits=edits, confirmed=True)
        if reply.get("success") is not True or not dest.is_dir():
            raise RuntimeError("closed-project edit did not produce a verified copy")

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
        set_mixer(live, False)
        bar = live.get(live.app(), "AXMenuBar")
        track, = [e for e in live.ax.children(bar) if live.L.matches(live.get(e, "AXTitle"), "trackMenuBar")]
        item, = [e for e, _ in live.ax.walk(track, 6) if live.get(e, "AXRole") == "AXMenuItem"
                 and live.get(e, "AXTitle") in titles and live.get(e, "AXEnabled")]
        live.ax.perform(item, "AXPress")

    def stage(name, parent, create):
        path = folder / (name + ".logicx")
        if path.exists():
            info = inventory(path)
            if info["parent_sha256"] != parent or info["target_tracks"] != tracks:
                raise RuntimeError(f"{path} belongs to a different build")
            print("REUSE", name, flush=True)
            return info
        if not live.server:
            live.start()
        with workspace(live, folder) as tmp:
            work = tmp / path.name
            extra = create(work)
            if live.osa("get count of documents") != "0":
                raise RuntimeError(f"{name} still open")
            channels = call("project.offline_read", path=str(work))["project"]["channels"]
            saved = rows(work)
            outputs, sends = routes_on_disk(work)
            info = dict(stage=name, parent_sha256=parent, sha256=digest(work),
                        target_tracks=tracks, rows=saved, tracks=len(saved),
                        names=[r["name"] for r in saved], outputs=outputs, sends=sends,
                        channels=channels, hidden=[], buses=[])
            info.update(extra)
            validate(info)
            side = work.with_suffix(".json")
            side.write_text(json.dumps(dict(info, inventory_sha256=seal(info)), indent=2, ensure_ascii=False))
            publish(tmp, path)
        print("SAVED", name, flush=True)
        return info

    def validate(info):
        saved = info["rows"]
        if not saved or not info["channels"]:
            raise RuntimeError("empty saved project")
        if info["stage"] == "Seed":
            if any(r["depth"] for r in saved) or len({r["channel"] for r in saved}) != len(saved):
                raise RuntimeError("need a flat seed with distinct channels")
            return
        if info["stage"] == "Session":
            first, second = info["shared_indices"]
            if (len(saved) != tracks or info["names"] != info.pop("expected")
                    or not same_original_rows(saved, info.pop("arranged"), second)
                    or any(saved[i]["channel"] != channels[shared] for i in (first, second))
                    or [r["depth"] for r in saved if r["name"] in members] != [2, 2, 1]
                    or info["outputs"].get(channels[wrong]) != f"Bus {info['buses'][0]}"
                    or info["sends"].get(channels[twins[0]]) != info["buses"][1:]):
                raise RuntimeError("saved Session topology differs from requested edits")
        elif (len(saved) != tracks-3 or any(r["depth"] for r in saved)
              or any(info["names"].count(n) != 1 for n in names)):
            raise RuntimeError("unexpected flat track population")
        if info["stage"] == "Returns" and info["names"] != population["names"]:
            raise RuntimeError("returns changed track order")
        if info["stage"] in ("Returns", "Session"):
            if (len(set(info["buses"])) != 2
                    or sorted(info["sends"].get(channels[parallel], [])) != sorted(info["buses"])):
                raise RuntimeError("saved parallel sends differ")

    def create_seed(path):
        shutil.copytree(FIXTURE, path)
        return {}

    def create_flat(path):
        anchor = next(c for c in originals if c.startswith(("Audio ", "Inst ")))
        renames = [dict(field="track_name", channel=c, value=f"Seed {len(originals)-i:03}")
                   for i, c in enumerate(originals)]
        edit(seed, path, renames + [dict(field="track_create", value="audio", after=anchor, name=n)
                                    for n in reversed(names)])
        return {}

    def all_view():
        select_mode(live, "mixerPresentationAll")
        for key in ("listEditors", "inspector"):
            owned(live)
            pane = live.pane(key)
            if pane is not None and live.get(pane, "AXValue") == 1:
                live.ax.perform(pane, "AXPress")
                wait_for(lambda: live.get(live.pane(key), "AXValue") == 0, key)
        _expose_tail(live)

    def create_returns(path):
        shutil.copytree(flat, path)
        buses = []
        try:
            open_copy(path)
            with report_window(live):
                index = select_track(live, parallel, rail_only=True)
                for label in returns:
                    set_mixer(live, False)
                    params = dict(track=index, via="send", name=label, level_db="-12.0")
                    preview = call("mixer.ensure_aux_bus_verified", **params)
                    if preview.get("will_create_aux") is not True or preview.get("outcome") != "preview":
                        raise RuntimeError("return is not a new allocation")
                    reply = call("mixer.ensure_aux_bus_verified", **params, confirmed=True, allow_create_aux=True,
                                 confirmed_plan_hash=preview["confirmed_plan_hash"],
                                 idempotency_key=preview["idempotency_key"])
                    if reply.get("state") != "A" or reply.get("verified") is not True or reply.get("outcome") != "created":
                        raise RuntimeError(f"{label} creation failed: {reply.get('landing_failure')}")
                    buses.append(reply["bus"])
                with live.mixer_for_read():
                    all_view()
                    verify_returns(live.strips(), parallel, returns, buses)
            owned(live)
            live.save_rail(force=True)
        finally:
            close_copy()
        return dict(buses=buses, returns=dict(zip(returns, buses)))

    def rail(expected):
        actual = live.settle("tracks", lambda v: v == expected)
        if actual != expected:
            raise RuntimeError(f"expected headers {expected}, saw {actual}")

    def create_session(project):
        edits = [dict(field="output", channel=channels[wrong], value=f"Bus {buses[0]}"),
                 dict(field="send_add", channel=channels[twins[0]], value=buses[1], level_db=-12),
                 *[dict(field="track_name", channel=channels[n], value=duplicate) for n in twins],
                 dict(field="track_stack", value="Session Outer", members=[channels[n] for n in members]),
                 dict(field="track_stack", value="Session Inner", members=[channels[n] for n in members[:2]])]
        edit(routed, project, edits)
        arranged = rows(project)
        full = [r["name"] for r in arranged]
        if full.count(duplicate) != 2:
            raise RuntimeError("missing duplicate tracks")
        first = full.index(shared)
        visible = full.copy()
        try:
            open_copy(project)
            with report_window(live):
                prepare_tracks(live)
                # Start outside the stacks. Recheck the selection before Hide below.
                select_track(live, hidden[-1], rail_only=True)
                for name in ("Session Outer", "Session Inner"):
                    set_mixer(live, False)
                    header = live.headers()[live.read_tracks().index(name)]
                    tri, = [e for e in live.ax.children(header) if live.get(e, "AXRole") == "AXDisclosureTriangle"]
                    if live.get(tri, "AXValue") == 0:
                        live.ax.perform(tri, "AXPress")
                        wait_for(lambda: live.get(tri, "AXValue") == 1, name)
                rail(full)
                for name in reversed(hidden):
                    select_track(live, name, rail_only=True)
                    menu(*HIDE)
                    visible.remove(name)
                    rail(visible)
                select_track(live, shared, rail_only=True)
                menu(*SHARE)
                full.insert(first+1, shared)
                visible.insert(visible.index(shared)+1, shared)
                rail(visible)
                prepare_tracks(live)
            owned(live)
            live.save_rail(force=True)
        finally:
            close_copy()
        try:
            open_copy(project)
            set_mixer(live, False)
            rail(visible)
            with live.mixer_for_read(), report_window(live):
                try:
                    all_view()
                    strips = live.strips()
                finally:
                    select_mode(live, "mixerPresentationTracks")
        finally:
            close_copy()
        by_name = {n: [s for s in strips if s["name"] == n] for n in (source, peer, parallel, wrong)}
        src, other, sender, bad = (v[0] for v in by_name.values() if len(v) == 1)
        routes = [dict(kind="bus", number=b) for b in buses]
        verify_returns(strips, parallel, returns, buses)
        if (src["output"] != dict(kind="stereo_output") or src["sends"] or other["output"] != src["output"]
                or bad["output"] != routes[0] or buses[0] == buses[1] or any(label in full for label in returns)):
            raise RuntimeError("unexpected source, output or mixer-only returns")
        occupied = [r for s in strips for r in [s["input"], s["output"], *[x[0] for x in s["sends"]]]]
        missing = next(b for b in range(7, 257) if dict(kind="bus", number=b) not in occupied)
        return dict(expected=full, arranged=arranged, visible=visible, hidden=hidden, duplicate=duplicate,
                    stacks=["Session Outer", "Session Inner"], shared_indices=[first, first+1],
                    source=source, peer=peer, parallel=parallel, buses=buses, missing_bus=missing,
                    shared_channel=channels[shared], returns=dict(zip(returns, buses)), strips=strips,
                    wrong_route=dict(track=wrong, actual=routes[0], expected=src["output"]),
                    missing_subgroup=dict(track=source, bus=missing), flat_sha256=population["sha256"],
                    flat_names=population["names"])

    seed, flat, routed, project = [folder / (name + ".logicx") for name in
                                   ("Seed", "Flat", "Returns", "Session")]
    for path in (seed, flat, routed, project):
        if path.exists() != path.with_suffix(".json").is_file():
            raise RuntimeError(f"incomplete cache entry: {path}")
    if live.osa("get count of documents") != "0":
        raise RuntimeError("need Logic with no open documents")
    live.pinned_document = None
    initial = stage("Seed", digest(FIXTURE), create_seed)
    originals = [r["channel"] for r in initial["rows"]]
    count = tracks - len(originals) - 3
    if count < 12:
        raise RuntimeError("need room for twelve new audio tracks")
    names = [f"Session {i:03}" for i in range(1, count+1)]
    source, peer, parallel, wrong, shared, *rest = names
    hidden, members, twins = rest[:2], rest[2:5], rest[5:7]
    duplicate = "Session Twin"
    returns = ["Session Room", "Session Delay"]
    population = stage("Flat", initial["sha256"], create_flat)
    channels = {r["name"]: r["channel"] for r in population["rows"] if r["name"] in names}
    if len(set(channels.values())) != count or None in channels.values():
        raise RuntimeError("audio channel identity changed")
    routed_info = stage("Returns", population["sha256"], create_returns)
    buses = routed_info["buses"]
    return stage("Session", routed_info["sha256"], create_session)


def routes_on_disk(project, *, by_owner=False):
    # offline_read supplies channel controls. Resolve output UUIDs and send words
    # from the saved mixer records as in OfflineProjectEditor+Routing.
    best, slots = {}, {}
    inputs = None
    for tag, owner, key, data in records(project):
        if tag == b"OCuA" and key == 65535 and len(data) > max(200, len(best.get(owner, b""))):
            best[owner] = data
        elif (tag == b"nCuA" and inputs is None and len(data) > 132
              and len(data) == 132 + 4 * int.from_bytes(data[26:28], "little")):
            inputs = int.from_bytes(data[36:38], "little")
        elif tag == b"UCuA" and key <= 2 and 76 <= len(data) < 128:
            slots.setdefault(owner, []).append((int.from_bytes(data[6:8], "little"),
                                                int.from_bytes(data[20:22], "little")))
    labels = {o: p[60:92].split(b"\0")[0].decode(errors="replace").strip() for o, p in best.items()}
    identity = {o: (o, label) if by_owner else label for o, label in labels.items()}
    destinations = {p[-48:-32]: identity[o] for o, p in best.items() if any(p[-48:-32])}
    if by_owner and len(destinations) != sum(any(p[-48:-32]) for p in best.values()):
        raise RuntimeError("ambiguous routing destination")
    outputs, sends = {}, {}
    for o, p in best.items():
        if p[24:26] == b"\1\1":
            key = o if by_owner else labels[o]
            if key in outputs:
                raise RuntimeError("ambiguous strip label, require owner identities")
            outputs[key] = destinations.get(p[-32:-16], "unknown" if any(p[-32:-16]) else None)
            if slots.get(o) and not inputs:
                raise RuntimeError("no device input count for saved sends")
            words = [(slot, word - inputs + 1) for slot, word in sorted(slots.get(o, []))]
            sends[key] = (labels[o], p[-16:].hex(), words) if by_owner else [word for _, word in words]
    return outputs, sends


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--binary", required=True)
    parser.add_argument("--out", required=True, type=Path)
    args = parser.parse_args()
    args.out.mkdir(parents=True, exist_ok=True)
    live = Live(args.binary, args.out.resolve(), False)
    live.L = SimpleNamespace(**vars(live.L))
    live.L.matches = lambda text, key: bool(text) and label_matches(text, live.labels[key])

    def timeout(*_):
        raise TimeoutError("session build deadline")

    signal.signal(signal.SIGALRM, timeout)
    signal.alarm(580)
    try:
        build(live, args.out)
    except Exception as exc:
        print("FAIL session_build", unexpected(live, exc))
        print("RESULT 0/1")
        return 1
    finally:
        signal.alarm(0)
        if live.server:
            live.server.stdin.close()
            try:
                live.server.wait(10)
            except subprocess.TimeoutExpired:
                live.server.kill()
                live.server.wait()
        live.record.close()
    print("PASS session_build")
    print("RESULT 1/1")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
