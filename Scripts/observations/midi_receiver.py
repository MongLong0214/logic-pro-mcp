"""Live MIDI boundary probe for an owned disposable project.

Compile midi_receiver.swift with swiftc. Under the live lock, call measure with
the server and receiver paths and a guard returning the verified project/locale
identity on every call. Never starts recording or assumes that sound was heard.
"""
from datetime import datetime, timezone
import json
from pathlib import Path
import select
import subprocess
import sys
import time

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT))
from Scripts.verify.live.mcp import Server


def cases():
    for size in (1, 128):
        notes = list(range(size))
        yield "send_chord", dict(notes=notes, velocity=1, duration_ms=0), (
            [[144, n, 1] for n in notes] + [[128, n, 0] for n in notes])
    for duration in (0, 500, 2000):
        yield "send_note", dict(note=60, velocity=64, duration_ms=duration), [[144, 60, 64], [128, 60, 0]]
    for key, offset in (("signed_value", 8192), ("value", 0)):
        for value, low, high in ((0, 0, 0), (16383, 127, 127), (8192, 0, 64)):
            yield "send_pitch_bend", {key: value - offset}, [[224, low, high]]
    for params in (dict(value=16384), dict(signed_value=-8193), dict(value=8192, signed_value=0)):
        yield "send_pitch_bend", params, []


TOLERANCE_MS = 100
CHORD = dict(notes=[60, 64, 67], velocity=1, duration_ms=10000)
ONS = [[144, n, 1] for n in CHORD["notes"]]
OFFS = [[128, n, 0] for n in CHORD["notes"]]


def messages(packets):
    result = []
    for packet in packets:
        data = packet["bytes"]
        if (not data or len(data) % 3 or any(type(b) is not int for b in data)
                or type(packet["timeStamp"]) is not int or packet["timeStamp"] < 0
                or type(packet["received"]) is not int or packet["received"] <= 0):
            raise ValueError("invalid MIDI packet")
        result.extend(data[i:i + 3] for i in range(0, len(data), 3))
    return result


def elapsed(packets, clock):
    # An immediate MIDI send can have a zero timestamp. Never mix clocks within a pair.
    field = "timeStamp" if all(p["timeStamp"] for p in packets) else "received"
    ticks = packets[-1][field] - packets[0][field]
    if any(type(clock[k]) is not int or clock[k] <= 0 for k in ("numer", "denom")):
        raise ValueError("invalid Mach timebase")
    return ticks * clock["numer"] / clock["denom"] / 1_000_000


def verify(command, params, expected, receipt, packets, clock):
    if messages(packets) != expected:
        raise ValueError(f"{command} incorrect receiver bytes")
    if not expected:
        if receipt.get("state") != "C" or receipt.get("error") != "invalid_params" or receipt.get("success") is not False:
            raise ValueError(f"missing pitch bend refusal: {receipt}")
        return
    if (receipt.get("operation") != "midi." + command or receipt.get("state") != "B"
            or receipt.get("success") is not True or receipt.get("verified") is not False
            or receipt.get("message_count") != len(expected)):
        raise ValueError(f"{command} missing send receipt: {receipt}")
    duration = params.get("duration_ms", 0)
    if duration and abs(elapsed(packets, clock) - duration) > TOLERANCE_MS:
        raise ValueError(f"note duration outside tolerance: {elapsed(packets, clock)} ms")


def read_line(process):
    if not select.select([process.stdout], [], [], 5)[0]:
        raise TimeoutError("CoreMIDI receiver timed out")
    line = process.stdout.readline()
    if not line:
        raise RuntimeError("CoreMIDI receiver exited before reporting")
    return line.strip()


def drain(sink):
    sink.stdin.write("\n")
    sink.stdin.flush()
    return json.loads(read_line(sink))


def verify_cancelled(row, clock):
    before, after = row["before_cancel"], row["after_cancel"]
    if (row["params"] != CHORD or messages(before) != ONS or messages(after) != OFFS
            or not 0 <= elapsed(before + after, clock) < CHORD["duration_ms"] / 2):
        raise ValueError("cancelled chord did not release each started note early")


def cancel_chord(server, sink, clock):
    # A cancelled JSON-RPC request may never reply. Synchronize on actual receiver bytes.
    rid = "receiver-held-chord"
    server._write({"jsonrpc": "2.0", "id": rid, "method": "tools/call",
                   "params": {"name": "logic_midi", "arguments": {
                       "command": "send_chord", "params": dict(channel=1, **CHORD)}}})
    before, after = [], []
    deadline = time.monotonic() + 3
    try:
        while time.monotonic() < deadline and len(messages(before)) < len(ONS):
            time.sleep(0.02)
            before.extend(drain(sink))
    finally:
        server._write({"jsonrpc": "2.0", "method": "notifications/cancelled",
                       "params": {"requestId": rid, "reason": "receiver cleanup check"}})
    # Keep the server alive for normal release even if cancellation was ignored.
    deadline = time.monotonic() + CHORD["duration_ms"] / 1000 + 1
    while time.monotonic() < deadline and len(messages(after)) < len(OFFS):
        time.sleep(0.05)
        after.extend(drain(sink))
    time.sleep(0.2)
    after.extend(drain(sink))
    row = dict(params=CHORD, before_cancel=before, after_cancel=after)
    verify_cancelled(row, clock)
    return row


def collect(server, sink, guard, identity, clock):
    captured = datetime.now(timezone.utc).astimezone().isoformat()
    rows = []
    for command, params, expected in cases():
        if guard() != identity:
            raise RuntimeError("fixture changed")
        call = server.tool("logic_midi", command, dict(channel=1, **params), timeout_s=10)
        time.sleep(0.2)
        packets = drain(sink)
        receipt = call["body"] or {}
        verify(command, params, expected, receipt, packets, clock)
        keys = ("operation", "success", "verified", "state", "message_count") if expected else ("state", "error", "success")
        rows.append(dict(command=command, params=params, packets=packets,
                         receipt={k: receipt[k] for k in keys}))
    if guard() != identity:
        raise RuntimeError("fixture changed")
    cancelled = cancel_chord(server, sink, clock)
    if guard() != identity:
        raise RuntimeError("fixture changed")
    return dict(host=identity, captured_at=captured, timebase=clock, channel=1, rows=rows, cancelled=cancelled,
                logic_recording="unmeasured", audible="unmeasured")


def measure(binary, receiver, guard):
    identity = guard()
    if not identity:
        raise ValueError("missing fixture identity")
    server = Server(str(binary))
    try:
        server.start()
        # The router defers publishing virtual MIDI sources until the first MIDI request.
        server.tool("logic_midi", "list_ports", timeout_s=15)
        with subprocess.Popen([receiver], stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True) as sink:
            try:
                clock = json.loads(read_line(sink))
                result = collect(server, sink, guard, identity, clock)
            finally:
                sink.stdin.close()
                try:
                    sink.wait(timeout=3)
                except subprocess.TimeoutExpired:
                    sink.kill()
                    raise
            if sink.returncode:
                raise RuntimeError("receiver failed")
    finally:
        original = sys.exc_info()[1]
        try:
            if not server.stop().get("pid_gone"):
                raise RuntimeError("server shutdown unconfirmed")
        except Exception as cleanup:
            if original is not None:
                raise cleanup from original
            raise
    return result


def label(catalog, key, locale):
    entry = catalog["labels"][key]
    derived = entry.get("coverage_derived", {}).get(locale)
    if derived:
        return derived.split(":")[-1]
    if locale == "en-US":
        return entry["canonical"]
    return next(text for text, row in entry["provenance"].items() if row["locale"] == locale)


def check_host(catalog, host):
    locale = host["locale"]
    if (locale not in catalog["supported_locales"]
            or host["build"] != catalog["logic"]["build"]
            or host["version"] != catalog["logic"]["version"]
            or host["title"] != f"Receiver-{locale} - " + label(catalog, "arrangeWindowTitleSuffix", locale)
            or host["menu"].split(", ").count(label(catalog, "editMenuBar", locale)) != 1):
        raise ValueError("unexpected Logic build or locale")


def main():
    """Run from the repository root with python3 -m Scripts.observations.midi_receiver."""
    import argparse
    from Scripts import observation_host

    parser = argparse.ArgumentParser(description="Measure an open, disposable Receiver-LOCALE.logicx copy")
    parser.add_argument("server", type=Path)
    parser.add_argument("receiver", type=Path)
    parser.add_argument("project", type=Path)
    parser.add_argument("locale")
    args = parser.parse_args()
    catalog = json.loads((ROOT / "docs/locale/ui-labels.json").read_text())
    project = args.project.resolve(strict=True)
    if project.name != f"Receiver-{args.locale}.logicx":
        parser.error("expected a named disposable copy")

    def osa(script):
        return subprocess.check_output(["osascript", "-e", script], text=True, timeout=10).strip()

    def guard():
        actual = osa('''tell application id "com.apple.logic10"
            if (count documents) is not 1 then error "expected one project"
            return path of front document
        end tell''')
        if actual.rstrip("/") != str(project):
            raise RuntimeError("wrong project")
        prefix = 'tell application "System Events" to tell process "Logic Pro" to get '
        if osa(prefix + "frontmost") != "true":
            raise RuntimeError("Logic lost focus")
        host = dict(observation_host.host(), locale=args.locale,
                    pid=int(osa(prefix + "unix id")), title=osa(prefix + "title of front window"),
                    menu=osa(prefix + "name of every menu bar item of menu bar 1"))
        check_host(catalog, host)
        return host

    print(json.dumps(measure(args.server, args.receiver, guard), ensure_ascii=False))


if __name__ == "__main__":
    main()
