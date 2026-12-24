"""Exercise only the Region header on a disposable copy of QualFixtureR11."""
import json
import shutil
import subprocess
import tempfile
import time
from pathlib import Path
from urllib.parse import unquote, urlparse

from livekit.logic_live_ax import AX, LOGIC_BUNDLE, control_bar_boxes, label, logic_pid, matches

ROOT = Path.home() / ".hermes/cache/logic-cto"
FIXTURE = ROOT / "impl-logic13/R11/fixture/QualFixtureR11.logicx"
FOLDED = "chevron.right"
INSPECTORS = {s.casefold() for s in label("mixerInspectorContext")[1]}
REGIONS = {s.casefold() for s in label("regionHelpKeyword")[1]}


def only(items, what):
    if len(items) != 1:
        raise RuntimeError(f"Expected one {what}, found {len(items)}")
    return items[0]


def run(project):
    ax = AX()
    get = ax.value
    pid = logic_pid()
    if not pid:
        raise RuntimeError("Logic is not running")
    app = ax.f["AXUIElementCreateApplication"](pid)

    def window():
        return only([w for w in get(app, "AXWindows") or []
                     if Path(unquote(urlparse(get(w, "AXDocument") or "").path)).resolve() == project
                     and control_bar_boxes(ax, w)], "fixture Arrange window")

    def groups():
        return [e for e, _ in ax.walk(window(), 10) if get(e, "AXRole") == "AXGroup"]

    content = only([e for e in groups() if matches(get(e, "AXDescription"), "trackContentExplicit")],
                   "track content")
    regions = [e for e, _ in ax.walk(content, 8) if get(e, "AXRole") == "AXLayoutItem"
               and matches(get(e, "AXHelp"), "regionHelpKeyword")]
    target = only([e for e in regions if matches(get(e, "AXHelp"), "regionKindMidi")], "MIDI region")
    for e in regions:
        state = get(e, "AXSelected")
        if state is None:
            raise RuntimeError("Unreadable region selection")
        if bool(state) != (e == target):
            window()
            ax.set(e, "AXSelected", True)  # Logic toggles the bit.
    time.sleep(0.6)
    if any(get(e, "AXSelected") != (e == target) for e in regions):
        raise RuntimeError("Could not confirm the fixture MIDI selection")

    def children(node, role):
        return [e for e in ax.children(node) if get(e, "AXRole") == role]

    def section():
        inspector = only([e for e in groups() if str(get(e, "AXDescription")).strip().casefold()
                          in INSPECTORS], "Inspector")
        result = []
        for group in children(only(children(inspector, "AXList"), "Inspector list"), "AXGroup"):
            for header in children(group, "AXGroup"):
                for button in children(header, "AXButton"):
                    name = str(get(button, "AXDescription")).strip().casefold()
                    if name in REGIONS and any(str(get(t, "AXValue")).strip().casefold().startswith(name)
                                               for t in children(header, "AXStaticText")):
                        result.append((group, button))
        return only(result, "Region header")

    def dump(phase, group):
        print(phase, flush=True)
        for node, depth in ax.walk(group, 18):
            data = {key: get(node, key) for key in ("AXDescription", "AXTitle", "AXIdentifier",
                                                    "AXValue", "AXEnabled", "AXDisclosing", "AXExpanded")}
            print("  " * depth, get(node, "AXRole"), ax.frame(node),
                  {key: value for key, value in data.items() if value is not None}, flush=True)

    group, button = section()
    dump("BEFORE", group)
    if get(button, "AXIdentifier") != FOLDED:
        raise RuntimeError("Expected a collapsed Region section")
    try:
        print("Open AXPress", ax.perform(button, "AXPress"), flush=True)
        time.sleep(1.5)
        group, button = section()
        dump("AFTER OPEN PRESS", group)
        if get(button, "AXIdentifier") == FOLDED:
            raise RuntimeError("Region stayed collapsed")
    finally:
        group, button = section()
        if get(button, "AXIdentifier") != FOLDED:
            print("Restore AXPress", ax.perform(button, "AXPress"), flush=True)
            time.sleep(1.5)
        group, button = section()
        dump("AFTER RESTORE", group)
        if get(button, "AXIdentifier") != FOLDED:
            raise RuntimeError("Collapse was not confirmed")


def main():
    folder = Path(tempfile.mkdtemp(prefix="region-probe-", dir=ROOT / "astra")).resolve()
    project = folder / (folder.name + ".logicx")
    shutil.copytree(FIXTURE, project)
    print(project, flush=True)
    subprocess.run(["open", "-b", LOGIC_BUNDLE, str(project)], check=True)
    try:
        time.sleep(14)
        run(project)
    finally:
        path = json.dumps(str(project), ensure_ascii=False)
        script = f'''tell application id "{LOGIC_BUNDLE}"
            set copies to every document whose path is {path}
            if (count of copies) is not 1 then error "Cannot identify fixture copy"
            close (item 1 of copies) saving no
        end tell'''
        subprocess.run(["osascript", "-e", script], check=True, timeout=30)
        shutil.rmtree(folder)


if __name__ == "__main__":
    main()
