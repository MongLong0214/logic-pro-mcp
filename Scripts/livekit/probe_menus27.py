#!/usr/bin/env python3
"""#2048 findings 4 and 5 on this Mac, one disposable fixture per part. Run inside logic-run.sh with no project open.

--part sidechain: a Send from track 1 makes a Bus with a source; a Compressor on track 0 then takes that Bus as its side
chain (set), the server and the plug-in's own menu read it back, and the side chain goes back to none.
--part automation: track 2 goes to touch, latch and write and back to read after each, every step read back from the
strip's automation group without the server. Trim is refused and changes nothing.

Prints PASS/FAIL per step and one RESULT line. records.jsonl beside it holds every reply.
"""
import argparse
from pathlib import Path
import re
import shutil
import subprocess
import time
import traceback

from recipe_runner import FIXTURE, Live


def logic(command):
    return subprocess.run(["/usr/bin/osascript", "-e",
        'if application id "com.apple.logic10" is not running then error "Logic stopped"',
        "-e", 'tell application id "com.apple.logic10" to ' + command],
        text=True, capture_output=True, timeout=6, check=True).stdout.strip()


class Probe(Live):
    def side_chain_source(self, editor):
        """The plug-in's own menu, read without the server: every checked leaf, then cancelled."""
        controls = self.ax.children(editor)
        if any(self.get(e, "AXHelp") for e in controls):
            popup, = [e for e in controls if self.get(e, "AXRole") == "AXPopUpButton"
                      and self.L.matches(self.get(e, "AXHelp"), "sideChainPopupHelp")]
        else:
            popup, = [e for e, caption in zip(controls, controls[1:]) if self.get(e, "AXRole") == "AXPopUpButton"
                      and self.L.matches(self.get(caption, "AXValue") or "", "sideChainCaption")]
        menus = lambda: [e for parent in (popup, editor) for e in self.ax.children(parent) if self.get(e, "AXRole") == "AXMenu"]
        if menus():
            raise RuntimeError("side chain menu already open")
        self.ax.perform(popup, "AXPress")
        end = time.monotonic() + 2
        while not menus() and time.monotonic() < end:
            time.sleep(0.05)
        roots = menus()
        if len(roots) != 1:
            raise RuntimeError(f"expected one side chain menu, found {len(roots)}")
        leaves = []
        try:
            def visit(parent, depth):
                for item in self.ax.children(parent):
                    sub = [e for e in self.ax.children(item) if self.get(e, "AXRole") == "AXMenu"]
                    if sub:
                        visit(sub[0], depth + 1)
                    elif title := self.get(item, "AXTitle"):
                        leaves.append((title, depth, bool(self.get(item, "AXMenuItemMarkChar"))))
            visit(roots[0], 0)
        finally:
            self.ax.perform(roots[0], "AXCancel")
            end = time.monotonic() + 2
            while menus() and time.monotonic() < end:
                time.sleep(0.05)
            if menus():
                raise RuntimeError("side chain menu still open")
        self.note(side_chain_menu=leaves, caption=self.get(popup, "AXValue"))
        return {"checked": [t for t, depth, mark in leaves if depth and mark],
                "top_checked": [t for t, depth, mark in leaves if not depth and mark],
                "leaves": [t for t, depth, _ in leaves if depth]}


def verdict(results, name, ok, detail):
    results.append((name, bool(ok)))
    print(f"{'PASS' if ok else 'FAIL'} {name} {detail}", flush=True)


def sidechain(host, results):
    host.names["track0"], host.names["track1"] = host.read_tracks()[:2]
    made = dict(track=1, via="send", name="Menus27 return")
    preview, refused = host.call("mixer.ensure_aux_bus_verified", made)
    if refused or preview.get("outcome") != "preview":
        raise RuntimeError(f"no return preview: {preview}")
    approved = dict(made, confirmed=True, allow_create_aux=True, idempotency_key=preview["idempotency_key"],
                    confirmed_plan_hash=preview["confirmed_plan_hash"])
    reply, refused = host.call("mixer.ensure_aux_bus_verified", approved)
    bus = reply.get("bus") or preview.get("bus")
    if refused or not isinstance(bus, int):
        raise RuntimeError(f"no return made: {reply}")
    verdict(results, "return-from-track-1", True, f"bus={bus}")
    inserted, refused = host.call("mixer.insert_plugin", dict(track=0, plugin_name="Compressor", slot=1, confirmed=True))
    if refused:
        raise RuntimeError(f"no Compressor: {inserted}")
    target = dict(track=0, slot=1, plugin_name="Compressor")
    before, refused = host.call("mixer.get_side_chain_verified", target)
    offered = before.get("offered") or []
    # English and French name the source (`Bus 1 ← Keys`), Korean its own word for the bus (`Bus 1  (버스 1)`).
    arrow = [t for t in offered if re.match(rf"Bus {bus}\b", t) and ("←" in t or "(" in t)]
    verdict(results, "offered-once", not refused and len(arrow) == 1, f"offered={offered}")
    wanted = {"kind": "bus", "number": bus}
    done, refused = host.call("mixer.set_side_chain_verified", dict(target, source=wanted, expected_current={"kind": "none"}))
    verdict(results, "set-bus-with-source", not refused and done.get("state") == "A" and done.get("after") == wanted,
            f"state={done.get('state')} error={done.get('error')} after={done.get('after')}")
    with host.mixer_for_read():
        seen = host.read_threshold(side_chain=True)
    verdict(results, "set-read-by-menu", seen["checked"] == arrow, f"checked={seen['checked']}")
    read, refused = host.call("mixer.get_side_chain_verified", target)
    verdict(results, "read-back", not refused and read.get("source") == wanted and read.get("title") in arrow,
            f"source={read.get('source')} title={read.get('title')}")
    back, refused = host.call("mixer.set_side_chain_verified", dict(target, source={"kind": "none"}, expected_current=wanted))
    verdict(results, "none-again", not refused and back.get("state") == "A" and back.get("after") == {"kind": "none"},
            f"state={back.get('state')} error={back.get('error')} after={back.get('after')}")
    with host.mixer_for_read():
        seen = host.read_threshold(side_chain=True)
    verdict(results, "none-read-by-menu", seen["checked"] == [] and len(seen["top_checked"]) == 1,
            f"checked={seen['checked']} top={seen['top_checked']}")


def automation(host, results):
    track = 2
    host.names["track2"] = host.read_tracks()[track]

    def shown():
        with host.mixer_for_read(True):
            _, strip, _ = host.target_strip(track, host.mixer_area())
        text = strip["automation"]
        if text in ("read", "touch", "latch", "write", "off"):
            return text
        words = [w.strip() for w in re.split("[,，、]", text)]
        return "trim" if any(host.L.matches(w, "automationModeTrim") for w in words) else text

    def step(name, mode):
        reply, refused = host.call("tracks.set_automation", {"index": track, "mode": mode})
        now = shown()
        verdict(results, name, not refused and reply.get("state") == "A" and reply.get("observed_mode") == mode and now == mode,
                f"state={reply.get('state')} error={reply.get('error')} observed={reply.get('observed_mode')} strip={now!r}")

    step("read-first", "read")
    for mode in ("touch", "latch", "write"):
        step(mode, mode)
        step(f"{mode}-back-to-read", "read")
    step("touch-again", "touch")      # with Trim on, the strip would say T-Touch
    reply, refused = host.call("tracks.set_automation", {"index": track, "mode": "trim"})
    now = shown()
    verdict(results, "trim-refused", refused and reply.get("state") == "C" and now == "touch",
            f"state={reply.get('state')} error={reply.get('error')} strip={now!r}")
    step("read-last", "read")


def run(binary, out, part):
    results = []
    host = Probe(binary, out, False)
    host.copy = out / "Menus27.logicx"
    if logic("count documents") != "0":
        raise RuntimeError("need an empty Logic host")
    shutil.copytree(FIXTURE, host.copy)
    pid = host.L.logic_pid()
    owned = False
    try:
        subprocess.run(["open", "-b", "com.apple.logic10", str(host.copy)], check=True, timeout=15)
        host.ready()
        if (not pid or host.L.logic_pid() != pid or logic("count documents") != "1"
                or Path(logic("get path of front document")).resolve() != host.copy.resolve()
                or host.read_playing() or host.read_recording() or host.overlays()):
            raise RuntimeError("need only the stopped fixture")
        owned = True
        host.start()
        (sidechain if part == "sidechain" else automation)(host, results)
    finally:
        if host.server and host.server.poll() is None:
            host.server.stdin.close()
            try:
                host.server.wait(timeout=15)
            except subprocess.TimeoutExpired:
                host.server.terminate()
                host.server.wait(timeout=5)
        host.record.close()
        if pid and host.L.logic_pid() == pid:
            if owned:
                host.cleanup([])
            if (logic("count documents") == "1"
                    and Path(logic("get path of front document")).resolve() == host.copy.resolve()):
                host.close_own()
    return results


def main():
    parser = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    parser.add_argument("--binary", required=True, type=Path)
    parser.add_argument("--out", required=True, type=Path)
    parser.add_argument("--part", required=True, choices=["sidechain", "automation"])
    args = parser.parse_args()
    args.out.mkdir(parents=True, exist_ok=True)
    try:
        results = run(args.binary.resolve(strict=True), args.out.resolve(), args.part)
    except Exception as error:
        traceback.print_exc()
        print(f"FAIL {args.part} {type(error).__name__}: {' '.join(str(error).split())[:400]}", flush=True)
        results = [(args.part, False)]
    passed = sum(ok for _, ok in results)
    print(f"RESULT {passed}/{len(results)}", flush=True)
    return int(passed != len(results) or not results)


if __name__ == "__main__":
    raise SystemExit(main())
