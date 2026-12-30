"""The server starts on the first use: the very first command of a fresh session is an MCU button, and Logic takes it.

The first OSC and key-command sends need a connected surface and a learned binding. probe_299.py, probe_291.py --eq and probe_1516.py make those and
send right after the start.
"""
import time

from recipe_runner import checkbox
from probe_2001 import run
from probe_299 import require


def cycle(it):
    node, = [e for e, _ in it.ax.walk(it.window(), 6) if it.get(e, "AXIdentifier") == "controlBar/cycleButton"]
    value = checkbox(it.get(node, "AXValue"))
    require(value is not None, "cycle button")
    return node, value


def measure(it, check):
    """Compare the first send of a fresh server with Logic's own button."""
    ports = [p for p in it.read_midi_ports() if p.startswith("LogicProMCP")]
    check("idle", not ports, ("ports before the first command", ports))
    _, before = cycle(it)
    start = time.monotonic()
    body, refused = it.call("transport.toggle_cycle")
    end = time.monotonic() + 3
    node, after = cycle(it)
    while before == after and time.monotonic() < end:
        time.sleep(.1)
        node, after = cycle(it)
    it.note(elapsed=time.monotonic() - start, before=before, after=after)
    if after != before:
        # Restore through the same native checkbox, never by replaying the command.
        require(it.ax.perform(node, "AXPress") == 0, "restore failed")
        time.sleep(.3)
        require(cycle(it)[1] == before, "control not restored")
    ports = it.read_midi_ports()
    check("mcu", before != after and not refused and body.get("state") == "A" and "LogicProMCP-MCU-Internal" in ports,
          (before, after, body, ports))


if __name__ == "__main__":
    run(measure, "idle", "mcu")
