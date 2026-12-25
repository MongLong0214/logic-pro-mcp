"""Inspect a stopped project's raw AX position displays. Only goto_position moves the playhead."""
import argparse
import json
from pathlib import Path
import shutil
import subprocess
import tempfile
import time

from recipe_runner import FIXTURE, Live


def dump(host, tag, root):
    for element, depth in host.ax.walk(root, 10):
        data = {key: host.get(element, key) for key in
                ("AXRole", "AXTitle", "AXDescription", "AXValue", "AXValueDescription",
                 "AXIdentifier", "AXMinValue", "AXMaxValue", "AXSelectedText")}
        if tag.endswith("bar") and data["AXRole"] in ("AXButton", "AXCheckBox"):
            continue
        print(tag, depth, json.dumps({k: v for k, v in data.items() if v is not None},
                                     ensure_ascii=False, default=str), flush=True)


def sample(host, tag):
    if host.front() != "com.apple.logic10" or host.overlays() or host.read_playing():
        raise RuntimeError("need Logic in front, stopped, with no dialogs or menus")
    bar, = [e for e, _ in host.ax.walk(host.window(), 6)
            if host.get(e, "AXRole") == "AXGroup"
            and host.L.matches(host.get(e, "AXDescription"), "controlBarGroupLabel")
            and any(host.get(child, "AXRole") == "AXCheckBox" for child in host.ax.children(e))]
    dump(host, tag + ".bar", bar)
    time.sleep(0.5)
    dump(host, tag + ".settled.bar", bar)
    try:
        host.press_menu(["navigateMenuBar", "goToMenuItem", "goToPositionMenuItem"])
        end = time.monotonic() + 5
        while time.monotonic() < end:
            for window in host.get(host.app(), "AXWindows") or []:
                if host.L.matches(host.get(window, "AXTitle"), "goToPositionDialogTitle"):
                    time.sleep(0.2)
                    dump(host, tag + ".dialog", window)
                    host.dismiss(window)
                    return
            time.sleep(0.1)
        raise RuntimeError("no Go To dialog")
    finally:
        host.cleanup([])


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--binary", required=True)
    parser.add_argument("--fixture", action="store_true", help="use a fresh disposable project in an empty host")
    parser.add_argument("positions", nargs="*")
    args = parser.parse_args()
    out = Path(tempfile.mkdtemp(prefix="position-fields-")).resolve()
    host = Live(args.binary, out, False)
    try:
        if args.fixture:
            if host.read_document_count():
                raise RuntimeError("expected empty host")
            host.copy = out / "Probe.logicx"
            shutil.copytree(FIXTURE, host.copy)
            subprocess.run(["open", "-b", "com.apple.logic10", str(host.copy)], check=True)
            host.ready()
        host.start()
        sample(host, "before")
        for target in args.positions:
            if target == "record":
                print("record", host.call("transport.record", {}), flush=True)
                time.sleep(1.5)
                print("stop", host.call("transport.stop", {}), flush=True)
                time.sleep(1)
                sample(host, "after-record")
                continue
            print("goto", target, host.call("transport.goto_position", {"position": target}), flush=True)
            sample(host, "after-" + target)
    finally:
        if host.server:
            host.server.terminate()
            host.server.wait(timeout=5)
        if (args.fixture and host.copy and host.read_document_count() == 1
                and Path(host.osa("get path of front document")).resolve() == host.copy):
            host.close_own()
        print("records", out)


if __name__ == "__main__":
    main()
