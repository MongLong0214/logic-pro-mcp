#!/usr/bin/env python3
"""#2010. Run under logic-run.sh on an empty host with a probe-enabled binary.

One serial request per observation interval. The server records receipt, not
the client's send time. Never infer placement from a tool result or a delay.
"""
import argparse
import ast
import hashlib
from contextlib import nullcontext
import json
import os
import plistlib
from pathlib import Path
import re
import select
import shutil
import signal
import subprocess
import sys
import tempfile
import time
import traceback

from probe_automation_interruptions import Probe, logic
from recipe_runner import FIXTURE, LEDGER, added, canonical, chord_rows, fill, fixture_files, label_matches, read_table, sha256


TABLE = read_table()
LABELS = json.loads(LEDGER.read_text())["labels"]
OPS = """edit.create_region edit.quantize edit.write_chord navigate.delete_marker
navigate.toggle_view mixer.set_output_verified mixer.set_input_bus_verified
mixer.set_send_output_verified mixer.set_send_mode_verified mixer.ensure_aux_bus_verified
mixer.remove_aux_bus_verified mixer.insert_plugin mixer.remove_plugin
plugins.get_inventory tracks.list_library project.new""".split()
# Both deadline placements share one child with the same admission timer.
DEADLINES = set(OPS)
LONG_DEADLINES = {"mixer.set_input_bus_verified", "mixer.set_output_verified", "mixer.set_send_output_verified",
                  "mixer.set_send_mode_verified", "mixer.ensure_aux_bus_verified", "mixer.remove_aux_bus_verified"}
LATE = {"after", "eof_after", "deadline_after"}
ROWS = {r["op"]: r for r in TABLE["recipes"] if r["op"] in OPS}
ROWS["mixer.set_input_bus_verified"] = dict(state="bus_input", read="strip0.input", params={
    "target_ref": "$strip0", "destination": {"kind": "bus", "number": 6},
    "expected_current": {"kind": "bus", "number": 5}, "replace_existing": True})
ROWS["tracks.list_library"] = dict(read="library_visible")
ROWS["plugins.get_inventory"] = dict(ROWS["plugins.get_inventory"], params={"track": 0, "reveal_mixer": True})
AUX_NAME = ROWS["mixer.ensure_aux_bus_verified"]["params"]["name"]
RETRIES = 1
# These paths must be interrupted while the popup is visible on every attempt.
POPUP_OPS = {op for op in OPS if op.startswith("mixer.")} | {
    "edit.create_region", "edit.quantize", "navigate.delete_marker", "project.new"}


def failure(exc):
    frames = traceback.extract_tb(exc.__traceback__)[-2:]
    where = " -> ".join(f"{Path(frame.filename).name}:{frame.lineno}" for frame in frames)
    return f"{where} {exc!r}"


def window_reading(host):
    def windows():
        items = host.get(host.app(), "AXWindows")
        if items is None:
            raise RuntimeError("AXWindows unavailable")
        result = []
        for w in items:
            row = {key: host.get(w, key) for key in ("AXTitle", "AXSubrole", "AXMain", "AXModal")}
            result.append(row)
            dialogs = list(host.get(w, "AXSheets") or [])
            if row["AXModal"] or row["AXSubrole"] in ("AXDialog", "AXSystemDialog"):
                dialogs.append(w)
            if dialogs:
                row["text"] = [host.get(e, "AXValue") or host.get(e, "AXTitle")
                               for dialog in dialogs for e, _ in host.ax.walk(dialog, 5)
                               if host.get(e, "AXRole") in ("AXStaticText", "AXButton")]
        return result

    seen = {}
    readers = dict(windows=windows, front=host.front)
    if not host.apart:
        readers.update(headers=host.read_tracks, strips=host.read_strip_names)
    for key, read in readers.items():
        try:
            seen[key] = read()
        except Exception as exc:
            seen[key] = failure(exc)
    return seen


def probe_image(binary):
    # Inspect the payload, but never pass its path to Popen.
    sibling = binary.with_name(binary.name + "-gated")
    image = sibling if sibling.exists() else binary
    data = image.read_bytes()
    digest = hashlib.sha256(data).hexdigest()
    if b"LOGIC_MCP_MENU_PROBE" not in data:
        raise RuntimeError(f"missing LOGIC_MCP_MENU_PROBE in {image} sha256={digest}")
    return dict(launcher=str(binary), image=str(image), sha256=digest,
                marker="LOGIC_MCP_MENU_PROBE", deadline_marker=b"LOGIC_MCP_MENU_PROBE_DEADLINE" in data)


def probe_ready(stderr):
    return re.search(rb"(?m)^menu-probe [0-9]+ ready\r?$", stderr) is not None


def patch_prefix(count, read):
    # LB-192. The first and last AXRows can be empty end caps. Compare
    # the same physical prefix (200 rows, including the first cap).
    names = []
    for i in range(min(200, count)):
        name = read(i)
        if name:
            names.append(name)
        elif i not in (0, count - 1):
            raise RuntimeError(f"unreadable Browser row {i}/{count}")
    if not names:
        raise RuntimeError("no readable Browser patches")
    return names


def agrees(op, old, new, body, deadline=False, destination=None):
    """Verify completed steps against independent observations and the resolved request."""
    if not deadline and body.get("cancel_received") != "after_change":
        return False
    if op == "edit.create_region":
        return (added(old, new) == [[body["name"], body["observed_track"], body["observed_start_bar"]]] and not added(new, old)
                and body["observed_track"] == 2 and body["observed_start_bar"] == 7
                and body["name_applied"] is (body["name"] == ROWS[op]["params"]["name"]))
    if op == "edit.quantize":
        target = LABELS["quantizeGridQuarterNote"]
        return (ROWS[op]["params"]["value"] == "1/4" and bool(old["grid"].strip())
                and not label_matches(old["grid"], target) and label_matches(new["grid"], target)
                and body["after"] == new["grid"] and body["before"] == old["grid"])
    if op == "edit.write_chord":
        changes = added(old, new)
        if len(changes) != 1 or added(new, old):
            return False
        bar, beat, name = changes[0]
        steps = body.get("steps_confirmed")
        if not steps or steps[0] != "create":
            return False
        steps = steps[1:]
        params = ROWS[op]["params"]
        return (bar == body.get("created_at_bar") == params["bar"]
                and beat == body.get("created_at_beat") == params.get("beat", 1)
                and bool(name.strip()) and body.get("observed_at_bar") == [name]
                and steps in ([], ["root"], ["root", "quality"], ["root", "quality", "bass"])
                and (name.split()[0] == params["root"].lower() if steps else name == "c major")
                and (len(steps) not in (1, 2) or name == params["root"].lower() + " " + params["quality"])
                and (len(steps) < 3 or changes[0] in ROWS[op]["expect"]["equals"])
                and (body.get("state") != "A" or len(steps) == 3))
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
        landed = isinstance(destination, dict) and old != new and new == destination
        if deadline and body["state"] == "B":   # the time ran out after the choice: made, and said to be unconfirmed
            return landed and body["destination"] == new and body["reason"] == "readback_unavailable" and body["write_attempted"] is True
        return landed and body["after"] == new
    if op == "mixer.set_send_mode_verified":
        return old["mode"] != new["mode"] and body["after"] == new["mode"] and old["other"] == new["other"]
    if op == "mixer.set_send_output_verified":
        return len(new) == 1 and (not old or old[0][0] != new[0][0]) and body["after"] == new[0][0]
    if op in ("mixer.ensure_aux_bus_verified", "mixer.remove_aux_bus_verified"):
        names, sends, source = new
        if op == "mixer.ensure_aux_bus_verified":
            aux = body["created_aux"]
            return (added(old[0], names) == [aux["name"]] and not added(names, old[0])
                    and len(sends) == 1 and sends[0][0] == {"kind": "bus", "number": aux["bus"]}
                    and body["checked_bus"] == aux["bus"]
                    and source == (sends[0][0] if aux["name"] == AUX_NAME else None)
                    and (aux["name"] == AUX_NAME or "name" in body.get("not_done", [])))
        return (body["connection_removed"] is True and len(old[1]) == 1 and not sends and AUX_NAME in old[0]
                and old[2] == old[1][0][0] == {"kind": "bus", "number": body["bus"]}
                and source == (None if body["aux_removed"] else old[2])
                and body["aux_removed"] is (AUX_NAME not in names)
                and names == [n for n in old[0] if not body["aux_removed"] or n != AUX_NAME])
    if op in ("mixer.insert_plugin", "mixer.remove_plugin"):
        slot = ROWS[op]["params"]["slot"]
        before, after = (None, "Compressor") if op == "mixer.insert_plugin" else ("Compressor", None)
        names = lambda slots: [entry[0] if entry else None for entry in slots]
        return (body["slot"] == slot and body["slots_before"] == names(old) and body["slots_after"] == names(new)
                and names(old)[slot] == before and names(new)[slot] == after
                and old[:slot] + old[slot+1:] == new[:slot] + new[slot+1:])
    if op == "plugins.get_inventory":
        return (body["complete"] is True and body["mixer_reveal_attempted"] is True
                and sorted(p["name"] for p in body["plugins"] if p["occupied"]) == sorted(new))
    if op == "tracks.list_library":
        names, = body["presetsByCategory"].values()
        return bool(names) and names == new and new == old
    raise ValueError(op)


def exchange(host, op, params, side):
    tool, command = op.split(".")
    trigger = "press" if side in LATE else "route"
    with (host.out / "server.stderr").open("rb") as log:
        log.seek(0, 2)  # discard initialization and recipe setup
        request = host.submit("tools/call", {"name": "logic_" + tool, "arguments": {
            "command": command, "params": params}})
        events = []
        samples = []
        origin = time.monotonic()
        host.deadline_origin = None
        host.deadline_timing = {}
        pending = b""

        def drain():
            nonlocal pending
            *lines, pending = (pending + log.read()).split(b"\n")
            for line in lines:
                if line.startswith(b"menu-probe "):
                    _, stamp, kind = line.split()
                    events.append((int(stamp), kind.decode()))
                    if kind == b"start":
                        host.deadline_origin = time.monotonic()

        seconds = 22 if op in LONG_DEADLINES else 8
        end = time.monotonic() + 90 + (seconds if side.startswith("deadline") else 0)
        fired = False
        popup = []
        while time.monotonic() < end:
            drain()
            ready = any(kind == trigger for _, kind in events)
            if ready and host.seek_popup:
                if any(kind == "choice" for _, kind in events):
                    break
                popup = sorted(host.open_popups())
                now = round((time.monotonic() - origin)*1000, 1)
                layers = getattr(host, "layers", [])
                if not samples or samples[-1]["layers"] != layers or popup:
                    samples.append(dict(ms=now, layers=layers, ids=popup))
                samples[-1]["until_ms"] = now
                ready = bool(popup)
            if ready:
                if side.startswith("deadline"):
                    if side not in LATE and any(kind == "choice" for _, kind in events):
                        break
                    host.expire(seconds, drain, events)
                elif side.startswith("eof"):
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
            if side.startswith("eof") and fired:
                host.server.wait(timeout=10)
            body = json.loads(reply["result"]["content"][0]["text"])
            if not isinstance(body, dict):
                raise ValueError("missing receipt")
            # A terminal request can still have an active worker owning UI cleanup.
            # Read-only timeouts omit underlying_operation_stopped. The Library
            # worker can still be closing its pane when the terminal reply arrives.
            drain()
            if (body.get("underlying_operation_stopped") is False or body.get("error") == "operation_timeout") and any(
                    k == "route" for _, k in events):
                while True:
                    drain()
                    if any(k == "released" for _, k in events):
                        break
                    if time.monotonic() >= end or host.server.poll() is not None:
                        raise TimeoutError("worker release not witnessed after terminal reply")
                    time.sleep(.02)
        except KeyboardInterrupt:
            drain()
            if host.record_probe:
                host.note(interrupted_exchange=op, side=side, fired=fired, reply=body,
                          event_ms=[(k, round((t-events[0][0])/1e6, 2)) for t, k in events],
                          deadline_timing=host.deadline_timing, popup_samples=samples)
            raise
        except (TimeoutError, EOFError, ValueError, KeyError, IndexError, subprocess.TimeoutExpired) as exc:
            error = failure(exc)
        drain()
    return dict(events=events, fired=fired, popup_ids=popup, popup_samples=samples,
                event_ms=[(kind, round((stamp-events[0][0])/1e6, 2)) for stamp, kind in events],
                deadline_timing=host.deadline_timing, reply=body, error=error)


def judge(op, side, result):
    events = [kind for _, kind in sorted(result["events"], key=lambda event: event[0])]
    interrupt = "deadline" if side.startswith("deadline") else "cancel"
    received = result["fired"] and interrupt in events and "route" in events and events.index("route") < events.index(interrupt)
    late = (received and "choice" in events and "press" in events
            and events.index("route") < events.index("choice") < events.index("press") < events.index(interrupt))
    placed = received and (late if side in LATE else "choice" not in events and "press" not in events)
    if op in POPUP_OPS and side not in LATE and not result.get("popup_ids"):
        placed = False
        result["reason"] = "no witnessed open popup"
    result["placed"] = placed
    if result["error"]:
        return "failed"
    if received and "choice" in events[events.index(interrupt)+1:]:
        result["error"] = "choice admitted after interruption"
        return "failed"
    if not placed:
        result.setdefault("reason", "wrong side" if received else "no witnessed interruption on guarded route")
        return "not placed"
    before, after, body = result["before"], result["after"], result["reply"]
    try:
        if late:
            ok = agrees(op, before, after, body, deadline=side == "deadline_after",
                        destination=result.get("destination"))
            if op == "edit.write_chord":
                ok = ok and result["ui_before"]["playhead"] == result["ui_after"]["playhead"]
            if op == "mixer.set_input_bus_verified":
                ok = ok and result["ui_before"]["regions_selected"] == result["ui_after"]["regions_selected"]
            if op == "plugins.get_inventory":
                ok = ok and not result["ui_before"]["mixer"] and result["ui_after"]["mixer"]
            if op == "tracks.list_library":
                ok = ok and not result["ui_before"]["library"] and not result["ui_after"]["library"]
        else:
            ok = (before == after and result["ui_before"] == result["ui_after"]
                  and body["state"] == "C" and body["error"] == ("operation_timeout" if side.startswith("deadline") else "cancelled")
                  and body["write_attempted"] is False and body.get("effect_unknown", False) is False)
    except (ValueError, KeyError, TypeError, IndexError, AttributeError) as exc:
        result["error"] = f"missing readback or step evidence: {failure(exc)}"
        return "failed"
    if not ok:
        result["error"] = "receipt, completed steps or independent readings disagree"
    return "passed" if ok else "failed"


def stale_reference_setup(result):
    return (not result.get("fired") and not result.get("events")
            and "no uniquely associated strip" in (result.get("error") or "")
            and (result.get("setup_track_reasons") == ["target_snapshot_stale"]
                 or result.get("setup_path_changed") is True)
            and not result.get("foreign_document") and "cleanup:" not in result["error"])


def run_case(op, side, attempt):
    missed = []
    for _ in range(RETRIES + 1):
        try:
            result = attempt(op, side, side not in LATE and op in POPUP_OPS)
            status = judge(op, side, result)
        except Exception as exc:
            result = dict(placed=False, error=failure(exc))
            status = "failed"
        if stale_reference_setup(result) and len(missed) < RETRIES:
            missed.append(dict(events=[], reason=result["error"], setup_track_reasons=result["setup_track_reasons"],
                               setup_path_changed=result.get("setup_path_changed")))
            continue
        # Replaying an unchanged, refused precondition cannot place an
        # interruption. Preserve its actual receipt instead of waiting twice.
        refusal = result.get("reply") or {}
        if not result.get("fired") and refusal.get("read_stage") == "grid_item_identity":
            result["reason"] = f"grid_item_identity: {refusal.get('read_status')}"
            return dict(op=op, case=side, status=status, retries=missed, **result)
        if not result.get("fired") and refusal.get("state") == "C" and refusal.get("write_attempted") is False:
            result["reason"] = f"refused before interruption: {refusal}"
            return dict(op=op, case=side, status=status, retries=missed, **result)
        if status != "not placed" or len(missed) == RETRIES:
            return dict(op=op, case=side, status=status, retries=missed, **result)
        missed.append(dict(events=result["events"], reason=result["reason"], popup_samples=result.get("popup_samples")))


class ForeignDocument(RuntimeError):
    pass


class LiveMenu(Probe):
    record_probe = False

    def expire(self, seconds, drain, events):
        if not any(kind == "start" for _, kind in events):
            raise RuntimeError("no shortened deadline start event for this command")
        # Only stop our own server, never Logic. Drain the admission log
        # after the OS confirms suspension so a raced choice cannot pass.
        try:
            self.server.send_signal(signal.SIGSTOP)
            _, status = os.waitpid(self.server.pid, os.WUNTRACED)
            if not os.WIFSTOPPED(status):
                raise RuntimeError("server did not suspend")
            drain()
            # Use the local receipt of the start event. DispatchTime and the
            # Python clock need not share an epoch. Server events judge order.
            if self.deadline_origin is None:
                raise RuntimeError("missing local start time")
            self.deadline_timing["suspended_ms"] = round((time.monotonic()-self.deadline_origin)*1000)
            if self.side == "deadline" and any(kind == "choice" for _, kind in events):
                return  # lost the race, never report an early timeout
            delay = self.deadline_origin + seconds + .08 - time.monotonic()
            if delay > 0:
                time.sleep(delay)
        finally:
            self.server.send_signal(signal.SIGCONT)
            self.deadline_timing["resumed_ms"] = round((time.monotonic()-self.deadline_origin)*1000)

    def wait_closed(self):
        # LB-188: the AX menu can disappear 190 ms before the popup window.
        end = time.monotonic() + 3
        while self.overlays() or self.open_popups():
            if time.monotonic() >= end:
                raise RuntimeError("AX overlay or popup window remained open")
            time.sleep(.05)

    def open_popups(self):
        import Quartz as q
        windows = q.CGWindowListCopyWindowInfo(q.kCGWindowListOptionOnScreenOnly, 0)
        if windows is None:
            raise RuntimeError("WindowServer unreadable")
        self.layers = sorted((int(w[q.kCGWindowNumber]), int(w[q.kCGWindowLayer]))
                             for w in windows if w.get(q.kCGWindowOwnerPID) == self.pid)
        if not self.apart and not self.layers:
            raise RuntimeError("no readable Logic window population")
        level = q.CGWindowLevelForKey(q.kCGPopUpMenuWindowLevelKey)
        popup = {wid for wid, layer in self.layers if layer == level}
        if not popup and self.op == "navigate.delete_marker" and self.seek_popup:
            # The toolbar can expose its menu before WindowServer publishes it.
            for control in self.marker_controls:
                if any(self.get(e, "AXRole") == "AXMenu" for e in self.ax.children(control)):
                    return {"AXMenu under Marker List Edit"}
        return popup

    def marker_windows(self):
        windows = self.get(self.app(), "AXWindows")
        if windows is None:
            raise RuntimeError("unreadable window list")
        return [w for w in windows if self.L.matches(
            re.split(r" [-–—] ", self.get(w, "AXTitle") or "")[-1], "markerListWindowTitle")]

    def marker_edit_controls(self):
        return [e for w in self.marker_windows()
                for e, _ in self.ax.walk(w, 8) if self.get(e, "AXRole") == "AXMenuButton"
                and any(self.L.matches(self.get(e, k), "markerListEditMenuButton")
                        for k in ("AXTitle", "AXDescription"))]

    def set_pane(self, name, wanted):
        button = self.pane(name)
        if button is None or self.get(button, "AXValue") not in (0, 1):
            raise RuntimeError(f"unreadable {name} control")
        if bool(self.get(button, "AXValue")) != wanted:
            self.ax.perform(button, "AXPress")
            if self.settle(name + "_visible", lambda x: x == wanted) != wanted:
                raise RuntimeError(f"cannot set {name} pane")
            time.sleep(.5)

    def grid(self, *, inspect_menu=None):
        # notes2 calls save_rail and would save this copy. Read the selected
        # region's grid itself, without exporting or changing the selection.
        inspector = self.inside(9, "AXGroup", "mixerInspectorContext")
        if inspector is None or self.read_regions_selected() != 1:
            raise RuntimeError("expected one region and its inspector")
        def children(e, role):
            return [x for x in self.ax.children(e) if self.get(x, "AXRole") == role]

        def matches(e, key):
            return (self.get(e, "AXRole") == "AXButton"
                    and label_matches(self.get(e, "AXDescription") or "", LABELS[key]))

        def describe(e):
            return dict(role=self.get(e, "AXRole"), description=self.get(e, "AXDescription"),
                        value=self.get(e, "AXValue"), frame=self.ax.frame(e))

        pressed = set()
        for _ in range(3):
            self.note(grid_candidates=[describe(e) for e, _ in self.ax.walk(inspector, 7)
                       if matches(e, "regionHelpKeyword") or matches(e, "quantizeModePopupValue")
                       or (self.get(e, "AXRole") == "AXButton" and label_matches(
                           (self.get(e, "AXDescription") or "").partition(", ")[0], LABELS["quantizeModePopupValue"]))])
            lists = children(inspector, "AXList")
            if len(lists) != 1:
                raise RuntimeError(f"Inspector lists={len(lists)}")
            self.note(inspector_tree=[(depth, describe(e)) for group in children(lists[0], "AXGroup")
                                      for header in children(group, "AXGroup")
                                      for e, depth in self.ax.walk(header, 7)])
            sections = []
            for group in children(lists[0], "AXGroup"):
                for header in children(group, "AXGroup"):
                    for scroll in children(header, "AXScrollArea"):
                        rows = self.ax.children(scroll)
                        for index, title in enumerate(rows):
                            if self.get(title, "AXRole") != "AXButton":
                                continue
                            label, _, name = (self.get(title, "AXDescription") or "").partition(", ")
                            if not name.strip() or not label_matches(label, LABELS["regionHelpKeyword"]):
                                continue
                            for disclosure in children(title, "AXButton"):
                                if self.get(disclosure, "AXDescription") == label:
                                    following = rows[index+1:]
                                    ends = [i for i, e in enumerate(following)
                                            if self.get(e, "AXRole") == "AXButton" and label_matches(
                                                (self.get(e, "AXDescription") or "").partition(", ")[0],
                                                LABELS["trackMenuBar"])]
                                    if following and len(ends) != 1:
                                        raise RuntimeError(f"Region boundaries={ends}")
                                    sections.append((self.ax.children(title) + following[:ends[0] if ends else 0],
                                                     disclosure, []))
                    buttons = children(header, "AXButton")
                    for button in buttons:
                        label = self.get(button, "AXDescription") or ""
                        if not label_matches(label, LABELS["regionHelpKeyword"]) or ", " in label:
                            continue
                        titles = [e for e in buttons if (self.get(e, "AXDescription") or "").startswith(label + ", ")
                                  and self.get(e, "AXDescription")[len(label)+2:].strip()]
                        static = any((self.get(t, "AXValue") or "").strip().casefold().startswith(label.casefold())
                                     for t in children(header, "AXStaticText"))
                        if len(titles) > 1:
                            raise RuntimeError("ambiguous Region title")
                        if static or titles:
                            sections.append((self.ax.children(header), button, titles))
            if len(sections) != 1:
                raise RuntimeError(f"Region sections={len(sections)}, see grid_candidates")
            contents, button, titles = sections[0]
            controls = [e for e in contents if e != button and e not in titles
                        and self.get(e, "AXRole") != "AXStaticText"]
            self.note(region_controls=[describe(e) for e in controls])
            level = "region"
            if controls:
                indices = [i for i, e in enumerate(controls) if matches(e, "quantizeModePopupValue")]
                if len(indices) != 1:
                    raise RuntimeError(f"Quantize headings={len(indices)}, see grid_candidates")
                level = "quantize"
                i = indices[0]
                button = controls[i]
                if i+1 < len(controls) and self.get(controls[i+1], "AXRole") == "AXGroup":
                    buttons = children(controls[i+1], "AXButton")
                    self.note(grid_buttons=[describe(e) for e in buttons])
                    parts = [(self.get(e, "AXDescription") or "").partition(", ") for e in buttons]
                    values = [v.strip() for d, _, v in parts if v.strip() and label_matches(d, LABELS["quantizeModePopupValue"])]
                    if len(buttons) != 2 or len(values) != 1 or self.read_regions_selected() != 1:
                        raise RuntimeError(f"unverified Region grid {parts}")
                    if inspect_menu:
                        popup, = [e for e, (d, _, v) in zip(buttons, parts)
                                  if v.strip() and label_matches(d, LABELS["quantizeModePopupValue"])]
                        return inspect_menu(inspector, popup, values[0])
                    return dict(grid=values[0], regions=self.read_regions(), selected=1)
            if level in pressed or self.get(button, "AXEnabled") == 0:
                raise RuntimeError(f"cannot expand {level}")
            pressed.add(level)
            self.ax.perform(button, "AXPress")
            time.sleep(.5)
        raise RuntimeError("unreadable quantize grid")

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
            previous = None
            samples = []
            began = time.monotonic()
            for attempt in range(12):
                # Reacquire the Browser, including its parent. A redraw can
                # retire the AXTable while the Library remains visible.
                toggles = [e for e in controls(self.window()) if self.get(e, "AXIdentifier") == "replaceOnSelectionButton"]
                parent = self.get(toggles[0], "AXParent") if len(toggles) == 1 else None
                tables = [] if parent is None else [e for e in controls(parent) if self.get(e, "AXRole") == "AXTable"]
                table = tables[0] if len(tables) == 1 else None
                status, rows = None, None
                if table is not None:
                    status, rows = self.ax.f["AXUIElementCopyAttributeValue"](table, "AXRows", None)
                    if status != 0:
                        rows = None
                same = previous is not None and previous[0] == table
                sample = dict(ms=round((time.monotonic()-began)*1000), toggles=len(toggles), tables=len(tables),
                              ax_status=status, rows=None if rows is None else len(rows), same_table=same)
                samples.append(sample)
                self.note(browser_sample=sample)
                if rows and same and previous[1] == len(rows):
                    def read(i):
                        cells = list(self.ax.walk(rows[i], 2))
                        for e, _ in cells:
                            if self.get(e, "AXRole") == "AXStaticText":
                                name = self.get(e, "AXValue")
                                if name:
                                    return name
                        if i not in (0, len(rows)-1):
                            self.note(browser_row=i, count=len(rows), cells=[
                                [level, self.get(e, "AXRole"), self.get(e, "AXDescription"),
                                 self.get(e, "AXValue")] for e, level in cells])
                        return None
                    try:
                        return patch_prefix(len(rows), read)
                    except RuntimeError as exc:
                        sample["error"] = failure(exc)
                        previous = None
                else:
                    previous = (table, len(rows)) if rows else None
                if attempt >= 7 and time.monotonic() - began >= 5.6:
                    break
                if attempt < 11:
                    time.sleep(.7 if previous is None else .25)
            raise RuntimeError(f"patch table did not settle: {samples}")
        except Exception:
            if getattr(self, "record_probe", False):
                self.browser_failure_window = window_reading(self)
                self.note(browser_failure_window=self.browser_failure_window)
            raise
        finally:
            self.set_pane("library", False)

    def match_bus_format(self, index, bus):
        def mode(strip):
            button, = [e for e in self.ax.children(strip) if self.get(e, "AXRole") == "AXButton"
                       and self.L.matches(self.get(e, "AXDescription") or "", "mixerChannelModeControl")]
            value = self.get(button, "AXValue")
            kind, = [k for k in ("pluginFormatMono", "pluginFormatStereo") if self.L.matches(value or "", k)]
            return button, kind

        def read():
            area = self.mixer_area()
            strip, _, _ = self.target_strip(index, area)
            receiver, = [e for _, e in self.named_strips(area) if self.strip(e)["input"] == bus]
            button, source = mode(strip)
            target = mode(receiver)[1]
            self.note(source_index=index, source_mode=source, bus=bus, receiver_mode=target)
            return button, source, target

        if bus.get("kind") != "bus" or not self.owns_copy():
            raise RuntimeError("need owned Bus setup")
        button, initial, target = read()
        if initial != target:
            self.ax.perform(button, "AXPress")
            time.sleep(.5)
            _, current, receiver = read()
            if current != target or receiver != target:
                raise RuntimeError(f"Bus format mismatch: {current}, {receiver}")

    def show_bus_receivers(self):
        from probe_slot_kinds import owned, require, select_mode
        window = owned(self)
        def shown():
            controls = [e for e, _ in self.ax.walk(window, 9) if self.get(e, "AXRole") == "AXCheckBox"
                        and self.L.matches((self.get(e, "AXDescription") or "").split("   ")[0],
                                           "trackHiddenViewControl")]
            require(len(controls) <= 1, "ambiguous hidden track control")
            return self.get(controls[0], "AXValue") if controls else None

        if shown() != 1:
            bar = self.get(self.app(), "AXMenuBar")
            track, = [e for e in self.ax.children(bar) if self.get(e, "AXTitle") == "Track"]
            toggle, = [item for menu in self.ax.children(track) for item in self.ax.children(menu)
                       if self.get(item, "AXTitle") == "Toggle Hide View"]
            require(self.get(self.app(), "AXFocusedWindow") == window and self.get(toggle, "AXEnabled") == 1,
                    "Toggle Hide View unavailable")
            self.ax.perform(toggle, "AXPress")
            time.sleep(.5)
        select_mode(self, "mixerPresentationAll")
        visible = shown()
        self.note(hidden_tracks_shown=visible, headers=self.read_tracks(), strips=self.read_strip_names())
        require(visible == 1, "hidden tracks are not exposed")

    def playhead(self):
        samples = []
        for _ in range(4):
            try:
                reading = self.playhead_sample()
                samples.append(reading)
                if len(samples) >= 2 and samples[-2] == reading:
                    return reading
            except (ValueError, RuntimeError) as exc:
                samples.append(failure(exc))
            time.sleep(.1)
        raise RuntimeError(f"playhead did not settle: {samples}")

    def playhead_sample(self):
        group, = [e for e, _ in self.ax.walk(self.window(), 12)
                  if self.get(e, "AXRole") == "AXGroup"
                  and self.L.matches(self.get(e, "AXDescription"), "playheadPositionGroupLabel")]
        values = [(self.get(e, "AXDescription"), self.get(e, "AXValue"))
                  for e, _ in self.ax.walk(group, 8) if self.get(e, "AXRole") == "AXSlider"]
        if not any(self.L.matches(label, "barSliderLabel") for label, _ in values) or any(
                value is None for _, value in values):
            raise RuntimeError(f"playhead unreadable: {values}")
        return values

    def chord_lane(self):
        lanes, headers = [], []
        for e, _ in self.ax.walk(self.window(), 12):
            role = self.get(e, "AXRole")
            if role == "AXLayoutArea" and self.L.matches(self.get(e, "AXDescription"), "chordTrackLane"):
                lanes.append(e)
            if role == "AXButton" and self.L.matches(self.get(e, "AXDescription"), "chordTrackCreateChordButton"):
                headers.append(e)
        if len(lanes) != len(headers) or len(lanes) > 1:
            raise RuntimeError(f"chord lanes={len(lanes)} headers={len(headers)}")
        return lanes[0] if lanes else None

    def show_chords(self):
        window = self.window()
        self.ax.set(window, "AXMain", True)
        self.ax.perform(window, "AXRaise")
        time.sleep(.1)
        for look in range(25):
            if self.chord_lane() is not None:
                return
            if look in (0, 2, 4, 6):
                if not self.owns_copy() or self.get(self.app(), "AXMainWindow") != window:
                    raise RuntimeError("lost project setting up chord lane")
                # LB-149/156. Refresh replaces the item and can change its title.
                for key in ("showChordTrackMenuItem", "hideChordTrackMenuItem", "chordTrackMenuItem"):
                    try:
                        self.press_menu(["trackMenuBar", "chordTrackGlobalTracksMenuItem", key])
                        self.note(chord_menu=key, look=look)
                        break
                    except StopIteration:
                        continue
                else:
                    raise RuntimeError("no Global Tracks chord item")
            time.sleep(.25)
        raise RuntimeError("chord lane not shown")

    def read_chords(self):
        lane = self.chord_lane()
        if lane is None:
            raise RuntimeError("chord lane unreadable")
        status, children = self.ax.f["AXUIElementCopyAttributeValue"](lane, "AXChildren", None)
        if status == -25212:  # no value: independently prove an empty lane
            import objc
            from Foundation import NSBundle
            api = {}
            objc.loadBundleFunctions(NSBundle.bundleWithPath_(self.L.HISERVICES), api,
                                     [("AXUIElementGetAttributeValueCount", b"i@@o^q")])
            count = api["AXUIElementGetAttributeValueCount"]
            if (tuple(count(lane, "AXChildren", None)) == (0, 0)
                    and self.get(lane, "AXSelectedChildren") == []
                    and tuple(count(lane, "AXChildren", None)) == (0, 0)):
                return []
        if status or children is None or any(not self.get(e, "AXRole") for e in children):
            raise RuntimeError(f"chord children unreadable AX={status}")
        return sorted(row for e in children if self.get(e, "AXRole") in ("AXLayoutItem", "AXGroup")
                      for row in chord_rows(LABELS, self.get(e, "AXDescription"), self.get(e, "AXHelp")))

    def documents(self):
        count = int(logic("count documents"))
        if count != self.read_document_count():
            raise RuntimeError("document count changed during reading")
        return dict(count=count, path=logic("get path of front document") if count else None,
                    has_tracks=bool(self.read_tracks()) if count else False)

    def region_locations(self):
        headers = [self.ax.frame(h) for h in self.headers()]
        rows = []
        for item in self.regions():
            name, help_text = self.get(item, "AXDescription"), self.get(item, "AXHelp")
            position = re.search(r"\bstarts\s+at\s+(\d+)\s+bars?\b", help_text or "", re.I)
            _, y, _, height = self.ax.frame(item)
            owners = [i for i, (_, top, _, h) in enumerate(headers) if top <= y + height / 2 < top + h]
            if not name or not position or len(owners) != 1:
                raise RuntimeError(f"region location unreadable: {name} {help_text} {owners}")
            rows.append([name, owners[0], int(position[1])])
        return rows

    def insert_slots(self):
        with self.mixer_for_read():
            strip, snapshot, _ = self.target_strip(0, self.mixer_area())
            slots = []
            for item in self.ax.children(strip):
                role = self.get(item, "AXRole")
                if role == "AXButton" and any(label_matches(self.get(item, a) or "", LABELS["audioPluginSlotLabel"])
                                              for a in ("AXDescription", "AXTitle", "AXHelp")):
                    if self.ax.frame(item)[3] >= 12:
                        slots.append((self.ax.frame(item)[1], None))
                elif role == "AXGroup" and any(self.L.matches(self.get(c, "AXDescription"), "pluginSlotOpenControl")
                                               for c in self.ax.children(item)):
                    name = self.get(item, "AXDescription")
                    if not name:
                        raise RuntimeError("unreadable insert")
                    slots.append((self.ax.frame(item)[1], name))
            if len({y for y, _ in slots}) != len(slots) or not slots or (
                    [n for _, n in slots if n] != [n for n, _ in snapshot["inserts"]]):
                raise RuntimeError(f"ambiguous insert chain {slots}")
            occupied = iter(snapshot["inserts"])
            ordered = [(y, next(occupied) if name else None) for y, name in slots]
            return [entry for _, entry in sorted(ordered)]

    def observe(self, op):
        if op == "edit.create_region":
            return self.region_locations()
        if op in ("mixer.insert_plugin", "mixer.remove_plugin"):
            return self.insert_slots()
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
        if self.record_probe:
            self.note(window_sample=time.monotonic(), op=self.op, side=self.side,
                      ax=[{k: self.get(w, k) for k in ("AXRole", "AXSubrole", "AXTitle", "AXMain", "AXModal",
                                                       "AXIdentifier", "AXDocument")} for w in windows],
                      layers=[(w.get(q.kCGWindowNumber), w.get(q.kCGWindowLayer)) for w in owned])
        state = dict(ax_windows=window_count(self, windows), windows=sorted(int(w[q.kCGWindowNumber]) for w in owned
                                                            if w.get(q.kCGWindowLayer) == 0))
        if not self.apart:
            if not self.owns_copy():
                raise RuntimeError("lost fixture")
            if not state["windows"]:
                raise RuntimeError("no visible project window")
            if self.op in ("edit.create_region", "edit.write_chord"):
                state["playhead"] = self.playhead()
            state.update(self.snapshot(), library=self.read_library_visible(), inspector=self.read_inspector_visible(),
                         editors=self.read_editors_visible(), playing=self.read_playing(), recording=self.read_recording())
        return state

    def owns_copy(self):
        return (logic("count documents") == "1"
                and Path(logic("get path of front document")).resolve() == self.copy)

    def open_fixture(self, apart=False):
        self.apart = apart
        if self.L.logic_pid() != self.pid or logic("count documents") != "0" or self.overlays():
            raise RuntimeError("need the original empty host without overlays")
        self.clean_start = True
        if not self.apart:
            subprocess.run(["open", "-b", "com.apple.logic10", str(self.copy)], check=True, timeout=15)
            self.bring("com.apple.logic10")
            self.ready()
            if not self.owns_copy() or self.read_playing() or self.read_recording() or self.overlays():
                raise RuntimeError("need only the stopped fixture")
        if self.server is None:
            self.start()
        if self.record_probe:
            # Earlier debug servers emit events only during the command.
            self.note(probe_ready=probe_ready((self.out / "server.stderr").read_bytes()))
        if not self.apart:
            if not self.record_probe or self.op == "navigate.delete_marker":
                self.call("navigate.capture_markers")
            self.learn()

    def prepare(self, op):
        self.op = op
        self.open_fixture(op == "project.new")
        return self.parameters(op)

    def parameters(self, op, prepared=False):
        if op == "project.new":
            return {}
        row = ROWS[op]
        if not prepared and op == "navigate.delete_marker" and self.record_probe:
            window = self.window()
            self.ax.perform(window, "AXRaise")
            end = time.monotonic() + 2
            while self.get(self.app(), "AXFocusedWindow") != window or self.front() != "com.apple.logic10":
                if time.monotonic() >= end:
                    raise RuntimeError("marker setup lacks focused fixture window")
                time.sleep(.08)
        if not prepared and op == "edit.quantize":
            self.set_pane("inspector", True)
            self.vertical_zoom(0.0)
        if not prepared and op.startswith(("mixer.", "plugins.")):
            self.set_pane("mixer", True)
        if op == "tracks.list_library":
            self.set_pane("library", False)
        if not prepared and op == "edit.create_region" and self.record_probe:
            from probe_slot_kinds import mixer_evidence, select_fixture_track
            self.set_pane("inspector", False)
            self.set_pane("mixer", True)
            select_fixture_track(self, row["params"]["track"])
            self.note(region_mixer=mixer_evidence(self))
        if not prepared and op == "edit.quantize" and self.record_probe:
            # R11 already contains a MIDI region. Importing a second one
            # requires a separate relocation and target-selection operation.
            region, = self.regions()
            if self.get(region, "AXSelected") == 0:
                self.ax.set(region, "AXSelected", True)
            if self.read_regions_selected() != 1 or "midi" not in (self.get(region, "AXHelp") or "").casefold():
                raise RuntimeError(f"need one selected MIDI region: {self.read_regions()}")
        elif not prepared and "state" in row:
            self.steps([{"use": row["state"]}], TABLE["states"])
        if not prepared and op == "mixer.set_output_verified":
            self.show_bus_receivers()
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

    def stop_server(self):
        if self.server:
            if not self.server.stdin.closed:
                self.server.stdin.close()
            try:
                self.server.wait(timeout=10)
            except subprocess.TimeoutExpired:
                self.server.terminate()
                self.server.wait(timeout=5)
            self.server.stdout.close()
            self.server = None

    def finish(self):
        self.stop_server()
        self.record.close()
        self.close_project()

    def close_project(self):
        if self.L.logic_pid() != self.pid:
            raise RuntimeError("original Logic exited")
        if logic("count documents") != "0":
            if self.owns_copy() or (self.apart and self.created_document and logic("count documents") == "1"
                                    and logic("get path of front document") == self.created_document):
                self.close_own()
            else:
                raise ForeignDocument("unidentified document left untouched")


def reusable(op, side, result):
    # The creation receipt is held by the issuing server. EOF retires
    # that session even when both the send and the return are unchanged.
    if op == "mixer.remove_aux_bus_verified" and side.startswith("eof"):
        return False
    return (judge(op, side, result) == "passed"
            and result["before"] == result["after"] and result["ui_before"] == result["ui_after"])


class ProjectAX:
    """Keep the new project's Browser from expanding thousands of offscreen rows."""
    def __init__(self, ax):
        self.ax = ax

    def __getattr__(self, key):
        return getattr(self.ax, key)

    def walk(self, element, depth_left, depth=0):
        yield element, depth
        if depth_left:
            children = None
            if self.ax.value(element, "AXRole") == "AXTable":
                children = self.ax.value(element, "AXVisibleChildren")
                if children is None:
                    rows = self.ax.value(element, "AXVisibleRows")
                    if rows is not None:
                        # Retain table-level menus, scrollbars and other controls.
                        children = [*rows, *(c for c in self.ax.children(element)
                                             if self.ax.value(c, "AXRole") != "AXRow")]
            if children is None:
                children = self.ax.children(element)
            for child in children:
                yield from self.walk(child, depth_left - 1, depth + 1)


class MenuRun(LiveMenu):
    record_probe = True
    prepared = None
    timer = None
    apart = False
    clean_start = False
    recovery_needed = False

    def identity(self, digest):
        app = self.AppKit.NSRunningApplication.runningApplicationWithProcessIdentifier_(self.pid)
        info = plistlib.loads((Path(app.bundleURL().path()) / "Contents/Info.plist").read_bytes())
        return dict(sha256=digest, build=info["CFBundleVersion"], language=self.locale())

    def recover(self):
        # Capture the failed observation before intervening. Logic does not
        # answer document Apple events while a routing popup is tracking.
        self.stop_server()
        if self.L.logic_pid() != self.pid:
            raise RuntimeError("lost original Logic host")
        if self.overlays():
            from urllib.parse import unquote, urlparse
            windows = self.get(self.app(), "AXWindows")
            if windows is None:
                raise RuntimeError("cannot verify project windows for recovery")
            expected = self.created_document if self.apart else self.copy
            for window in windows:
                document = self.get(window, "AXDocument")
                if document and self.L.control_bar_boxes(self.ax, window):
                    path = Path(unquote(urlparse(document).path)).resolve()
                    if not expected or path != Path(expected).resolve():
                        raise ForeignDocument("unidentified project window left untouched")
            if not self.apart:
                self.pinned_document = str(self.copy)
                try:
                    self.window()  # exact AXDocument and project control bar
                finally:
                    self.pinned_document = None
            elif not self.clean_start:
                raise ForeignDocument("unknown chooser at setup")
            self.cleanup([])
        self.discard()

    def discard(self):
        self.close_project()
        if self.copy and self.copy.exists():
            shutil.rmtree(self.copy)
        self.prepared = None
        self.held = None
        self.last.clear()
        self.names.clear()
        self.created_document = None
        self.clean_start = False
        self.recovery_needed = False

    def prepare(self, op):
        self.op = op
        same = self.prepared == op
        if not same:
            if self.prepared:
                self.discard()
            if op in ("mixer.ensure_aux_bus_verified", "mixer.remove_aux_bus_verified") and self.server:
                # A poller attached to the previous copy can revoke the new
                # receipt on its first window observation.
                self.stop_server()
            if op != "project.new":
                shutil.copytree(FIXTURE, self.copy)
            self.open_fixture(op == "project.new")
            if op == "edit.write_chord":
                self.show_chords()
        else:
            if self.L.logic_pid() != self.pid or (not self.apart and not self.owns_copy()):
                raise RuntimeError("lost reusable project")
            if self.server is None:
                self.start()
        params = self.parameters(op, prepared=same)
        if op == "navigate.delete_marker":
            if not same and not self.marker_windows():
                self.press_menu(["navigateMenuBar", "openMarkerListMenuItem"])
                end = time.monotonic() + 3
                while not self.marker_windows() and time.monotonic() < end:
                    time.sleep(.05)
            self.marker_controls = self.marker_edit_controls()
            self.note(marker_edit_buttons=len(self.marker_controls))
        self.prepared = op
        return params

    def attempt(self, op, side, seek_popup):
        if self.recovery_needed:
            try:
                self.recover()
            except Exception as exc:
                return dict(events=[], fired=False, error=failure(exc), window=window_reading(self),
                            foreign_document=isinstance(exc, ForeignDocument))
        self.seek_popup, self.side = seek_popup, side
        self.browser_failure_window = None
        timer = "logic_" + op if side.startswith("deadline") else None
        # A debug timer applies to exactly one command, including setup calls.
        # Normally the preceding EOF has already stopped the child. A subset
        # or resumed run may leave an incompatible timer running.
        if self.server and timer != self.timer and (
                timer or self.timer == "logic_" + op
                or (self.timer == "logic_mixer.insert_plugin" and ROWS[op].get("state") == "compressor")):
            self.stop_server()
        if not self.server:
            self.timer = timer
        if timer:
            os.environ["LOGIC_MCP_MENU_PROBE_DEADLINE"] = timer
        self.note(op=op, side=side, reuse=self.prepared == op)
        original_ax = self.ax
        if op == "project.new":
            self.ax = ProjectAX(original_ax)
        try:
            result = measure(self, op, side)
            if self.browser_failure_window is not None:
                result["browser_failure_window"] = self.browser_failure_window
            if result["error"] and "before" not in result:
                report = self.last.get("project.inspect_session", {})
                result["setup_track_reasons"] = (report.get("tracks") or {}).get("reasons")
                result["setup_path_changed"] = (report.get("retention_failure") == "pathChanged"
                                                and report.get("error") == "stale_snapshot"
                                                and report.get("state") == "C"
                                                and report.get("write_attempted") is False)
        finally:
            self.ax = original_ax
            os.environ.pop("LOGIC_MCP_MENU_PROBE_DEADLINE", None)
        try:
            if side == "deadline_after" or result["error"] or (self.server and self.server.stdin.closed):
                self.stop_server()
            if result["error"] and self.overlays():
                self.recover()
                result["recovered"] = True
            elif not reusable(op, side, result):
                if result.get("error") and "window" not in result:
                    result["window"] = window_reading(self)
                self.discard()
        except Exception as exc:
            result["error"] = f"{result['error'] or ''} cleanup: {failure(exc)}"
            result["cleanup_window"] = window_reading(self)
            self.recovery_needed = True
            try:
                if isinstance(exc, ForeignDocument):
                    raise
                self.recover()
                result["recovered"] = True
            except Exception as recovery:
                result["foreign_document"] = isinstance(recovery, ForeignDocument)
                result["error"] += " recovery: " + failure(recovery)
        self.note(case=side, op=op, observation=result)
        return dict(result, evidence=str(self.out))


ROOT = Path(__file__).resolve().parents[2]


def git(*args, root=ROOT):
    return subprocess.check_output(["git", "-C", str(root), *args], text=True,
                                   stderr=subprocess.DEVNULL, timeout=8).strip()


def build_commit(image):
    # A queued joined copy can outlive several checkouts. Never attribute
    # the binary to the probe checkout or to the latest trial HEAD by name.
    binary = Path(image["image"]).resolve()
    try:
        if ".build" in binary.parts:
            tree = next(parent.parent for parent in binary.parents if parent.name == ".build")
            commit = git("rev-parse", "HEAD", root=tree)
        elif binary.parent.name.startswith("joined-"):
            line = binary.parents[2] / "line"
            commit = (line / "try.head").read_text().strip()
            if (line / "try.built").read_text().strip() != "0":
                return None
            tree, = [Path(row[9:]) for row in git("worktree", "list", "--porcelain").splitlines()
                     if row.startswith("worktree ") and Path(row[9:]).name == "lpm-try-324"]
            candidate = tree / ".build/debug/LogicProMCP"
            if probe_image(candidate)["sha256"] != image["sha256"]:
                return None
        else:
            return None
        if (git("rev-parse", "HEAD", root=tree) == commit
                and int(git("show", "-s", "--format=%ct", commit, root=tree)) <= binary.stat().st_mtime
                and not git("status", "--porcelain", "--", "Sources", "Package.swift", "Package.resolved", root=tree)):
            return commit
    except (OSError, ValueError, IndexError, subprocess.SubprocessError):
        pass
    return None


# Unknown/shared code invalidates every family. Only exclude known
# independent command implementations, never shared AX or server code.
PRIVATE = {
    "PatchBrowser": {"tracks.list_library"}, "Quantize": {"edit.quantize"},
    "RegionCreate": {"edit.create_region"}, "ChordTrack": {"edit.write_chord"},
    "MarkerDelete": {"navigate.delete_marker"}, "Library": {"tracks.list_library"},
    "PluginRemove": {"mixer.remove_plugin", "mixer.insert_plugin", "plugins.get_inventory"},
    "InputAssignment": {op for op in OPS if op.startswith("mixer.")},
    "AuxBus": {op for op in OPS if op.startswith("mixer.")},
    "AuxBusRemoval": {op for op in OPS if op.startswith("mixer.")},
}


# Hash shared observation code for every command, but keep private
# readers and setup helpers with the cases that actually call them.
PROBE_PRIVATE = {
    "mixer.set_output_verified": "bind_bus_output read_bus_output show_bus_receivers",
    "mixer.set_input_bus_verified": "read_input_setup",
    "edit.create_region": "playhead playhead_sample region_locations",
    "edit.quantize": "grid",
    "edit.write_chord": "chord_lane show_chords read_chords chord_rows chord_track toggle_chords",
    "navigate.delete_marker": "marker_windows marker_edit_controls",
    "tracks.list_library": "patches patch_prefix",
    "mixer.set_send_mode_verified": "read_send0_mode checked_send_mode",
}


def probe_signatures():
    here = Path(__file__).parent
    shared = [fixture_files(FIXTURE), sha256(LEDGER), sha256(here / "logic_live_ax.py")]
    owners = {name: {op} for op, names in PROBE_PRIVATE.items() for name in names.split()}
    owners["playhead"] = owners["playhead_sample"] = {"edit.create_region", "edit.write_chord"}
    owners["prepare_bus_input"] = owners["input_bus_leaf"] = {"mixer.set_output_verified", "mixer.set_input_bus_verified"}
    owners["insert_slots"] = {"mixer.insert_plugin", "mixer.remove_plugin"}
    owners["read_aux_setup"] = {"mixer.ensure_aux_bus_verified", "mixer.remove_aux_bus_verified"}
    private = {op: [] for op in OPS}
    for filename in ("recipe_runner.py", "probe_menu_interruptions.py", "probe_automation_interruptions.py", "probe_slot_kinds.py"):
        tree = ast.parse((here / filename).read_text())
        if filename == "recipe_runner.py":
            # The standalone qualification CLI and promotion logic do not
            # execute in this probe. Keep Live and its shared helpers.
            tree.body = [node for node in tree.body if not (
                isinstance(node, ast.FunctionDef) and node.name in {
                    "recipe_fingerprints", "current_results", "remaining_rows", "run_rows",
                    "live", "session", "eligible", "promote", "menus", "release_fixture"})]
        for node in ast.walk(tree):
            if isinstance(node, ast.FunctionDef) and node.name in owners:
                for op in owners[node.name]:
                    private[op].append(ast.dump(node))
                node.body = []
        shared.append(hashlib.sha256(ast.dump(tree).encode()).hexdigest())
    signatures = {}
    for op in OPS:
        row = ROWS.get(op, {})
        pending = [row["state"]] if "state" in row else []
        used = {}
        while pending:
            name = pending.pop()
            if name not in used:
                used[name] = TABLE["states"][name]
                pending.extend(step["use"] for step in used[name] if "use" in step)
        signatures[op] = hashlib.sha256(canonical([shared, private[op], row, used]).encode()).hexdigest()
    return signatures


def reusable_pass(op, old, new, mode, changes):
    if not all(old.get(k) and old[k] == new.get(k) for k in ("build", "language")):
        return False
    if old.get("probe") != new.get("probe"):
        return False
    if old.get("sha256") and old["sha256"] == new.get("sha256"):
        return True
    if mode == "exact" or changes is None or not old.get("commit") or not new.get("commit"):
        return False
    for path in changes:
        if path.startswith(("Tests/", "docs/", "Sources/LogicProMCP/Qualification/")):
            continue
        if path == "Sources/LogicProMCP/Dispatchers/TrackDispatcher+RecordSequence.swift":
            continue
        match = re.fullmatch(r"Sources/LogicProMCP/Channels/AccessibilityChannel[+]([A-Za-z]+)[.]swift", path)
        if not match or op in PRIVATE.get(match[1], OPS):
            return False
    return True


def pass_records(path):
    try:
        data = json.loads(path.read_text())
        if "identity" in data:
            return {(op, side): data["identity"] for op, side in data["passed"]}
        return {(row["op"], row["side"]): row["identity"] for row in data["passes"]
                if isinstance(row["identity"], dict)}
    except (OSError, KeyError, ValueError, TypeError):
        return {}


def resumed_cases(path, identity, mode="work"):
    diffs = {}
    saved = set()
    for case, prior in pass_records(path).items():
        if case[0] not in OPS:
            continue
        pair = prior.get("commit"), identity.get("commit")
        if (mode == "work" and prior.get("sha256") != identity["sha256"]
                and all(re.fullmatch("[a-f0-9]{40}", str(c)) for c in pair) and pair not in diffs):
            try:
                diffs[pair] = git("diff", "--name-only", "--no-renames", *pair, "--",
                                  "Sources", "Package.swift", "Package.resolved", "Plugins").splitlines()
            except (OSError, subprocess.SubprocessError):
                diffs[pair] = None
        if reusable_pass(case[0], prior, case_identity(identity, case[0]), mode, diffs.get(pair)):
            saved.add(case)
    return saved


def case_identity(identity, op):
    result = identity.copy()
    if "probes" in result:
        result["probe"] = result.pop("probes")[op]
    return result


def save_cases(path, identity, passed, failures=None):
    # The live queue carries only this file into the next run. Keep the
    # last completed run's failures through partial runs, outside pass_records.
    if failures is None:
        try:
            failures = json.loads(path.read_text()).get("last_failures", [])
        except (OSError, ValueError, AttributeError):
            failures = []
    records = pass_records(path)
    records.update({case: case_identity(identity, case[0]) for case in passed})
    rows = [dict(op=op, side=side, identity=value) for (op, side), value in sorted(records.items())]
    temp = path.with_name(path.name + ".tmp")
    temp.write_text(json.dumps(dict(passes=rows, last_failures=failures), ensure_ascii=False, default=str) + "\n")
    temp.replace(path)


def window_count(host, windows):
    # A pointer tooltip (AXHelpTag, WindowServer layer 103) can appear
    # independently of the command. Keep every other window, even unknowns.
    return sum(host.get(w, "AXRole") != "AXHelpTag" for w in windows)


def only_window_count_changed(before, after):
    return ("ax_windows" in before and "ax_windows" in after and before != after
            and dict(after, ax_windows=before["ax_windows"]) == before)


def measure(host, op, side):
    result = dict(events=[], fired=False, error=None)
    try:
        began = time.monotonic()
        params = host.prepare(op)
        if op in ("mixer.set_input_bus_verified", "mixer.set_output_verified"):
            result["destination"] = dict(params["destination"])
        prepared = time.monotonic()
        result["before"] = host.observe(op)
        if op == "edit.quantize":
            grid = result["before"]["grid"]
            if params.get("value") != "1/4" or not grid.strip() or label_matches(grid, LABELS["quantizeGridQuarterNote"]):
                raise RuntimeError(f"need a distinct initial grid for {params}: {grid!r}")
        result["ui_before"] = host.ui()
        if host.record_probe and result["ui_before"]["ax_windows"] > 1 and not host.apart:
            # Setup can leave a short-lived extra AX window. Require a
            # stable baseline before dispatching a command.
            previous = result["ui_before"]
            for _ in range(4):
                time.sleep(.18)
                current = host.ui()
                if previous == current:
                    result["ui_before"] = current
                    break
                previous = current
            else:
                raise RuntimeError(f"unstable pre-command UI: {previous}")
        sent = time.monotonic()
        result.update(exchange(host, op, params, side))
        received = time.monotonic()
        if host.record_probe and (result["reply"].get("selection_detail") == "mixer_view_unread"):
            from probe_slot_kinds import mixer_evidence
            host.note(selection_refusal=result["reply"], mixer=mixer_evidence(host))

        def stage(name, **facts):
            if host.record_probe and op == "project.new":
                host.note(project_stage=name, elapsed=round(time.monotonic()-began, 3), **facts)

        if op == "project.new" and isinstance(result["reply"], dict):
            stage("received", response=result)
            if host.record_probe:
                stage("window", window=window_reading(host))
            host.remember_created_document(result["reply"], result["reply"].get("state") == "C")
            stage("ownership", path=getattr(host, "created_document", None))
        # Check for leaks before any independent reader borrows or closes a pane.
        host.wait_closed()
        stage("closed")
        result["ui_after"] = host.ui()
        if side not in LATE and only_window_count_changed(result["ui_before"], result["ui_after"]):
            # Allow a transient AX window to retire. Keep the first reading
            # and require the entire baseline twice before accepting recovery.
            samples = [result["ui_after"]]
            result["window_settlement"] = samples
            for _ in range(4):
                time.sleep(.18)
                current = host.ui()
                samples.append(current)
                if current == result["ui_before"] == samples[-2]:
                    result["ui_after"] = current
                    break
                if current != result["ui_before"] and not only_window_count_changed(result["ui_before"], current):
                    result["ui_after"] = current
                    break
        stage("ui", ui=result["ui_after"])
        result["after"] = host.observe(op)
        stage("documents", documents=result["after"])
        result["seconds_by_phase"] = dict(prepare=prepared-began, baseline=sent-prepared,
                                          request=received-sent, readback=time.monotonic()-received)
    except BudgetExpired:
        signal.alarm(35)
        raise
    except Exception as exc:
        result["error"] = " ".join(filter(None, (result["error"], failure(exc))))
        if host.record_probe:
            try:
                result["popup_windows_after"] = host.popup_windows()
            except Exception as diagnostic:
                result["popup_windows_after"] = failure(diagnostic)
    if result["error"] and host.record_probe:
        result["window"] = window_reading(host)
    return result


# Independent sample readings and wire receipts for --check. These go through
# the same stdio transport, log tail, retry policy and verdict as live calls.
BUS = {"kind": "bus", "number": 5}
STEREO = {"kind": "stereo_output"}
SAMPLES = {
    "edit.create_region": ([], [["untitled", 2, 7]], dict(name="untitled", name_applied=False,
                                                  observed_track=2, observed_start_bar=7)),
    "edit.quantize": (dict(grid="off"), dict(grid="1/4 Note"), dict(before="off", after="1/4 Note")),
    "edit.write_chord": ([[3, 1, "c major"]], [[3, 1, "c major"], [3, 3, "d major/f sharp"]],
                         dict(created_at_bar=3, created_at_beat=3, steps_confirmed=["create", "root", "quality", "bass"],
                              observed_at_bar=["d major/f sharp"])),
    "navigate.delete_marker": (["old", "new"], ["old"], dict(marker_count_before=2, marker_count_after=1, target_name="new")),
    "navigate.toggle_view": (False, True, dict(visible=True)),
    "mixer.set_output_verified": (STEREO, BUS, dict(after=BUS)),
    "mixer.set_input_bus_verified": (BUS, dict(kind="bus", number=6), dict(after=dict(kind="bus", number=6))),
    "mixer.set_send_output_verified": ([], [[STEREO, False]], dict(after=STEREO)),
    "mixer.set_send_mode_verified": (dict(mode="post_pan", other=[]), dict(mode="pre_fader", other=[]),
                                     dict(after="pre_fader")),
    "mixer.ensure_aux_bus_verified": ([[], [], None], [["Aux"], [[BUS, False]], None],
                                      dict(created_aux=dict(name="Aux", bus=5), checked_bus=5, not_done=["name"])),
    "mixer.remove_aux_bus_verified": ([["Recipe return"], [[BUS, False]], BUS], [["Recipe return"], [], BUS],
                                      dict(connection_removed=True, aux_removed=False, bus=5)),
    "mixer.insert_plugin": ([["EQ", False], None], [["EQ", False], ["Compressor", False]], dict(slot=1, slots_before=["EQ", None], slots_after=["EQ", "Compressor"])),
    "mixer.remove_plugin": ([["EQ", False], ["Compressor", False]], [["EQ", False], None], dict(slot=1, slots_before=["EQ", "Compressor"], slots_after=["EQ", None])),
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
if side in ("after", "eof_after", "deadline_after") or fault == "late":
    log("choice", 2)
    log("press", 3)
if op == "mixer.ensure_aux_bus_verified":
    assert request["params"]["arguments"]["params"]["confirmed_plan_hash"] == "hash"
if fault not in ("no choice", "late"):
    line = sys.stdin.readline()
    if side.startswith("deadline"):
        assert line.strip() == "expire"
    elif side.startswith("eof"):
        assert line == ""
    else:
        msg = json.loads(line)
        assert msg["method"] == "notifications/cancelled" and msg["params"]["requestId"] == request["id"]
    if fault != "finished" and not side.startswith("deadline"):
        log("cancel", 4)
    if fault == "crossed":
        log("choice", 5)
if fault in ("delayed", "unreleased"):
    body["underlying_operation_stopped"] = False
if side.startswith("deadline") and fault not in ("delayed", "unreleased", "delayed_read"):
    log("released", 6)
if fault != "lost":
    print(json.dumps(dict(jsonrpc="2.0", id=request["id"], result=dict(content=[dict(text=json.dumps(body))]))), flush=True)
if fault in ("delayed", "delayed_read"):
    import time
    time.sleep(.05)
    log("released", 6)
"""


class FakeMenu(LiveMenu):
    """Replace only the host, recipe prerequisites and independent AX reads."""
    def __init__(self, out, server, old, new, side):
        self.out, self.server, self.number, self.buffer = out, server, 0, b""
        self.names = dict(track2="track", output0="output", strip0="strip", send0=0, receipt="receipt")
        self.last = {"navigate.create_marker": {"observed_marker_id": 3}}
        self.samples = iter([old, new])
        self.side = side

    def expire(self, seconds, drain, events):
        assert self.op in DEADLINES and seconds == (22 if self.op in LONG_DEADLINES else 8)
        events.append((4, "deadline"))
        self.server.stdin.write("expire\n")
        self.server.stdin.flush()

    def wait_closed(self):
        pass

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

    def show_bus_receivers(self):
        assert self.op == "mixer.set_output_verified"

    def ui(self):
        return dict(library=False, regions_selected=[0], playhead=1, mixer=self.op == "plugins.get_inventory" and self.number > 0 and self.side in LATE)

    def read(self, what=None):
        return next(self.samples)

    documents = read_markers = grid = patches = read_aux_setup = region_locations = insert_slots = read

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
    if side in LATE or fault == "late":
        body = dict(receipt) if side == "deadline_after" else dict(receipt, cancel_received="after_change")
    else:
        body = dict(state="C", error="operation_timeout" if side.startswith("deadline") else "cancelled", write_attempted=False)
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


def case_order(selected):
    return [(op, side) for op in OPS if op in selected or op.split(".")[1] in selected
            for side in ("before", "eof", "deadline", "deadline_after", "after", "eof_after")]


def check_edges():
    def node(role, label="", *children, value=None):
        return dict(AXRole="AX"+role, AXDescription=label, AXValue=value, children=children)
    region = LABELS["regionHelpKeyword"]["canonical"]
    quantize = LABELS["quantizeModePopupValue"]["canonical"]
    grid = node("Group", "", node("Button", quantize+", Off"), node("Button"))
    header = node("Group", "", node("Button", region), node("StaticText", value=region+": Test"),
                  node("Button", quantize), grid)
    other = node("Group", "", node("Button", region), node("Button", quantize+", Wrong"))
    inspector = node("Group", "", node("List", "", node("Group", "", other, header)))
    class GridReader:
        ax = None
        get = staticmethod(dict.get)
        inside = lambda self, *args: inspector
        read_regions_selected = lambda self: 1
        read_regions = lambda self: ["Test"]
        note = lambda self, **kwargs: None
        children = lambda self, e: e["children"]
        frame = lambda self, e: (0, 0, 10, 10)
        def walk(self, e, depth):
            yield e, depth
            for child in self.children(e):
                yield from self.walk(child, depth-1)
    reader = GridReader()
    reader.ax = reader
    assert LiveMenu.grid(reader, inspect_menu=lambda root, button, value: (root, button, value)) == (
        inspector, grid["children"][0], "Off")
    assert LiveMenu.grid(reader)["grid"] == "Off"
    header["children"] = (node("Button", "Region, MIDI 리전", value="Expanded"),
                          node("Button", "Region", value="Expanded"), *header["children"][2:])
    assert LiveMenu.grid(reader)["grid"] == "Off"
    flat = header["children"]
    title = node("Button", "Region, MIDI 리전", *flat[1:])
    header["children"] = (node("ScrollArea", "", title, node("Button", "Track, Other")),)
    assert LiveMenu.grid(reader)["grid"] == "Off"
    track = node("Button", "Track, Other", node("Button", "Track"))
    title["children"] = (flat[1],)
    scroll = node("ScrollArea", "", title, node("Button", "General"), *flat[2:], track,
                  node("Button", quantize), node("Group", "", node("Button", quantize+", Wrong"), node("Button")))
    header["children"] = (scroll,)
    assert LiveMenu.grid(reader)["grid"] == "Off"
    scroll["children"] = (title, track, *flat[2:])
    flat[1]["AXEnabled"] = 0
    try:
        LiveMenu.grid(reader)
    except RuntimeError:
        pass
    else:
        raise AssertionError("accepted a Track grid for Region")
    header["children"] = flat
    inspector["children"][0]["children"][0]["children"] += (header,)
    try:
        LiveMenu.grid(reader)
    except RuntimeError:
        pass
    else:
        raise AssertionError("accepted ambiguous Region sections")

    from unittest.mock import patch
    table = node("Table")
    toggle = node("Button")
    toggle.update(AXIdentifier="replaceOnSelectionButton", AXParent=node("Group", "", table))
    reader.window = lambda: node("Window", "", toggle)
    reader.set_pane = lambda *_: None
    reader.f = {"AXUIElementCopyAttributeValue": lambda e, key, _: (0, reader.get(e, key))}
    stale_rows = [node("Row"), node("Row", "", node("StaticText", value="old")), node("Row"), node("Row")]
    new_rows = [node("Row"), node("Row", "", node("StaticText", value="new")),
                node("Row", "", node("StaticText", value="two")), node("Row")]
    generations = iter([stale_rows, stale_rows, new_rows, new_rows])
    reader.get = lambda e, key: next(generations) if key == "AXRows" else e.get(key)
    with patch.object(time, "sleep"):
        assert LiveMenu.patches(reader) == ["new", "two"]

    # Logic can replace the table itself after opening the Library.
    retired = node("Table")
    retired["AXRows"] = []
    table["AXRows"] = new_rows
    parents = iter([node("Group", "", retired), node("Group", "", table)])
    reader.get = lambda e, key: next(parents, toggle["AXParent"]) if key == "AXParent" else e.get(key)
    with patch.object(time, "sleep"):
        assert LiveMenu.patches(reader) == ["new", "two"]

    table["AXRows"] = []
    with patch.object(time, "sleep"):
        try:
            LiveMenu.patches(reader)
        except RuntimeError as exc:
            assert "patch table did not settle" in str(exc) and "'rows': 0" in str(exc)
        else:
            raise AssertionError("accepted an empty patch table")

    class AuxSetup:
        prepared = None
        server = object()
        copy = Path("test.logicx")
        def stop_server(self):
            self.server = None
        def open_fixture(self, apart):
            assert self.server is None
        def parameters(self, op, prepared):
            assert not prepared
    with patch.object(shutil, "copytree"):
        for op in ("mixer.ensure_aux_bus_verified", "mixer.remove_aux_bus_verified"):
            MenuRun.prepare(AuxSetup(), op)
    reader = type("Reader", (), {"get": staticmethod(dict.get)})()
    assert window_count(reader, [dict(AXRole="AXWindow"), dict(AXRole="AXHelpTag")]) == 1
    assert window_count(reader, [dict(AXRole="AXWindow"), dict(AXRole="AXMenu"), {}]) == 3
    assert patch_prefix(4, [None, "one", "two", None].__getitem__) == ["one", "two"]
    assert len(patch_prefix(5833, lambda i: str(i) if i else None)) == 199
    try:
        patch_prefix(4, ["one", None, "two", None].__getitem__)
    except RuntimeError:
        pass
    else:
        raise AssertionError("accepted missing interior Browser row")
    class Rows:
        value = staticmethod(dict.get)
        @staticmethod
        def children(e):
            return e["children"]
    table = dict(AXRole="AXTable", AXVisibleRows=[dict(AXRole="AXRow", children=[])],
                 children=[dict(AXRole="AXRow"), dict(AXRole="AXMenu", children=[])])
    assert [e["AXRole"] for e, _ in ProjectAX(Rows()).walk(table, 4)] == ["AXTable", "AXRow", "AXMenu"]
    assert list(ProjectAX(Rows()).walk(dict(AXRole="AXTable", AXVisibleChildren=[]), 4))[0][1] == 0
    remove = "mixer.remove_aux_bus_verified"
    assert not reusable(remove, "eof", fake_attempt(remove, "eof", True))
    assert reusable(remove, "before", fake_attempt(remove, "before", True))
    assert only_window_count_changed(dict(ax_windows=1), dict(ax_windows=2))
    assert not only_window_count_changed(dict(ax_windows=1, windows=[1]), dict(ax_windows=2, windows=[2]))
    old, new, receipt = SAMPLES[remove]
    assert not agrees(remove, old, [*new[:2], STEREO], dict(receipt, cancel_received="after_change"))
    cases = case_order(set(OPS))
    assert len(cases) == len(set(cases)) == 96
    stale = dict(events=[], fired=False, error="no uniquely associated strip", setup_track_reasons=["target_snapshot_stale"])
    assert stale_reference_setup(stale)
    moved = dict(stale, setup_track_reasons=None, setup_path_changed=True)
    assert stale_reference_setup(moved)
    assert not stale_reference_setup(dict(moved, fired=True))
    assert not stale_reference_setup(dict(stale, events=[(1, "route")]))
    assert not stale_reference_setup(dict(stale, setup_track_reasons=["other"]))
    assert not stale_reference_setup(dict(stale, foreign_document=True))
    input_op = "mixer.set_input_bus_verified"
    for route in (input_op, "mixer.set_output_verified"):
        wrong = fake_attempt(route, "after")
        assert judge(route, "after", wrong) == "passed"
        wrong["after"] = wrong["reply"]["after"] = dict(kind="bus", number=7)
        assert judge(route, "after", wrong) == "failed"
    changed = fake_attempt(input_op, "after")
    changed["ui_after"]["regions_selected"] = []
    assert judge(input_op, "after", changed) == "failed"
    actions = []
    class Recovery:
        pid = 7
        apart = False
        copy = Path("fixture.logicx")
        class L:
            @staticmethod
            def logic_pid():
                return 7

            @staticmethod
            def control_bar_boxes(ax, window):
                return True

        def stop_server(self):
            actions.append("stop")

        def overlays(self):
            return ["popup"]

        ax = None
        foreign = False

        def app(self):
            return "Logic"

        def get(self, element, key):
            return ["project"] if key == "AXWindows" else "other.logicx" if self.foreign else str(self.copy)

        def window(self):
            assert self.pinned_document == str(self.copy)
            actions.append("owned")

        def cleanup(self, original):
            actions.append("dismiss")

        def discard(self):
            actions.append("close")

    MenuRun.recover(Recovery())
    assert actions == ["stop", "owned", "dismiss", "close"]
    actions.clear()
    foreign = Recovery()
    foreign.foreign = True
    try:
        MenuRun.recover(foreign)
    except ForeignDocument:
        assert actions == ["stop"]
    else:
        raise AssertionError("acted on another project")
    timer = None
    for name, side in cases:
        if side.startswith("deadline"):
            assert timer in (None, name)
            timer = name
        else:
            assert timer != name and not (timer == "mixer.insert_plugin" and ROWS[name].get("state") == "compressor")
        if side.startswith("eof") or side == "deadline_after":
            timer = None
    for name in OPS:
        assert case_order({name}) == [case for case in cases if case[0] == name]

    with tempfile.TemporaryDirectory() as tmp:
        gate = Path(tmp) / "server"
        payload = Path(tmp) / "server-gated"
        gate.write_bytes(b"#!/bin/bash")
        payload.write_bytes(b"LOGIC_MCP_MENU_PROBE")
        info = probe_image(gate)
        assert info["launcher"] == str(gate) and info["image"] == str(payload)
        assert info["sha256"] == hashlib.sha256(payload.read_bytes()).hexdigest()
        gate.write_bytes(payload.read_bytes())
        payload.write_bytes(b"no logging")
        try:
            probe_image(gate)
        except RuntimeError as exc:
            assert str(payload) in str(exc)
        else:
            raise AssertionError("accepted marker from launcher instead of payload")
        payload.unlink()
        assert probe_image(gate)["image"] == str(gate)

    class Window:
        apart = True

        def app(self):
            return {"AXWindows": [{"AXTitle": "Marker List", "AXMain": 1}]}

        get = staticmethod(dict.get)

        def front(self):
            raise RuntimeError("front unreadable")

    snapshot = window_reading(Window())
    assert snapshot["windows"][0]["AXTitle"] == "Marker List"
    assert "probe_menu_interruptions.py:" in snapshot["front"]
    assert probe_ready(b"launcher log\nmenu-probe 42 ready\n")
    assert not probe_ready(b"LOGIC_MCP_MENU_PROBE\nmenu-probe 1 route\n")
    assert not probe_ready(b"unrelated menu-probe 42 ready\n")
    assert len(OPS) == 16 and set(OPS) == set(ROWS) == set(SAMPLES)
    assert DEADLINES == set(OPS)
    op = "edit.create_region"
    faults = iter(["late", ""])
    retried = run_case(op, "before", lambda o, s, popup: fake_attempt(o, s, popup, next(faults)))
    assert retried["status"] == "passed" and len(retried["retries"]) == 1
    for fault in ("finished", "no choice"):
        missed = run_case(op, "after", lambda o, s, popup: fake_attempt(o, s, popup, fault))
        assert missed["status"] == "not placed" and len(missed["retries"]) == RETRIES
    for fault in ("lost", "crossed"):
        assert judge(op, "before", fake_attempt(op, "before", fault=fault)) == "failed"
    for name in DEADLINES:
        sample = fake_attempt(name, "deadline", True)
        assert judge(name, "deadline", dict(sample, events=[(1, "route")])) != "passed"
        assert judge(name, "deadline", dict(sample, reply=dict(sample["reply"], error="cancelled"))) == "failed"
        assert judge(name, "deadline", fake_attempt(name, "deadline", True, "crossed")) == "failed"
        late = fake_attempt(name, "deadline_after")
        assert judge(name, "deadline_after", dict(late, reply={})) == "failed"
        assert judge(name, "deadline_after", dict(late, events=[(1, "route"), (2, "choice")])) == "not placed"
    for before, after in (("off", "off"), ("1/4 Note", "1/4 Note"), ("off", "1/8 Note")):
        wrong = fake_attempt("edit.quantize", "after")
        wrong.update(before=dict(grid=before), after=dict(grid=after))
        wrong["reply"].update(before=before, after=after)
        assert judge("edit.quantize", "after", wrong) == "failed"
    admission = fake_attempt("edit.quantize", "after")
    admission["events"] = [(1, "route"), (2, "choice"), (3, "cancel")]
    assert judge("edit.quantize", "after", admission) != "passed"
    admission["events"] = [(1, "route"), (2, "choice"), (4, "press"), (3, "cancel")]
    assert judge("edit.quantize", "after", admission) == "not placed"
    for op in ("mixer.set_output_verified", "mixer.set_input_bus_verified",
               "mixer.set_send_mode_verified", "mixer.set_send_output_verified"):
        old, new, receipt = SAMPLES[op]
        assert not agrees(op, new, new, dict(receipt, success=True, state="A", cancel_received="after_change"))
    op = "mixer.insert_plugin"
    old, new, receipt = SAMPLES[op]
    assert not agrees(op, old, new, dict(receipt, slots_after=["Compressor", "EQ"], cancel_received="after_change"))
    assert not agrees(op, old, [["EQ", True], new[1]], dict(receipt, cancel_received="after_change"))
    op = "edit.create_region"
    old, new, receipt = SAMPLES[op]
    for wrong in [[["untitled", 1, 7]], [["untitled", 2, 8]]]:
        assert not agrees(op, old, wrong, dict(receipt, cancel_received="after_change"))
    delayed = fake_attempt("edit.write_chord", "deadline", fault="delayed")
    assert delayed["events"][-1][1] == "released", delayed
    library = fake_attempt("tracks.list_library", "deadline", fault="delayed_read")
    assert library["events"][-1][1] == "released", library
    missing = fake_attempt("edit.write_chord", "deadline", fault="unreleased")
    assert "worker release not witnessed" in missing["error"], missing
    late_chord = fake_attempt("edit.write_chord", "after")
    assert judge("edit.write_chord", "after", dict(late_chord, ui_after={"playhead": 7})) == "failed"
    del late_chord["reply"]["steps_confirmed"]
    assert judge("edit.write_chord", "after", late_chord) == "failed"
    assert chord_rows(LABELS, "Chord group c major", "3 bars 1 beat") == [[3, 1, "c major"]]
    old, new, body = SAMPLES["edit.write_chord"]
    grouped = chord_rows(LABELS, "Chord group c major, c major", "c major 3 bars 1 beat, c major 3 bars 3 beats")
    interrupted = dict(created_at_bar=3, created_at_beat=3, observed_at_bar=["c major"],
                       state="B", steps_confirmed=["create"], cancel_received="after_change")
    assert not agrees("edit.write_chord", old, grouped, dict(interrupted, steps_confirmed=[]))
    assert agrees("edit.write_chord", old, grouped, interrupted)
    assert not agrees("edit.write_chord", old, grouped, dict(interrupted, steps_confirmed=["root"]))
    for rows, receipt in [(old + [[4, 3, new[1][2]]], body), (old + [[3, 1, new[1][2]]], body),
                          (old + [[3, 3, "d major"]], dict(body, observed_at_bar=["d major"])),
                          (new, dict(body, steps_confirmed=["create", "root"])),
                          (new, dict(body, steps_confirmed=["create", "root", "quality"])),
                          (new, dict(body, steps_confirmed=["root", "quality"])),
                          (new, dict(body, steps_confirmed=None))]:
        assert not agrees("edit.write_chord", old, rows, dict(receipt, cancel_received="after_change"))
    unchanged = dict(events=[(1, "route")], fired=False, error=None,
                     reply=dict(state="C", write_attempted=False, selection_detail="mixer_view_unread"))
    refused = run_case(op, "before", lambda *_: unchanged)
    assert refused["status"] == "not placed" and not refused["retries"] and "mixer_view_unread" in refused["reason"]
    clean = fake_attempt(op, "before", True)
    assert reusable(op, "before", clean)
    assert not reusable(op, "before", dict(clean, after=["drift"]))
    assert not reusable(op, "after", fake_attempt(op, "after"))
    with tempfile.TemporaryDirectory() as tmp:
        cache = Path(tmp) / "run.resume.json"
        identity = dict(sha256="abc", build="1", language="en-US")
        passed = {(op, "before"), (op, "eof")}
        save_cases(cache, identity, passed)
        assert resumed_cases(cache, identity) == passed
        failed = [dict(op=op, case="deadline", reply={"error": "operation_timeout"})]
        save_cases(cache, identity, set(), failed)
        save_cases(cache, identity, passed)
        assert json.loads(cache.read_text())["last_failures"] == failed
        assert resumed_cases(cache, identity) == passed
        signatures = probe_signatures()
        assert len(signatures) == 16
        from unittest.mock import patch
        read_text = Path.read_text
        def change_bus_reader(path, *args, **kwargs):
            text = read_text(path, *args, **kwargs)
            if path.name == "recipe_runner.py":
                return text.replace("def bind_bus_output(self, receiver_name, number=5):",
                                    "def bind_bus_output(self, receiver_name, number=5):\n        pass")
            return text
        with patch.object(Path, "read_text", change_bus_reader):
            changed = probe_signatures()
        assert {key for key in signatures if signatures[key] != changed[key]} == {"mixer.set_output_verified"}
        stamped = dict(identity, probes=signatures)
        save_cases(cache, stamped, passed)
        assert resumed_cases(cache, stamped) == passed
        assert not resumed_cases(cache, dict(stamped, probes={**signatures, op: "changed"}))
        save_cases(cache, identity, passed)
        old = dict(identity, commit="a"*40)
        new = dict(old, commit="b"*40, sha256="different")
        assert not reusable_pass(op, old, new, "exact", [])
        assert reusable_pass(op, old, new, "work", ["Tests/Changed.swift"])
        assert not reusable_pass(op, old, new, "work", ["Sources/LogicProMCP/Server/OperationTrace.swift"])
        assert not reusable_pass(op, old, new, "work", None)
        channel = "Sources/LogicProMCP/Channels/AccessibilityChannel+ChordTrack.swift"
        assert reusable_pass("edit.create_region", old, new, "work", [channel])
        assert not reusable_pass("edit.write_chord", old, new, "work", [channel])
        assert not reusable_pass(op, old, dict(new, language="it"), "work", [])
        for key in identity:
            assert not resumed_cases(cache, dict(identity, **{key: "changed"}))
    assert judge(op, "before", dict(clean, popup_ids=[])) == "not placed"
    assert judge(op, "before", dict(clean, ui_before={"playhead": 1}, ui_after={"playhead": 7})) == "failed"
    assert clean["popup_ids"] == [42]
    for change in (dict(after=["unexpected"]), dict(ui_after={"window": 1}),
                   dict(reply=dict(clean["reply"], write_attempted=True)), dict(reply={})):
        assert judge(op, "before", dict(clean, **change)) == "failed"
    for name in OPS:
        disconnected = fake_attempt(name, "eof_after")
        assert judge(name, "eof_after", dict(disconnected, reply={})) == "failed"
        late = fake_attempt(name, "after")
        assert judge(name, "after", dict(late, after=None)) == "failed"
        assert judge(name, "after", dict(late, reply={"cancel_received": "after_change"})) == "failed"
    assert agrees("project.new", {}, dict(count=1, path="new", has_tracks=True), dict(
        cancel_received="after_change", phase="created_project_window_observed", document_path="new", selection="direct", mandatory_track_created=True))


class BudgetExpired(BaseException):
    pass


def expire_budget(*_):
    raise BudgetExpired()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--binary", type=Path)
    parser.add_argument("--out", type=Path)
    parser.add_argument("--resume", nargs="?", const="work", default="work", choices=("work", "exact"), help="reuse unchanged families or require matching binary")
    parser.add_argument("--only", help="comma-separated operation IDs or command names")
    parser.add_argument("--list", action="store_true")
    parser.add_argument("--check", action="store_true", help="offline fake-server checks")
    args = parser.parse_args()
    selected = {x.strip() for x in args.only.split(",")} if args.only is not None else set(OPS)
    unknown = selected - set(OPS) - {op.split(".")[1] for op in OPS}
    if unknown:
        parser.error(f"unknown commands {sorted(unknown)}")
    cases = case_order(selected)
    if args.list:
        for op, side in cases:
            print(op, side)
        return 0
    out = host = cache = None
    saved = set()
    blocked = None
    if args.binary:
        try:
            image = probe_image(args.binary)
            print(json.dumps(image), file=sys.stderr, flush=True)
        except Exception as exc:
            blocked = failure(exc)
    if args.check:
        check_edges()
        attempt = fake_attempt
    elif not blocked:
        if not args.binary or not args.out:
            parser.error("live mode requires --binary and --out")
        signal.signal(signal.SIGALRM, expire_budget)
        signal.alarm(1450)
        try:
            os.environ.pop("LOGIC_MCP_MENU_PROBE_DEADLINE", None)
            import logic_live_ax
            pid = logic_live_ax.logic_pid()
            if not pid:
                raise RuntimeError("unreadable Logic pid")
            if logic("count documents") != "0":
                raise RuntimeError("need empty Logic, open windows: " + logic("get name of every window"))
            os.environ["LOGIC_MCP_MENU_PROBE"] = "1"
            args.out.mkdir(parents=True, exist_ok=True)
            out = Path(tempfile.mkdtemp(prefix="menu-interruptions-", dir=args.out)).resolve()
            print(f"Evidence in {out}", file=sys.stderr)
            host = MenuRun(args.binary, out, False)
            host.pid, host.copy = pid, out / FIXTURE.name
            identity = host.identity(image["sha256"])
            identity["commit"] = build_commit(image)
            host.note(identity=identity)
            cache = args.out.resolve().with_name(args.out.resolve().name + ".resume.json")
            identity["probes"] = probe_signatures()
            saved = resumed_cases(cache, identity, args.resume)
            print(f"Resume file {cache}, running {len(set(cases) - saved)}/{len(cases)} cases", file=sys.stderr)
            attempt = host.attempt
        except (Exception, BudgetExpired) as exc:
            blocked = failure(exc)
    passed = 0
    failures = []
    try:
        for op, side in cases:
            start = time.monotonic()
            try:
                if (op, side) in saved:
                    print("PASS", op, side, "0.000s resumed", flush=True)
                    passed += 1
                    continue
                if not blocked:
                    result = run_case(op, side, attempt)
                    result["seconds"] = round(time.monotonic() - start, 3)
                    if out:
                        with (out / "results.jsonl").open("a") as log:
                            print(json.dumps(result, ensure_ascii=False, default=str), file=log)
                    if result["status"] == "passed":
                        if cache:
                            saved.add((op, side))
                            save_cases(cache, identity, {(op, side)})
                        print("PASS", op, side, f"{result['seconds']:.3f}s", flush=True)
                        passed += 1
                        continue
                    failures.append(dict(result, identity=case_identity(identity, op)) if cache else result)
                    reason = result.get("error") or "not placed: " + result["reason"]
                    for field in ("event_ms", "deadline_timing", "popup_samples", "popup_windows_after", "window", "cleanup_window", "ui_after", "after"):
                        if field in result:
                            reason += f" {field}=" + json.dumps(result[field], ensure_ascii=False, default=str)
                    if result.get("evidence"):
                        reason = f"{reason} evidence={result['evidence']}"
                    if result.get("foreign_document"):
                        blocked = "unidentified document left untouched"
                else:
                    reason = blocked
            except KeyboardInterrupt as exc:
                # Preserve the external stop and the last UI evidence before cleanup.
                detail = dict(error=failure(exc), window=window_reading(host) if host else {})
                if host:
                    host.note(op=op, case=side, interrupted=detail)
                print("FAIL", op, side, f"{time.monotonic()-start:.3f}s",
                      json.dumps(detail, ensure_ascii=False, default=str), flush=True)
                print(f"RESULT {passed}/{len(cases)}")
                return 130
            except BudgetExpired:
                signal.alarm(40)
                reason = blocked = "25 minute budget exhausted"
            print("FAIL", op, side, f"{time.monotonic()-start:.3f}s", str(reason).replace("\n", " "), flush=True)
    finally:
        try:
            if host:
                signal.alarm(40)
                if host.recovery_needed and not blocked == "unidentified document left untouched":
                    host.recover()
                host.finish()
                if host.copy and host.copy.exists():
                    shutil.rmtree(host.copy)
        except (Exception, BudgetExpired) as exc:
            print("Cleanup failed", failure(exc), file=sys.stderr)
            blocked = "fixture cleanup failed"
        finally:
            signal.alarm(0)
    if cache and failures:
        try:
            save_cases(cache, identity, set(), failures)
        except OSError as exc:
            print("Cannot retain failed observations", failure(exc), file=sys.stderr)
    print(f"RESULT {passed}/{len(cases)}")
    return int(passed != len(cases) or bool(blocked))


if __name__ == "__main__":
    raise SystemExit(main())
