"""Measure Logic's Same-Colored relation on an already open disposable four-track fixture.

    python3 probe_970_same_coloured.py --disposable path/to/copy.logicx

Run exclusively, with Mixer visible and two pairs of uniquely named tracks. Changes selection,
never assigns a colour or saves. Discard the copy afterwards. The result describes membership
on this fixture only. It cannot identify an RGB value, palette entry or linked strip colour.
"""
import argparse
import json
from pathlib import Path
import time
from urllib.parse import unquote, urlsplit

from logic_live_ax import AX, LOGIC_BUNDLE, matches


class ProbeError(RuntimeError):
    pass


def require(condition, message):
    if not condition:
        raise ProbeError(message)


def measure(host):
    original = host.selection()
    require(len(original) == 1, "need one selected track")
    groups = {}
    try:
        for seed in (0, 1, 2, 3, 3, 2, 1, 0):
            host.select(seed)
            require(host.selection() == (seed,), "exclusive selection failed")
            host.same_coloured(seed)
            group = host.selection()
            require(len(group) == 2 and seed in group and all(i in range(4) for i in group),
                    "expected the seed and one matching peer")
            require(groups.setdefault(seed, group) == group, "selection changed across passes")
        require(all(groups[peer] == group for group in groups.values() for peer in group),
                "selection is not reciprocal")
        return sorted(set(groups.values()))
    finally:
        host.select(original[0])
        require(host.selection() == original, "could not restore track selection")


class Fixture:
    def __init__(self, path):
        from AppKit import NSRunningApplication
        self.path = path.resolve(strict=True)
        require(self.path.suffix == ".logicx" and self.path.is_dir(), "expected a saved fixture")
        self.running, = NSRunningApplication.runningApplicationsWithBundleIdentifier_(LOGIC_BUNDLE)
        self.ax = AX()
        self.app = self.ax.f["AXUIElementCreateApplication"](self.running.processIdentifier())
        self.window = self.ax.value(self.app, "AXFocusedWindow")
        self.check_window()
        self.rail, = [e for e, _ in self.ax.walk(self.window, 12)
                      if matches(self.ax.value(e, "AXDescription"), "trackHeadersDescription")]
        self.mixer, = [e for e, _ in self.ax.walk(self.window, 12)
                       if self.ax.value(e, "AXRole") == "AXLayoutArea"
                       and matches(self.ax.value(e, "AXDescription"), "mixerNamedElement")
                       and len(self.items(e)) == 6]
        self.rows, self.strips = self.inventory()
        self.names = [self.name(row) for row in self.rows]
        require(len(set(self.names)) == 4, "need four unique track names")
        self.targets = []
        for name in self.names:
            strip, = [s for s in self.strips if self.ax.value(s, "AXDescription") == name]
            self.targets.append(strip)

    def check_window(self):
        v = self.ax.value
        modal = v(self.window, "AXModal") if self.window else None
        require(self.running.isActive() and self.window and v(self.app, "AXFocusedWindow") == self.window
                and modal is not None and not modal and not v(self.window, "AXSheets"),
                "inactive, modal or changed window")
        document = urlsplit(v(self.window, "AXDocument") or "")
        require(document.scheme == "file" and not document.netloc
                and Path(unquote(document.path)).resolve() == self.path, "wrong fixture")

    def items(self, rail):
        return [e for e in self.ax.children(rail) if self.ax.value(e, "AXRole") == "AXLayoutItem"]

    def inventory(self):
        rows = self.items(self.rail)
        require(len(rows) == 4 and not any(self.ax.value(c, "AXRole") == "AXDisclosureTriangle"
                for row in rows for c in self.ax.children(row)), "expected a flat fixture")
        return rows, self.items(self.mixer)

    def name(self, row):
        field, = [c for c in self.ax.children(row) if self.ax.value(c, "AXRole") == "AXTextField"]
        name = self.ax.value(field, "AXValue") or self.ax.value(field, "AXDescription")
        require(name, "missing track name")
        return name

    def check_binding(self):
        self.check_window()
        require(self.inventory() == (self.rows, self.strips)
                and [self.name(r) for r in self.rows] == self.names
                and [self.ax.value(s, "AXDescription") for s in self.targets] == self.names,
                "fixture changed")

    def selection(self):
        self.check_binding()
        flags = [self.ax.value(row, "AXSelected") for row in self.rows]
        require(all(f in (True, False) for f in flags), "unreadable selection")
        return tuple(i for i, flag in enumerate(flags) if flag)

    def select(self, index):
        self.check_binding()
        require(self.ax.set(self.mixer, "AXSelectedChildren", [self.targets[index]]) == 0,
                "selection setter failed")
        time.sleep(0.5)

    def same_coloured(self, seed):
        # logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Same-Colored#value
        menu = self.ax.value(self.app, "AXMenuBar")
        for titles in (("Edit", "편집"), ("Select Tracks", "트랙 선택")):
            item, = [e for e in self.ax.children(menu) if self.ax.value(e, "AXTitle") in titles]
            menu, = self.ax.children(item)
        item, = [e for e in self.ax.children(menu)
                 if self.ax.value(e, "AXTitle") in ("Same-Colored", "동일한 색상")]
        require(self.selection() == (seed,), "selection changed during menu lookup")
        require(self.ax.value(item, "AXEnabled") and self.ax.perform(item, "AXPress") == 0,
                "Same-Colored not available")
        time.sleep(0.5)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--disposable", required=True, type=Path)
    fixture = Fixture(parser.parse_args().disposable)
    print(json.dumps({"same_coloured_rows": measure(fixture), "selection_restored": True,
                      "palette_index": None, "rgb": None}))
