"""Listen independently for cancelled notes and ownership changes."""
import json
import queue
import subprocess
import time
from probe_2001 import run
from probe_299 import require
from probe_2056 import point


def cancellation(it, check):
    it.call("midi.list_ports")
    try:
        it.listen()
        connected(it, "MIDI")
        notes = ";".join(f"{60+i},{500*i},2000,64" for i in range(10))
        request = it.submit("tools/call", {"name": "logic_midi", "arguments": {
            "command": "play_sequence", "params": {"notes": notes}}})
        end = time.monotonic() + 5
        while len(it.read_midi_in()) < 2:
            require(time.monotonic() < end, it.read_midi_in())
            time.sleep(.005)
        it.server.stdin.write(json.dumps({"jsonrpc": "2.0", "method": "notifications/cancelled",
                                         "params": {"requestId": request, "reason": "probe"}}) + "\n")
        it.server.stdin.flush()
        time.sleep(.5)
        early = it.read_midi_in()
        time.sleep(6.5)
        heard = it.read_midi_in()
        check("cancel", early == heard == ["903C40", "903D40", "803C00", "803D00"], (early, heard))
        try:
            it.note(reply=it.receive(request, limit=5))
        except queue.Empty:
            it.note(reply="cancelled request not returned")
    finally:
        if it.listener and it.listener.poll() is None:
            it.listener.terminate()
            it.listener.wait(5)


def stop_server(it, crash=False):
    if it.server and it.server.poll() is None:
        if crash:
            it.server.kill()
        else:
            it.server.stdin.close()
        try:
            it.server.wait(12)
        except subprocess.TimeoutExpired:
            it.server.kill()
            it.server.wait(5)
            raise
        require(it.server.returncode == (-9 if crash else 0), it.server.returncode)


def connected(it, port):
    end = time.monotonic() + 10
    while f"connected LogicProMCP-{port}-Internal" not in (it.out / "listen.log").read_text():
        require(time.monotonic() < end, f"no listener on {port}")
        time.sleep(.05)


def takeover(it, check, mode):
    from recipe_runner import Live
    out = it.out / mode
    out.mkdir()
    other = Live(it.binary, out, False)
    other.copy, other.pinned_document = it.copy, it.pinned_document
    note = dict(note=60, velocity=64, duration_ms=50)
    pair = ["903C40", "803C00"]
    try:
        it.call("midi.list_ports")
        it.call("mixer.bank", {"direction": "left"})
        it.listen()
        connected(it, "MIDI")
        it.call("midi.send_note", note)
        time.sleep(.3)
        require(it.read_midi_in() == pair, it.read_midi_in())
        owner_surface = "connected LogicProMCP-MCU-Internal" in (it.out / "listen.log").read_text()
        other.start()
        body, refused = other.call("midi.send_note", note)
        time.sleep(.3)
        check(mode + "-held", refused and body.get("state") == "C" and body.get("write_attempted") is False
              and it.read_midi_in() == pair, (body, it.read_midi_in()))
        stop_server(it, crash=mode == "crash")
        # Publish the replacement source before attaching the independent receiver.
        other.call("midi.list_ports")
        other.listen()
        with point(check, mode + "-note"):
            connected(other, "MIDI")
            body, refused = other.call("midi.send_note", note)
            time.sleep(.5)
            ports = other.read_midi_ports()
            check(mode + "-note", not refused and other.read_midi_in() == pair
                  and all(ports.count(f"LogicProMCP-{p}-Internal") == 1 for p in ("MIDI", "KeyCmd", "Scripter")),
                  (body, other.read_midi_in(), ports))
        require(owner_surface, "first server never published the control surface")
        # A bank move needs a whole second bank: with fewer strips Logic slides the row by less than eight, and the
        # server can't tell that from no move (State B, 12-30). Never run control-surface setup.
        while len(other.read_tracks()) < 18:
            count = len(other.read_tracks())
            other.call("tracks.create_audio")
            require(len(other.read_tracks()) == count + 1, "cannot prepare second bank")
        other.call("tracks.select", {"index": 0})
        require(other.read_tracks_selected() == [0], other.read_tracks_selected())
        other.call("mixer.bank", {"direction": "left"})
        connected(other, "MCU")
        # How long does Logic take to show itself on the ports of a new owner?
        began = time.monotonic()
        while time.monotonic() - began < 30:
            body, refused = other.call("mixer.bank", {"direction": "left"})
            if body.get("state") != "C":
                break
            time.sleep(1)
        it.note(surface_after_seconds=round(time.monotonic() - began, 1), mode=mode, state=body.get("state"), error=body.get("error"))
        mark = len(other.read_surface_out())
        body, refused = other.call("mixer.bank", {"direction": "right"})
        time.sleep(.3)
        heard = other.read_surface_out()[mark:]
        ports = other.read_midi_ports()
        check(mode + "-surface", not refused and body.get("state") == "A" and "MCU:902F7F" in heard
              and ports.count("LogicProMCP-MCU-Internal") == 1, (body, heard, ports))
    finally:
        for client in (it, other):
            if client.listener and client.listener.poll() is None:
                client.listener.terminate()
                client.listener.wait(5)
        try:
            stop_server(other)
        finally:
            other.record.close()


def measure(it, check):
    with point(check, "cancel"):
        cancellation(it, check)
    for mode in ("normal", "crash"):
        completed = set()

        def record(name, ok, detail):
            completed.add(name)
            check(name, ok, detail)

        try:
            if it.server.poll() is not None:
                it.start()
            takeover(it, record, mode)
        except TimeoutError:
            raise
        except Exception as error:
            it.note(mode=mode, error=repr(error))
            for suffix in ("held", "note", "surface"):
                # Preserve independent results already measured by this run.
                if mode + "-" + suffix not in completed:
                    check(mode + "-" + suffix, False, repr(error))


if __name__ == "__main__":
    run(measure, "cancel", "normal-held", "normal-note", "normal-surface",
        "crash-held", "crash-note", "crash-surface")
