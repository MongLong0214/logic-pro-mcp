"""Disposable profile with MCU, CC 98 metronome and OSC already bound. No setup or Learn."""
import os
import time

from recipe_runner import checkbox
from probe_2001 import run
from probe_2056 import point
from probe_2057 import stop_server
from probe_299 import require, trace, udp


def control(it, name):
    identifier = "controlBar/" + ("metronomeButton" if name == "keycmd" else "cycleButton")
    node, = [e for e, _ in it.ax.walk(it.window(), 6) if it.get(e, "AXIdentifier") == identifier]
    value = checkbox(it.get(node, "AXValue"))
    require(value is not None, identifier)
    return node, value


def measure(it, check):
    """Compare the first send on each fresh server with Logic's AX bit or UDP peer."""
    for name in ("keycmd", "mcu"):
        with point(check, name):
            if name == "mcu":
                stop_server(it)
                it.start()
            _, before = control(it, name)
            start = time.monotonic()
            if name == "keycmd":
                args = dict(port="keycmd", channel=16, controller=98)
                try:
                    body, refused = it.call("midi.send_cc", dict(args, value=127))
                finally:
                    it.call("midi.send_cc", dict(args, value=0))
            else:
                body, refused = it.call("transport.toggle_cycle")
            end = time.monotonic() + 3
            node, after = control(it, name)
            while before == after and time.monotonic() < end:
                time.sleep(.1)
                node, after = control(it, name)
            it.note(first=name, elapsed=time.monotonic()-start, before=before, after=after)
            if after != before:
                # Restore through the same native checkbox, never by replaying the command.
                require(it.ax.perform(node, "AXPress") == 0, "restore failed")
                time.sleep(.3)
                require(control(it, name)[1] == before, "control not restored")
            ports = it.read_midi_ports()
            port = "KeyCmd" if name == "keycmd" else "MCU"
            expected = "B" if name == "keycmd" else "A"
            check(name, before != after and not refused and body.get("state") == expected
                  and f"LogicProMCP-{port}-Internal" in ports,
                  (before, after, body, ports))
    with point(check, "osc"):
        stop_server(it)
        os.environ["LOGIC_MCP_OSC_SURFACE"] = "1"
        os.environ["LOGIC_MCP_OSC_TRACE"] = str(it.out / "osc.trace")
        it.start()
        selected = it.read_tracks_selected()
        body, refused = it.call("plugins.get_inventory", {"track": 0, "reveal_mixer": True})
        bound = udp(it.server.pid)
        peers = udp(it.L.logic_pid())
        connected = any(peer.endswith("->" + address) for address in bound for peer in peers)
        packets = trace(it)
        check("osc", connected and not refused and selected == it.read_tracks_selected()
              and any(" R /3/track#" in row for row in packets),
              (bound, peers, selected, packets[-4:], body))


if __name__ == "__main__":
    run(measure, "keycmd", "mcu", "osc")
