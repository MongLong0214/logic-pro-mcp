#!/usr/bin/env python3
"""#2010. Run under logic-run.sh on an empty host with a probe-enabled binary.

One serial request per observation interval. The server records receipt, not
the client's send time. Never infer placement from a tool result or a delay.
"""
import argparse
from contextlib import nullcontext
import json
import os
from pathlib import Path
import select
import shutil
import subprocess
import sys
import tempfile
import time

from probe_automation_interruptions import Probe, logic, popup_ids
from recipe_runner import FIXTURE, LEDGER, added, fill, label_matches, read_table


TABLE = read_table()
LABELS = json.loads(LEDGER.read_text())["labels"]
CHORD = LABELS["chordTrackChordGroupFormat"]
OPS = """edit.create_region edit.quantize edit.write_chord navigate.delete_marker
navigate.toggle_view mixer.set_output_verified mixer.set_input_bus_verified
mixer.set_send_output_verified mixer.set_send_mode_verified mixer.ensure_aux_bus_verified
mixer.remove_aux_bus_verified mixer.insert_plugin mixer.remove_plugin
plugins.get_inventory tracks.list_library project.new""".split()
EOF_OPS = {"edit.create_region", "mixer.set_output_verified", "mixer.insert_plugin"}
ROWS = {r["op"]: r for r in TABLE["recipes"] if r["op"] in OPS}
ROWS["mixer.set_input_bus_verified"] = dict(state="bus_input", read="strip0.input", params={
    "target_ref": "$strip0", "destination": {"kind": "bus", "number": 6},
    "expected_current": {"kind": "bus", "number": 5}, "replace_existing": True})
ROWS["tracks.list_library"] = dict(read="library_visible")
ROWS["plugins.get_inventory"] = dict(ROWS["plugins.get_inventory"], params={"track": 0, "reveal_mixer": True})
AUX_NAME = ROWS["mixer.ensure_aux_bus_verified"]["params"]["name"]
RETRIES = 5
# Prefer exercising dismissal with an open popup. Some paths use an AX
# control or have no visible menu session, so retry at guarded dispatch.
POPUP_OPS = {op for op in OPS if op.startswith("mixer.")} | {
    "edit.create_region", "edit.quantize", "navigate.delete_marker"}


def agrees(op, old, new, body):
    """Compare observed fields, never the requested target or success flag."""
    if body.get("cancel_received") != "after_change":
        return False
    if op == "edit.create_region":
        return (added(old, new) == [body["name"]] and not added(new, old)
                and body["observed_track"] == 2 and body["observed_start_bar"] == 7
                and body["name_applied"] is (body["name"] == ROWS[op]["params"]["name"]))
    if op == "edit.quantize":
        return body["after"] == new["grid"] and body["before"] == old["grid"]
    if op == "edit.write_chord":
        chord, = added(old, new)
        name, = body["observed_at_bar"]
        return (not added(new, old) and body["created_at_bar"] == ROWS[op]["params"]["bar"]
                and bool(name) and any(chord == fmt.replace("%@", name)
                                       for fmt in [CHORD["canonical"], *CHORD["variants"]])
                and body.get("steps_confirmed", []) in ([], ["root"], ["root", "quality"], ["root", "quality", "bass"]))
    if op == "navigate.delete_marker":
        return (added(new, old) == [body["target_name"]] and not added(old, new)
                and body["marker_count_after"] == len(new) and body["marker_count_before"] == len(old))
    if op == "navigate.toggle_view":
        return body["visible"] is new and old is not new
    if op == "project.new":
        if new["count"] == 0:
            return body["new_picked"] is True and body["choose_pressed"] is False and body["chooser_closed"] is True
        return (new["count"] == 1 and body["phase"] == "created_project_window_observed"
                and body["document_path"] == new["path"] and bool(body["selection"])
                and body["mandatory_track_created"] is new["has_tracks"])
    if op in ("mixer.set_input_bus_verified", "mixer.set_output_verified"):
        return body["after"] == new
    if op == "mixer.set_send_mode_verified":
        return body["after"] == new["mode"] and old["other"] == new["other"]
    if op == "mixer.set_send_output_verified":
        return len(new) == 1 and body["after"] == new[0][0]
    if op in ("mixer.ensure_aux_bus_verified", "mixer.remove_aux_bus_verified"):
        names, sends = new
        if op == "mixer.ensure_aux_bus_verified":
            aux = body["created_aux"]
            return (added(old[0], names) == [aux["name"]] and not added(names, old[0])
                    and len(sends) == 1 and sends[0][0] == {"kind": "bus", "number": aux["bus"]}
                    and body["checked_bus"] == aux["bus"]
                    and (aux["name"] == AUX_NAME or "name" in body.get("not_done", [])))
        return (body["connection_removed"] is True and len(old[1]) == 1 and not sends and AUX_NAME in old[0]
                and body["aux_removed"] is (AUX_NAME not in names)
                and names == [n for n in old[0] if not body["aux_removed"] or n != AUX_NAME])
    if op in ("mixer.insert_plugin", "mixer.remove_plugin"):
        return (sorted(n for n in body["slots_before"] if n) == sorted(n for n, _ in old)
                and sorted(n for n in body["slots_after"] if n) == sorted(n for n, _ in new))
    if op == "plugins.get_inventory":
        return (body["complete"] is True and body["mixer_reveal_attempted"] is True
                and sorted(p["name"] for p in body["plugins"] if p["occupied"]) == sorted(new))
    if op == "tracks.list_library":
        names, = body["presetsByCategory"].values()
        return bool(names) and names == new and new == old
    raise ValueError(op)


def exchange(host, op, params, side):
    tool, command = op.split(".")
    trigger = "choice" if side == "after" else "route"
    with (host.out / "server.stderr").open("rb") as log:
        log.seek(0, 2)  # discard initialization and recipe setup
        request = host.submit("tools/call", {"name": "logic_" + tool, "arguments": {
            "command": command, "params": params}})
        events = []
        pending = b""

        def drain():
            nonlocal pending
            *lines, pending = (pending + log.read()).split(b"\n")
            for line in lines:
                if line.startswith(b"menu-probe "):
                    _, stamp, kind = line.split()
                    events.append((int(stamp), kind.decode()))

        end = time.monotonic() + 90
        fired = False
        popup = []
        while time.monotonic() < end:
            drain()
            ready = any(kind == trigger for _, kind in events)
            if ready and host.seek_popup and not any(kind == "choice" for _, kind in events):
                popup = sorted(host.open_popups())
                ready = bool(popup)
            if ready:
                if side == "eof":
                    host.server.stdin.close()
                else:
                    host.notify("notifications/cancelled", {"requestId": request, "reason": "menu probe"})
                fired = True
                break
            if select.select([host.server.stdout], [], [], 0.001)[0]:
                break
        body = {}
        error = None
        try:
            reply = host.receive(request, max(.1, end - time.monotonic()))
            if side == "eof" and fired:
                host.server.wait(timeout=10)
            body = json.loads(reply["result"]["content"][0]["text"])
            if not isinstance(body, dict):
                raise ValueError("missing receipt")
        except (TimeoutError, EOFError, ValueError, KeyError, IndexError, subprocess.TimeoutExpired) as exc:
            error = repr(exc)
        drain()
    return dict(events=events, fired=fired, popup_ids=popup, reply=body, error=error)


def judge(op, side, result):
    events = [kind for _, kind in result["events"]]
    received = result["fired"] and "cancel" in events and "route" in events
    late = received and "choice" in events and events.index("choice") < events.index("cancel")
    placed = received and late == (side == "after")
    result["placed"] = placed
    if result["error"]:
        return "failed"
    if received and "choice" in events[events.index("cancel")+1:]:
        result["error"] = "choice admitted after cancellation"
        return "failed"
    if not placed:
        result["reason"] = "wrong side" if received else "no witnessed cancellation on guarded route"
        return "not placed"
    before, after, body = result["before"], result["after"], result["reply"]
    try:
        if late:
            ok = agrees(op, before, after, body)
            if op == "plugins.get_inventory":
                ok = ok and not result["ui_before"]["mixer"] and result["ui_after"]["mixer"]
            if op == "tracks.list_library":
                ok = ok and not result["ui_before"]["library"] and not result["ui_after"]["library"]
        else:
            ok = (before == after and result["ui_before"] == result["ui_after"]
                  and body["state"] == "C" and body["error"] == "cancelled" and body["write_attempted"] is False)
    except (ValueError, KeyError, TypeError, IndexError, AttributeError) as exc:
        result["error"] = f"missing readback or step evidence: {exc!r}"
        return "failed"
    if not ok:
        result["error"] = "receipt, completed steps or independent readings disagree"
    return "passed" if ok else "failed"


def run_case(op, side, attempt):
    missed = []
    for _ in range(RETRIES + 1):
        try:
            result = attempt(op, side, not missed and side != "after" and op in POPUP_OPS)
            status = judge(op, side, result)
        except Exception as exc:
            result = dict(placed=False, error=repr(exc))
            status = "failed"
        if status != "not placed" or len(missed) == RETRIES:
            return dict(op=op, case=side, status=status, retries=missed, **result)
        missed.append(dict(events=result["events"], reason=result["reason"]))


class LiveMenu(Probe):
    def open_popups(self):
        return popup_ids(self.pid)

    def set_pane(self, name, wanted):
        button = self.pane(name)
        if button is None or self.get(button, "AXValue") not in (0, 1):
            raise RuntimeError(f"unreadable {name} control")
        if bool(self.get(button, "AXValue")) != wanted:
            self.ax.perform(button, "AXPress")
            if self.settle(name + "_visible", lambda x: x == wanted) != wanted:
                raise RuntimeError(f"cannot set {name} pane")
            time.sleep(.5)

    def grid(self):
        # notes2 calls save_rail and would save this copy. Read the selected
        # region's grid itself, without exporting or changing the selection.
        inspector = self.inside(9, "AXGroup", "mixerInspectorContext")
        if inspector is None or self.read_regions_selected() != 1:
            raise RuntimeError("expected one region and its inspector")
        for level in ("regionHelpKeyword", "quantizeModePopupValue", None):
            buttons = [(e, self.get(e, "AXDescription") or "") for e, _ in self.ax.walk(inspector, 7)
                       if self.get(e, "AXRole") == "AXButton"]
            values = [d.partition(", ")[2] for _, d in buttons
                      if ", " in d and label_matches(d.partition(", ")[0], LABELS["quantizeModePopupValue"])]
            if values:
                value, = values
                return dict(grid=value.strip(), regions=self.read_regions(), selected=self.read_regions_selected())
            if level is None:
                raise RuntimeError("unreadable quantize grid")
            if level == "regionHelpKeyword" and any(label_matches(d, LABELS["quantizeModePopupValue"]) for _, d in buttons):
                continue
            button, = [e for e, d in buttons if label_matches(d, LABELS[level])]
            self.ax.perform(button, "AXPress")
            time.sleep(.5)

    def patches(self):
        # Read Logic 13's Browser without selecting a patch or walking thousands of rows.
        def controls(root, depth=12):
            if depth:
                for e in self.ax.children(root):
                    yield e
                    if self.get(e, "AXRole") not in ("AXList", "AXTable", "AXBrowser", "AXOutline"):
                        yield from controls(e, depth-1)

        self.set_pane("library", True)
        try:
            toggle, = [e for e in controls(self.window()) if self.get(e, "AXIdentifier") == "replaceOnSelectionButton"]
            table, = [e for e in controls(self.get(toggle, "AXParent")) if self.get(e, "AXRole") == "AXTable"]
            previous = 0
            for _ in range(8):
                rows = self.get(table, "AXRows") or []
                if rows and len(rows) == previous:
                    names = [next(self.get(e, "AXValue") for e, _ in self.ax.walk(row, 2)
                                  if self.get(e, "AXRole") == "AXStaticText" and self.get(e, "AXValue"))
                             for row in rows[:200]]
                    return names
                previous = len(rows)
                time.sleep(.7)
            raise RuntimeError("patch table did not settle")
        finally:
            self.set_pane("library", False)

    def documents(self):
        count = int(logic("count documents"))
        if count != self.read_document_count():
            raise RuntimeError("document count changed during reading")
        return dict(count=count, path=logic("get path of front document") if count else None,
                    has_tracks=bool(self.read_tracks()) if count else False)

    def observe(self, op):
        if op == "project.new":
            return self.documents()
        if op == "navigate.delete_marker":
            return self.read_markers()
        if op == "edit.quantize":
            return self.grid()
        if op == "tracks.list_library":
            return self.patches()
        if op == "plugins.get_inventory":
            with self.mixer_for_read():
                return self.read(ROWS[op]["read"])
        if op in ("mixer.ensure_aux_bus_verified", "mixer.remove_aux_bus_verified"):
            return self.read_aux_setup()
        return self.read(ROWS[op]["read"])

    def ui(self):
        if self.L.logic_pid() != self.pid or self.front() != "com.apple.logic10":
            raise RuntimeError("lost original frontmost Logic host")
        windows = self.get(self.app(), "AXWindows")
        if windows is None or self.overlays():
            raise RuntimeError("unreadable windows or open menu, sheet or dialog")
        # AX proxies can acquire new Python addresses between reads.
        import Quartz as q
        screen = q.CGWindowListCopyWindowInfo(q.kCGWindowListOptionOnScreenOnly, 0)
        if screen is None:
            raise RuntimeError("WindowServer unreadable")
        owned = [w for w in screen if w.get(q.kCGWindowOwnerPID) == self.pid]
        if any(w.get(q.kCGWindowLayer) == 101 for w in owned):
            raise RuntimeError("Logic menu remains open")
        state = dict(ax_windows=len(windows), windows=sorted(int(w[q.kCGWindowNumber]) for w in owned
                                                            if w.get(q.kCGWindowLayer) == 0))
        if not self.apart:
            if not self.owns_copy():
                raise RuntimeError("lost fixture")
            if not state["windows"]:
                raise RuntimeError("no visible project window")
            state.update(self.snapshot(), library=self.read_library_visible(), inspector=self.read_inspector_visible(),
                         editors=self.read_editors_visible(), playing=self.read_playing(), recording=self.read_recording())
        return state

    def owns_copy(self):
        return (logic("count documents") == "1"
                and Path(logic("get path of front document")).resolve() == self.copy)

    def prepare(self, op):
        self.apart = op == "project.new"
        if self.L.logic_pid() != self.pid or logic("count documents") != "0" or self.overlays():
            raise RuntimeError("need the original empty host without overlays")
        if not self.apart:
            subprocess.run(["open", "-b", "com.apple.logic10", str(self.copy)], check=True, timeout=15)
            self.bring("com.apple.logic10")
            self.ready()
            if not self.owns_copy() or self.read_playing() or self.read_recording() or self.overlays():
                raise RuntimeError("need only the stopped fixture")
        self.start()
        if not self.apart:
            self.call("navigate.capture_markers")
            self.learn()
        return self.parameters(op)

    def parameters(self, op):
        if op == "project.new":
            return {}
        row = ROWS[op]
        if op == "edit.quantize":
            self.set_pane("inspector", True)
            self.vertical_zoom(0.0)
        if op.startswith(("mixer.", "plugins.")):
            self.set_pane("mixer", True)
        if op == "tracks.list_library":
            self.set_pane("library", False)
        if "state" in row:
            self.steps([{"use": row["state"]}], TABLE["states"])
        if op == "plugins.get_inventory":
            self.set_pane("mixer", False)
        if op == "navigate.delete_marker":
            self.names["marker_new"] = self.last["navigate.create_marker"]["observed_marker_id"]
        if op == "mixer.set_send_mode_verified":
            mode = self.read_send0_mode()["mode"]
            self.names.update(mode_before=mode, mode_after="pre_fader" if mode != "pre_fader" else "post_pan")
        params = fill(row.get("params", {}), self.names)
        if op == "mixer.ensure_aux_bus_verified":
            preview, refused = self.call(op, params)
            if (refused or preview.get("outcome") != "preview" or preview.get("will_create_aux") is not True
                    or preview.get("write_attempted") is not False or preview.get("menu_closed") is not True):
                raise RuntimeError("missing fresh, closed allocation preview")
            params.update(confirmed=True, allow_create_aux=True, idempotency_key=preview["idempotency_key"],
                          confirmed_plan_hash=preview["confirmed_plan_hash"])
        return params

    def finish(self):
        if self.server:
            if not self.server.stdin.closed:
                self.server.stdin.close()
            try:
                self.server.wait(timeout=10)
            except subprocess.TimeoutExpired:
                self.server.terminate()
                self.server.wait(timeout=5)
            self.server.stdout.close()
        self.record.close()
        if self.L.logic_pid() != self.pid:
            raise RuntimeError("original Logic exited")
        if logic("count documents") != "0":
            if self.owns_copy() or (self.apart and self.created_document and logic("count documents") == "1"
                                    and logic("get path of front document") == self.created_document):
                # The evidence directory is per attempt. The single copy is its sibling.
                self.out = self.copy.parent
                self.close_own()
            else:
                raise RuntimeError("unidentified document left untouched")


def live_attempt(binary, out, pid, op, side, seek_popup):
    evidence = Path(tempfile.mkdtemp(prefix=f"{op}-{side}-", dir=out))
    host = LiveMenu(binary, evidence, False)
    host.pid, host.copy, host.seek_popup = pid, out / FIXTURE.name, seek_popup
    return dict(measure(host, op, side), evidence=str(evidence))


def measure(host, op, side):
    result = dict(events=[], fired=False, error=None)
    try:
        params = host.prepare(op)
        result["before"] = host.observe(op)
        result["ui_before"] = host.ui()
        result.update(exchange(host, op, params, side))
        if op == "project.new" and isinstance(result["reply"], dict):
            host.remember_created_document(result["reply"], result["reply"].get("state") == "C")
        # Check for leaks before any independent reader borrows or closes a pane.
        result["ui_after"] = host.ui()
        result["after"] = host.observe(op)
    except Exception as exc:
        result["error"] = repr(exc)
    finally:
        try:
            host.finish()
        except Exception as exc:
            result["error"] = f"{result['error'] or ''} cleanup: {exc!r}"
    return result


# Independent sample readings and wire receipts for --check. These go through
# the same stdio transport, log tail, retry policy and verdict as live calls.
BUS = {"kind": "bus", "number": 5}
STEREO = {"kind": "stereo_output"}
SAMPLES = {
    "edit.create_region": ([], ["untitled"], dict(name="untitled", name_applied=False,
                                                  observed_track=2, observed_start_bar=7)),
    "edit.quantize": (dict(grid="off"), dict(grid="quarter"), dict(before="off", after="quarter")),
    "edit.write_chord": ([], [CHORD["canonical"].replace("%@", "C major")], dict(created_at_bar=3, observed_at_bar=["C major"])),
    "navigate.delete_marker": (["old", "new"], ["old"], dict(marker_count_before=2, marker_count_after=1, target_name="new")),
    "navigate.toggle_view": (False, True, dict(visible=True)),
    "mixer.set_output_verified": (STEREO, BUS, dict(after=BUS)),
    "mixer.set_input_bus_verified": (BUS, dict(kind="bus", number=6), dict(after=dict(kind="bus", number=6))),
    "mixer.set_send_output_verified": ([], [[STEREO, False]], dict(after=STEREO)),
    "mixer.set_send_mode_verified": (dict(mode="post_pan", other=[]), dict(mode="pre_fader", other=[]),
                                     dict(after="pre_fader")),
    "mixer.ensure_aux_bus_verified": ([[], []], [["Aux"], [[BUS, False]]],
                                      dict(created_aux=dict(name="Aux", bus=5), checked_bus=5, not_done=["name"])),
    "mixer.remove_aux_bus_verified": ([["Recipe return"], [[BUS, False]]], [["Recipe return"], []],
                                      dict(connection_removed=True, aux_removed=False)),
    "mixer.insert_plugin": ([], [["Compressor", False]], dict(slots_before=[None], slots_after=["Compressor", None])),
    "mixer.remove_plugin": ([["Compressor", False]], [], dict(slots_before=["Compressor"], slots_after=[None])),
    "plugins.get_inventory": (["EQ"], ["EQ"], dict(complete=True, mixer_reveal_attempted=True,
                                                  plugins=[dict(name="EQ", occupied=True)])),
    "tracks.list_library": (["pad"], ["pad"], dict(presetsByCategory={"group": ["pad"]})),
    "project.new": (dict(count=0), dict(count=0), dict(new_picked=True, choose_pressed=False, chooser_closed=True)),
}

FAKE_SERVER = r"""
import json, sys
op, side, fault, body = json.loads(sys.argv[1])
request = json.loads(sys.stdin.readline())
assert request["method"] == "tools/call"
tool, command = op.split(".")
assert request["params"]["name"] == "logic_" + tool
assert request["params"]["arguments"]["command"] == command
def log(name, n):
    print("menu-probe", n, name, file=sys.stderr, flush=True)
log("route", 1)
if side == "after" or fault == "late":
    log("choice", 2)
if op == "mixer.ensure_aux_bus_verified":
    assert request["params"]["arguments"]["params"]["confirmed_plan_hash"] == "hash"
if fault != "no choice":
    line = sys.stdin.readline()
    if side == "eof":
        assert line == ""
    else:
        msg = json.loads(line)
        assert msg["method"] == "notifications/cancelled" and msg["params"]["requestId"] == request["id"]
    if fault != "finished":
        log("cancel", 3)
    if fault == "crossed":
        log("choice", 4)
if fault != "lost":
    print(json.dumps(dict(jsonrpc="2.0", id=request["id"], result=dict(content=[dict(text=json.dumps(body))]))))
"""


class FakeMenu(LiveMenu):
    """Replace only the host, recipe prerequisites and independent AX reads."""
    def __init__(self, out, server, old, new, side):
        self.out, self.server, self.number, self.buffer = out, server, 0, b""
        self.names = dict(track2="track", output0="output", strip0="strip", send0=0, receipt="receipt")
        self.last = {"navigate.create_marker": {"observed_marker_id": 3}}
        self.samples = iter([old, new])
        self.side = side

    def open_popups(self):
        return {42}

    def prepare(self, op):
        self.op = op
        return self.parameters(op)

    def steps(self, items, states):
        assert items[0]["use"] in states

    def call(self, op, params):
        assert op == "mixer.ensure_aux_bus_verified" and params["via"] == "send"
        return dict(outcome="preview", will_create_aux=True, write_attempted=False, menu_closed=True,
                    idempotency_key="key", confirmed_plan_hash="hash"), False

    def read_send0_mode(self):
        return {"mode": "post_pan"}

    def ui(self):
        return dict(library=False, mixer=self.op == "plugins.get_inventory" and self.number > 0 and self.side == "after")

    def read(self, what=None):
        return next(self.samples)

    documents = read_markers = grid = patches = read_aux_setup = read

    def mixer_for_read(self):
        return nullcontext()

    def set_pane(self, name, wanted):
        assert name in ("inspector", "mixer", "library")

    def vertical_zoom(self, value):
        assert value == 0

    def remember_created_document(self, reply, refused):
        pass

    def finish(self):
        pass


def fake_attempt(op, side, seek_popup=False, fault=""):
    old, new, receipt = SAMPLES[op]
    if side == "after" or fault == "late":
        body = dict(receipt, cancel_received="after_change")
    else:
        body = dict(state="C", error="cancelled", write_attempted=False)
        new = old
    with tempfile.TemporaryDirectory() as tmp:
        out = Path(tmp)
        with (out / "server.stderr").open("wb") as log:
            with subprocess.Popen([sys.executable, "-c", FAKE_SERVER, json.dumps([op, side, fault, body])],
                                  stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=log, text=True) as server:
                host = FakeMenu(out, server, old, new, side)
                host.seek_popup = seek_popup
                result = measure(host, op, side)
                if not server.stdin.closed:
                    server.stdin.close()
                return result


def check_edges():
    assert set(OPS) == set(ROWS) == set(SAMPLES)
    op = "edit.create_region"
    faults = iter(["late", ""])
    retried = run_case(op, "before", lambda o, s, popup: fake_attempt(o, s, popup, next(faults)))
    assert retried["status"] == "passed" and len(retried["retries"]) == 1
    for fault in ("finished", "no choice"):
        missed = run_case(op, "after", lambda o, s, popup: fake_attempt(o, s, popup, fault))
        assert missed["status"] == "not placed" and len(missed["retries"]) == RETRIES
    for fault in ("lost", "crossed"):
        assert judge(op, "before", fake_attempt(op, "before", fault=fault)) == "failed"
    clean = fake_attempt(op, "before", True)
    assert clean["popup_ids"] == [42]
    for change in (dict(after=["unexpected"]), dict(ui_after={"window": 1}),
                   dict(reply=dict(clean["reply"], write_attempted=True)), dict(reply={})):
        assert judge(op, "before", dict(clean, **change)) == "failed"
    for name in OPS:
        late = fake_attempt(name, "after")
        assert judge(name, "after", dict(late, after=None)) == "failed"
        assert judge(name, "after", dict(late, reply={"cancel_received": "after_change"})) == "failed"
    assert agrees("project.new", {}, dict(count=1, path="new", has_tracks=True), dict(
        cancel_received="after_change", phase="created_project_window_observed", document_path="new", selection="direct", mandatory_track_created=True))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--binary", type=Path)
    parser.add_argument("--only", help="comma-separated operation IDs or command names")
    parser.add_argument("--list", action="store_true")
    parser.add_argument("--check", action="store_true", help="offline fake-server checks")
    args = parser.parse_args()
    selected = {x.strip() for x in args.only.split(",")} if args.only is not None else set(OPS)
    unknown = selected - set(OPS) - {op.split(".")[1] for op in OPS}
    if unknown:
        parser.error(f"unknown commands {sorted(unknown)}")
    cases = [(op, side) for op in OPS if op in selected or op.split(".")[1] in selected
             for side in (["before", "after", "eof"] if op in EOF_OPS else ["before", "after"])]
    if args.list:
        for op, side in cases:
            print(op, side)
        return 0
    if args.check:
        check_edges()
        attempt = fake_attempt
    else:
        if not args.binary:
            parser.error("live mode requires --binary")
        binary = args.binary.resolve(strict=True)
        if b"LOGIC_MCP_MENU_PROBE" not in binary.read_bytes():
            parser.error("binary lacks menu probe logging")
        if logic("count documents") != "0":
            parser.error("need an empty running Logic host")
        import logic_live_ax
        pid = logic_live_ax.logic_pid()
        if not pid:
            parser.error("unreadable Logic pid")
        os.environ["LOGIC_MCP_MENU_PROBE"] = "1"
        out = Path(tempfile.mkdtemp(prefix="menu-interruptions-")).resolve()
        print(f"Evidence in {out}", file=sys.stderr)
        shutil.copytree(FIXTURE, out / FIXTURE.name)
        attempt = lambda op, side, popup: live_attempt(binary, out, pid, op, side, popup)
    placed = failed = 0
    for op, side in cases:
        start = time.monotonic()
        result = run_case(op, side, attempt)
        placed += result["placed"]
        failed += result["status"] == "failed"
        result["seconds"] = round(time.monotonic() - start, 3)
        print(json.dumps(result, ensure_ascii=False, default=str), flush=True)
    print(f"{placed} of {len(cases)} placed, {failed} failed")
    return int(bool(failed or placed != len(cases)))


if __name__ == "__main__":
    raise SystemExit(main())
