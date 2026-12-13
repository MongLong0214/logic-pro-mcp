"""Live MIDI boundary probe for an owned disposable project.

Compile midi_receiver.swift with swiftc. Under the live lock, call measure with
the server and receiver paths and a guard returning the verified project/locale
identity on every call. Never starts recording or assumes that sound was heard.
"""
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
    yield "send_note", dict(note=60, velocity=64, duration_ms=0), [[144, 60, 64], [128, 60, 0]]
    for key, offset in (("signed_value", 8192), ("value", 0)):
        for value, low, high in ((0, 0, 0), (16383, 127, 127), (8192, 0, 64)):
            yield "send_pitch_bend", {key: value - offset}, [[224, low, high]]


def verify(command, expected, receipt, packets):
    if not isinstance(receipt, dict) or any((
        receipt.get("operation") != "midi." + command,
        receipt.get("success") is not True, receipt.get("verified") is not False,
        receipt.get("state") != "B", receipt.get("message_count") != len(expected),
    )):
        raise ValueError(f"{command} missing send receipt: {receipt}")
    if not packets or any(not p or len(p) % 3 or any(type(b) is not int for b in p) for p in packets):
        raise ValueError(f"{command} incomplete MIDI packet")
    messages = [p[i:i + 3] for p in packets for i in range(0, len(p), 3)]
    if messages != expected:
        raise ValueError(f"{command} incorrect receiver bytes: {messages}")
    return len(messages)


def read_line(process):
    if not select.select([process.stdout], [], [], 5)[0]:
        raise TimeoutError("CoreMIDI receiver timed out")
    line = process.stdout.readline()
    if not line:
        raise RuntimeError("CoreMIDI receiver exited before reporting")
    return line.strip()


def collect(server, sink, guard, identity):
    if not identity:
        raise ValueError("missing fixture identity")
    rows = []
    for command, params, expected in cases():
        if guard() != identity:
            raise RuntimeError("fixture changed")
        call = server.tool("logic_midi", command, dict(channel=1, **params), timeout_s=10)
        # Drain asynchronous callbacks after the send receipt, preserving packet boundaries.
        time.sleep(0.2)
        sink.stdin.write("\n")
        sink.stdin.flush()
        packets = json.loads(read_line(sink))
        receipt = call["body"]
        count = verify(command, expected, receipt, packets)
        rows.append(dict(command=command, params=params, packets=packets, message_count=count,
                         sent={k: receipt[k] for k in ("operation", "success", "verified", "state", "message_count")}))
    if guard() != identity:
        raise RuntimeError("fixture changed")
    return dict(host=identity, channel=1, rows=rows, logic_recording="unmeasured", audible="unmeasured")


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
                if read_line(sink) != "ready":
                    raise RuntimeError("receiver unavailable")
                result = collect(server, sink, guard, identity)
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
        if not server.stop().get("pid_gone"):
            raise RuntimeError("server shutdown unconfirmed")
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
