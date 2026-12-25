#!/usr/bin/env python3
"""Run inside logic-run.sh with an empty Logic host. Each case owns a fresh fixture."""
import argparse
import json
import os
from pathlib import Path
import select
import shutil
import signal
import subprocess
import tempfile
import time

from recipe_runner import FIXTURE, Live


def emit(**fields):
    print(json.dumps(fields, ensure_ascii=False), flush=True)


def logic(command):
    # An Apple event must actually return. A missing process or an empty stdout
    # is not evidence of either responsiveness or an empty project list.
    return subprocess.run(["/usr/bin/osascript", "-e",
        'if application id "com.apple.logic10" is not running then error "Logic stopped"',
        "-e", 'tell application id "com.apple.logic10" to ' + command],
        text=True, capture_output=True, timeout=4, check=True).stdout.strip()


class Probe(Live):
    def start(self):
        # Own both pipe ends without a background reader that could hold stdout
        # open after the client disconnects.
        with (self.out / "server.stderr").open("ab") as log:
            self.server = subprocess.Popen([self.binary], stdin=subprocess.PIPE,
                stdout=subprocess.PIPE, stderr=log, text=True, bufsize=1)
        self.buffer = b""
        reply = self.send("initialize", {"protocolVersion": "2024-11-05", "capabilities": {},
            "clientInfo": {"name": "automation-interruptions", "version": "1"}}, 30)
        if "result" not in reply:
            raise RuntimeError(str(reply))
        self.notify("notifications/initialized", {})

    def notify(self, method, params):
        self.server.stdin.write(json.dumps({"jsonrpc": "2.0", "method": method, "params": params}) + "\n")
        self.server.stdin.flush()

    def receive(self, request, limit=30):
        end = time.monotonic() + limit
        while True:
            while b"\n" in self.buffer:
                line, self.buffer = self.buffer.split(b"\n", 1)
                message = json.loads(line)
                if message.get("id") == request:
                    return message
            fd = self.server.stdout.fileno()
            remaining = end - time.monotonic()
            if remaining <= 0 or not select.select([fd], [], [], remaining)[0]:
                raise TimeoutError("no stdio reply")
            chunk = os.read(fd, 65536)
            if not chunk:
                raise EOFError("server closed stdout")
            self.buffer += chunk


def popup_ids(pid):
    # Same WindowServer witness as Live.popup_windows, with the original PID
    # pinned so the polling loop does not spawn lsappinfo on every frame.
    import Quartz as q
    windows = q.CGWindowListCopyWindowInfo(q.kCGWindowListOptionOnScreenOnly, 0)
    if windows is None or not any(w.get(q.kCGWindowOwnerPID) == pid for w in windows):
        raise RuntimeError("no readable Logic window population")
    level = q.CGWindowLevelForKey(q.kCGPopUpMenuWindowLevelKey)
    return {int(w[q.kCGWindowNumber]) for w in windows
            if w.get(q.kCGWindowOwnerPID) == pid and w.get(q.kCGWindowLayer) == level}


def interrupt(host, pid, case):
    server = host.server
    if popup_ids(pid) or host.overlays() or host.front() != "com.apple.logic10":
        raise RuntimeError("need Logic in front with no overlays")
    request = host.submit("tools/call", {"name": "logic_tracks", "arguments": {
        "command": "set_automation", "params": {"index": 2, "mode": "touch"}}})
    start = time.monotonic()
    ever_seen = False
    delay = {"cancel_before": 0.03, "cancel_300ms": 0.300}.get(case)
    while True:
        seen = popup_ids(pid)
        ever_seen |= bool(seen)
        elapsed = time.monotonic() - start
        # The menu goes when its item is pressed: a cancel sent then comes after the change.
        trigger = (elapsed >= delay if delay is not None
                   else ever_seen and not seen if case == "cancel_after" else bool(seen))
        if trigger or elapsed >= 6 or server.poll() is not None:
            break
        time.sleep(0.004)
    witnessed = ever_seen and not seen if case == "cancel_after" else len(seen) == 1
    fired = False
    if case.startswith("cancel") and (delay is not None or witnessed):
        host.notify("notifications/cancelled", {"requestId": request, "reason": "automation popup probe"})
        fired = True
    elif case == "disconnect" and witnessed:
        server.stdin.close()
        # EOF on the request pipe. Keep reading the final receipt on stdout.
        fired = True
    elif case == "deadline" and witnessed:
        # tracks.set_automation uses DeadlineClass.short (25 s). Only stop our
        # own server. Logic and the monotonic clock continue running.
        try:
            server.send_signal(signal.SIGSTOP)
            while time.monotonic() - start < 26:
                if popup_ids(pid) != seen:
                    witnessed = False
                    break
                time.sleep(0.05)
            fired = witnessed and popup_ids(pid) == seen
        finally:
            server.send_signal(signal.SIGCONT)
    emit(case=case, popup_ids=sorted(seen), observed_ms=round(1000 * elapsed),
         interrupted_while_open=fired and witnessed)
    try:
        reply = host.receive(request, 12)
        emit(case=case, response=reply)
        if server.stdin.closed:
            emit(case=case, server_exit=server.wait(timeout=10))
        raw = (reply.get("result", {}).get("content") or [{}])[0].get("text", "{}")
        body = json.loads(raw)
    except (TimeoutError, EOFError, ValueError, subprocess.TimeoutExpired) as exc:
        emit(case=case, response_error=str(exc))
        return False, {}
    timing = not ever_seen if case == "cancel_before" else (delay is not None or witnessed)
    return fired and timing, body if isinstance(body, dict) else {}


def judge(case, body, before, observed):
    if before != "read" or body.get("mixer_shown_and_hidden_again", True) is not True:
        return None
    refused = body.get("state") == "C" and body.get("write_attempted") is False
    if case == "deadline":
        if (refused and body.get("error") == "operation_timeout"
                and body.get("effect_unknown") is False and before == observed):
            return "deadline_before_change"
        return None
    if body.get("menu_closed") is not True or body.get("mode_before") != before:
        return None
    if (refused and body.get("error") == "cancelled" and before == observed
            and "observed_mode" in body and body["observed_mode"] in (observed, None)
            and "cancel_received" not in body):
        return "before_change"
    if (case != "cancel_before" and body.get("cancel_received") == "after_change"
            and body.get("error") != "cancelled"
            and body.get("write_attempted") is True and body.get("observed_mode") == observed
            and observed in ("read", "touch") and body.get("state") in ("A", "B")
            and (body["state"] != "A" or (observed == "touch" and body.get("verified") is True))):
        return "after_change"
    return None


def establish_read(host):
    if host.server.stdin.closed or host.server.poll() is not None:
        if host.server.poll() is None:
            host.server.wait(timeout=10)
        host.start()
    reply, refused = host.call("tracks.set_automation", {"index": 2, "mode": "read"})
    mode = host.read_strip(2, "automation")
    if refused or reply.get("verified") is not True or reply.get("observed_mode") != mode or mode != "read":
        raise RuntimeError(f"could not establish Read mode: {reply}, AX={mode}")
    return mode


def after(host, pid, case):
    # Sample before any client cleanup, Escape or server termination. A timed
    # cancellation can precede the menu, so also watch for a late popup.
    start = time.monotonic()
    clear_since = None
    while True:
        count = len(popup_ids(pid))
        now = time.monotonic()
        clear_since = None if count else (clear_since or now)
        if (clear_since and now - clear_since >= 2) or now - start >= 8:
            break
        time.sleep(0.05)
    responsive = False
    try:
        responsive = (logic("count documents") == "1" and host.L.logic_pid() == pid
                      and Path(logic("get path of front document")).resolve() == host.copy)
    except (subprocess.SubprocessError, OSError) as exc:
        emit(case=case, apple_event_error=str(exc))
    final = len(popup_ids(pid))
    emit(case=case, popup_count=count, popup_count_after_ping=final, responsive=responsive)
    return responsive and count == final == 0 and clear_since is not None and now - clear_since >= 2


def run_case(binary, folder, case):
    folder.mkdir()
    host = Probe(binary, folder, False)
    host.copy = folder / "Automation.logicx"
    if logic("count documents") != "0":
        raise RuntimeError("need an empty Logic host")
    shutil.copytree(FIXTURE, host.copy)
    pid = host.L.logic_pid()
    owned = False
    try:
        subprocess.run(["open", "-b", "com.apple.logic10", str(host.copy)], check=True, timeout=15)
        host.ready()
        if (not pid or host.L.logic_pid() != pid or logic("count documents") != "1"
                or Path(logic("get path of front document")).resolve() != host.copy
                or host.read_playing() or host.read_recording() or host.overlays()):
            raise RuntimeError("need only the stopped fixture")
        owned = True
        host.start()
        host.names["track2"] = host.read_tracks()[2]
        before = establish_read(host)
        mixer = host.read_mixer_visible()
        clean = False
        try:
            try:
                fired, body = interrupt(host, pid, case)
            finally:
                clean = after(host, pid, case)
            if not clean:
                return None
            restored = host.read_mixer_visible() == mixer
            observed = host.read_strip(2, "automation")
            order = judge(case, body, before, observed) if fired and restored else None
            emit(case=case, before=before, after=observed, mixer_restored=restored, order=order)
            return order
        finally:
            # Never send another mode press into an unidentified popup.
            if clean and not popup_ids(pid) and not host.overlays():
                emit(case=case, reset=establish_read(host))
            else:
                raise RuntimeError("could not verify safe Read reset")
    finally:
        server = host.server
        if server and server.poll() is None:
            server.terminate()
            try:
                server.wait(timeout=5)
            except subprocess.TimeoutExpired:
                server.kill()
                server.wait()
        host.record.close()
        if pid and host.L.logic_pid() == pid:
            if owned:
                host.cleanup([])
            if (logic("count documents") == "1"
                    and Path(logic("get path of front document")).resolve() == host.copy):
                host.close_own()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--binary", required=True, type=Path)
    parser.add_argument("--case", action="append", help="only these cases, in this order")
    args = parser.parse_args()
    binary = args.binary.resolve(strict=True)
    out = Path(tempfile.mkdtemp(prefix="automation-interruptions-")).resolve()
    emit(records=str(out))
    results = {}
    cases = args.case or (["cancel_before"] + ["cancel_open"] * 10
                          + ["cancel_after"] * 3 + ["cancel_300ms", "disconnect", "deadline"])
    for n, case in enumerate(cases):
        key = f"{n:02d}-{case}"
        try:
            results[key] = run_case(binary, out / key, case)
        except Exception as exc:
            emit(case=key, failure=str(exc))
            results[key] = None
    wins = [k for k, order in results.items() if "-cancel_" in k and order == "before_change"]
    open_wins = sum(k.endswith("-cancel_open") for k in wins)
    late = sum(order == "after_change" for order in results.values())
    emit(results=results, cancels_before_change=len(wins), open_cancels_before_change=open_wins,
         cancel_open="proved" if open_wins else "not proved", cancels_after_change=late,
         cancel_after="proved" if late else "not proved")
    wanted = (open_wins or "cancel_open" not in cases) and (late or "cancel_after" not in cases)
    return 0 if all(results.values()) and wanted else 1


if __name__ == "__main__":
    raise SystemExit(main())
