#!/usr/bin/env python3
"""One disposable, saved Desktop project. The oracle reads AX and ProjectData directly."""
import argparse
from collections import Counter
import json
from pathlib import Path
import shutil
import signal
import struct
import subprocess
import tempfile
import time

from recipe_runner import FIXTURE, Live
from probe_302 import (ProbeDeadline, checking, control_notes, diagnostic, document_count, event_table,
                       live_events, location, observed_call, open_events, record_take, select, selected_regions)

NAME = "Lane302Test"
OP = "midi.transform_region"
POINTS = ("preview", "stale-plan", "velocity", "duplicate", "complete-difference", "apply-collateral", "saved-copy", "no-replay",
          "preserved-user-edit", "interruption", "recovery", "scale-velocity", "transpose", "second-region", "cleanup")


def note_record(data, count):
    hits, offset = [], 24
    while offset + 36 <= len(data):
        size, = struct.unpack_from("<I", data, offset + 28)
        if (data[offset:offset+4] == b"qSvE" and size == count*32 + 16
                and data[offset+36] == 0x90 and data[offset+36+count*32] == 0xf1):
            hits.append(offset + 36)
        offset += size + 36
    if offset != len(data) or len(hits) != 1:
        raise RuntimeError(f"expected one {count}-note record, saw {len(hits)}")
    return hits[0]


def fixture(path):
    control_notes(path)
    data = bytearray(path.read_bytes())
    start = note_record(data, 1000)
    # Keep the first identical pair. Two other notes provide independently
    # observable, distinct slider values for the requested and manual edits.
    rows = bytearray()
    for i, (pitch, velocity) in enumerate(((60, 100), (60, 100), (64, 91), (67, 92))):
        row = data[start:start+32]
        struct.pack_into("<I", row, 4, 38400 + max(0, i-1)*480)
        row[11:13] = bytes([velocity, pitch])
        rows.extend(row)
    data[start:start+32000] = rows
    struct.pack_into("<I", data, start-8, 144)
    struct.pack_into("<I", data, 16, len(data)-24)
    path.write_bytes(data)


def saved(path):
    data = path.read_bytes()
    start = note_record(data, 4)
    return Counter((struct.unpack_from("<I", data, i+4)[0], struct.unpack_from("<I", data, i+28)[0],
                    data[i+12], data[i+11], data[i] & 15) for i in range(start, start+128, 32))


def change(before, pitch, old, new):
    key, = [k for k in before if k[2:4] == (pitch, old)]
    after = before.copy()
    after[key] -= 1
    after[(*key[:3], new, key[4])] += 1
    return +after


def choose(it, pitch, occurrence=0):
    table = event_table(it, 4)
    matches = [row for row in it.get(table, "AXRows")
               if it.get(it.ax.children(it.ax.children(row)[5])[0], "AXValue") == pitch]
    row = matches[occurrence]
    it.ax.set(table, "AXSelectedRows", [row])
    time.sleep(.15)
    if list(it.get(table, "AXSelectedRows") or []) != [row]:
        raise RuntimeError("selection did not stick")
    return row


def transform(it, action, **params):
    body, refused = observed_call(it, OP, dict(action=action, **params))
    if refused:
        raise RuntimeError(f"{action} {body}")
    return body


def preview(it):
    read, failed = observed_call(it, "midi.read_selected_region_events")
    if failed or not read.get("canonical_notes_complete"):
        raise RuntimeError(f"exact read unavailable {read.get('reason')}")
    return transform(it, "preview", region_ref=read["region_ref"], velocity=91)


def fixture_note(disk, pitch):
    (tick, length, number, velocity, channel), = [key for key in disk if key[2] == pitch]
    return dict(start_tick=tick-38400, length=length, pitch=number, velocity=velocity, channel=channel+1)


def preview_matches(plan, disk):
    first = fixture_note(disk, 60)
    return (plan.get("occurrence") == 2 and plan.get("write_attempted") is False
            and plan.get("before") == first and plan.get("after") == dict(first, velocity=91)
            and plan.get("ppq") == 960 and plan.get("selected_count") == 1
            and plan.get("note_count") == sum(disk.values()))


def collateral_detected(reply, disk):
    old = fixture_note(disk, 64)
    return (reply.get("verified") is False and reply.get("observed_delta") ==
            {"missing": [old], "unexpected": [dict(old, velocity=92)]})


def interrupt(it, key, velocity):
    request = it.submit("tools/call", {"name": "logic_midi", "arguments": {"command": "transform_region",
                        "params": dict(action="apply", plan_ref=key, save_project=True)}})
    table = event_table(it, 4)
    deadline = time.monotonic()+60
    while time.monotonic() < deadline:
        for row in it.get(table, "AXRows"):
            cells = it.ax.children(row)
            if (it.get(it.ax.children(cells[5])[0], "AXValue") == 60
                    and it.get(it.ax.children(cells[6])[0], "AXValueDescription") == str(velocity)):
                it.server.stdin.write(json.dumps({"jsonrpc": "2.0", "method": "notifications/cancelled",
                    "params": {"requestId": request, "reason": "interrupt after observed change"}})+"\n")
                it.server.stdin.flush()
                message = it.receive(request, limit=30)
                it.note(cancelled_after_observed_edit=request, cancellation_reply=message)
                if message.get("error", {}).get("code") != -32800:
                    text = message["result"]["content"][0]["text"]
                    if json.loads(text).get("phase") != "apply_interrupted":
                        raise RuntimeError(f"cancellation not confirmed {text}")
                return
        time.sleep(.025)
    raise RuntimeError("no visible change to interrupt")


def collateral_during_apply(it, path):
    select(it, NAME)
    selected = choose(it, 60, 1)
    table = event_table(it, 4)
    def slider(row):
        return it.ax.children(it.ax.children(row)[6])[0]
    peer, = [row for row in it.get(table, "AXRows")
             if it.get(it.ax.children(it.ax.children(row)[5])[0], "AXValue") == 64]
    source, other = slider(selected), slider(peer)
    raw = it.get(source, "AXValue")
    before, disk = live_events(it, 4), saved(path)
    if it.get(source, "AXValueDescription") != "100" or it.get(other, "AXValueDescription") != "92" or raw is None:
        raise RuntimeError("collateral baseline unavailable")
    key = preview(it)["plan_ref"]
    request = it.submit("tools/call", {"name": "logic_midi", "arguments": {"command": "transform_region",
                        "params": dict(action="apply", plan_ref=key, save_project=True)}})
    end = time.monotonic()+60
    while it.get(source, "AXValueDescription") != "91":
        if time.monotonic() >= end:
            raise RuntimeError("target did not change")
        time.sleep(.01)
    if (list(it.get(table, "AXSelectedRows") or []) != [selected] or slider(peer) != other
            or [it.get(r, "AXDescription") for r in selected_regions(it)] != [NAME]):
        raise RuntimeError("lost collateral control")
    it.ax.set(other, "AXValue", raw)
    # One write is one step (13.0.1): 92 stands at 93 afterwards, not at 100.
    end = time.monotonic()+2
    while it.get(other, "AXValueDescription") == "92" and time.monotonic() < end:
        time.sleep(.01)
    moved = int(it.get(other, "AXValueDescription"))
    if moved == 92:
        raise RuntimeError("the peer did not change")
    message = it.receive(request, limit=90)
    it.note(collateral_apply_reply=message)
    result = message["result"]
    body = json.loads(result["content"][0]["text"])
    old = fixture_note(disk, 64)
    delta = {"missing": [old], "unexpected": [dict(old, velocity=moved)]}
    actual = live_events(it, 4)
    return (result.get("isError") is True and body.get("phase") == "apply_mismatch"
            and body.get("verified") is False and body.get("observed_delta") == delta
            and actual == change(change(before, 60, 100, 91), 64, 92, moved)
            and saved(path) == change(change(disk, 60, 100, 91), 64, 92, moved),
            f"reply={body} observed={actual}")


def measure(it, path, results):
    it.apart = False
    it.fit_rail()
    it.learn()
    record_take(it)
    second, = [n for n in it.read_region_names() if n != NAME]
    open_events(it, second)
    other = live_events(it, 2)
    select(it, NAME)
    before, disk = live_events(it, 4), saved(path)
    wanted, written = change(before, 60, 100, 91), change(disk, 60, 100, 91)
    owner = selected_regions(it)
    row = choose(it, 60, 1)
    plan = preview(it)
    key = plan["plan_ref"]
    results["preview"] = (preview_matches(plan, disk)
                          and live_events(it, 4) == before and saved(path) == disk, str(plan))
    with checking(it, results, "stale-plan"):
        choose(it, 67)
        stale, failed = observed_call(it, OP, dict(action="apply", plan_ref=key, save_project=True))
        results["stale-plan"] = (failed and stale.get("phase") == "stale_plan"
                                 and live_events(it, 4) == before and saved(path) == disk, str(stale))
    row = choose(it, 60, 1)
    key = preview(it)["plan_ref"]
    receipt = transform(it, "apply", plan_ref=key, save_project=True)
    after = live_events(it, 4)
    results["velocity"] = (receipt.get("verified") is True and receipt.get("phase") == "applied"
                           and after == wanted, str(after))
    owner_preserved = selected_regions(it) == owner
    with checking(it, results, "duplicate"):
        selected = list(it.get(event_table(it, 4), "AXSelectedRows") or [])
        results["duplicate"] = (after == wanted and selected == [row]
            and it.get(it.ax.children(it.ax.children(row)[6])[0], "AXValueDescription") == "91", str(after))
    with checking(it, results, "saved-copy"):
        actual = saved(path)
        results["saved-copy"] = (actual == written, str(actual))
    if after != wanted:
        raise RuntimeError(f"unexpected first edit {after}")
    # An independent edit to the unselected third note, using Logic's own slider units.
    target, donor = [it.ax.children(it.ax.children(choose(it, p))[6])[0] for p in (64, 67)]
    it.ax.set(target, "AXValue", it.get(donor, "AXValue"))
    time.sleep(.3)
    it.save_rail(force=True)
    select(it, NAME)
    if live_events(it, 4) != change(wanted, 64, 91, 92):
        raise RuntimeError("manual edit did not persist")
    # Challenge the production verifier with a saved collateral change
    # before it takes its independent status observation of the committed plan.
    with checking(it, results, "complete-difference"):
        checked = transform(it, "status", plan_ref=key)
        results["complete-difference"] = (owner_preserved and checked.get("phase") == "apply_mismatch"
            and collateral_detected(checked, disk) and saved(path) == change(written, 64, 91, 92), str(checked))
    with checking(it, results, "no-replay"):
        replay, failed = observed_call(it, OP, dict(action="apply", plan_ref=key, save_project=True))
        results["no-replay"] = (failed and replay.get("phase") == "stale_plan"
                                and replay.get("write_attempted") is False
                                and live_events(it, 4) == change(wanted, 64, 91, 92), str(replay))
    restored = transform(it, "compensate", plan_ref=key, save_project=True)
    user = change(before, 64, 91, 92)
    final = live_events(it, 4)
    results["preserved-user-edit"] = (restored.get("phase") == "restored" and final == user
                                      and saved(path) == change(disk, 64, 91, 92), str(final))
    with checking(it, results, "interruption", "recovery"):
        choose(it, 60, 1)
        # The original 91 donor now has velocity 92.
        read, failed = observed_call(it, "midi.read_selected_region_events")
        if failed:
            raise RuntimeError("recovery baseline unavailable")
        token = transform(it, "preview", region_ref=read["region_ref"], velocity=92)["plan_ref"]
        interrupt(it, token, 92)
        status = transform(it, "status", plan_ref=token)
        interrupted = live_events(it, 4)
        results["interruption"] = (status.get("phase") == "apply_interrupted"
                                   and interrupted == change(user, 60, 100, 92), str(status))
        it.save_rail(force=True)
        select(it, NAME)
        recovery = transform(it, "compensate", plan_ref=token, save_project=True)
        results["recovery"] = (recovery.get("phase") == "restored" and live_events(it, 4) == user
                               and saved(path) == change(disk, 64, 91, 92), str(recovery))
    for point, request in (("scale-velocity", {"scale_percent": 50, "pivot": 72}),
                           ("transpose", {"semitones": 1})):
        with checking(it, results, point):
            select(it, NAME)
            choose(it, 60, 1)
            baseline, failed = observed_call(it, "midi.read_selected_region_events")
            if failed or live_events(it, 4) != user:
                raise RuntimeError("scalar baseline changed")
            token = transform(it, "preview", region_ref=baseline["region_ref"], **request)["plan_ref"]
            receipt = transform(it, "apply", plan_ref=token, save_project=True)
            actual = live_events(it, 4)
            wanted = change(user, 60, 100, 86)
            if point == "transpose":
                wanted = user.copy()
                old, = [k for k in user if k[2] == 60]
                wanted[old] -= 1
                wanted[old[0], old[1], 61, 100, old[4]] += 1
            undo = transform(it, "compensate", plan_ref=token, save_project=True)
            results[point] = (receipt.get("verified") is True and actual == wanted
                              and undo.get("phase") == "restored" and live_events(it, 4) == user, str(actual))
    with checking(it, results, "apply-collateral"):
        results["apply-collateral"] = collateral_during_apply(it, path)
    select(it, second)
    actual = live_events(it, 2)
    results["second-region"] = (other == actual, str(actual))


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--binary", required=True)
    parser.add_argument("--out", required=True, type=Path)
    args = parser.parse_args()
    out = args.out.resolve()
    out.mkdir(parents=True, mode=0o700, exist_ok=True)
    out = Path(tempfile.mkdtemp(prefix="probe-303-", dir=out))
    it = Live(args.binary, out, False)
    it.copy = out / "Observation.logicx"
    it.pinned_document = str(it.copy)
    results = dict.fromkeys(POINTS)
    problem = "not reached"

    def timeout(*_):
        raise ProbeDeadline("probe deadline")

    signal.signal(signal.SIGALRM, timeout)
    signal.alarm(500)
    opened = False
    try:
        if document_count():
            raise RuntimeError("a document is already open")
        shutil.copytree(FIXTURE, it.copy)
        path = it.copy / "Alternatives/000/ProjectData"
        fixture(path)
        opened = True
        subprocess.run(["open", "-b", "com.apple.logic10", str(it.copy)], check=True, timeout=30)
        it.bring("com.apple.logic10")
        it.ready()
        it.start()
        it.call("navigate.capture_markers")
        measure(it, path, results)
    except Exception as exc:
        problem = diagnostic(it, exc) if opened and not isinstance(exc, TimeoutError) else location(exc)
    finally:
        signal.alarm(90)
        try:
            if it.server:
                try:
                    it.server.stdin.close()
                except BrokenPipeError:
                    pass
                try:
                    it.server.wait(12)
                except subprocess.TimeoutExpired:
                    it.server.kill()
                    it.server.wait(3)
            if opened:
                subprocess.run(["osascript", "-e", 'tell application "Logic Pro" to close (every document whose path is '
                                + json.dumps(str(it.copy)) + ') saving no'], check=True, timeout=20)
                if document_count() != 0:
                    raise RuntimeError("could not confirm closure")
            if it.copy.exists():
                shutil.rmtree(it.copy)
            results["cleanup"] = (True, "")
        except Exception as exc:
            results["cleanup"] = (False, location(exc))
        it.record.close()
        signal.alarm(0)
    passed = 0
    for key, value in results.items():
        ok, why = value or (False, problem)
        passed += int(ok)
        print(f"PASS {key}" if ok else f"FAIL {key} " + " ".join(why.split())[:500])
    print(f"RESULT {passed}/{len(results)}")
    return int(passed != len(results))


if __name__ == "__main__":
    raise SystemExit(main())
