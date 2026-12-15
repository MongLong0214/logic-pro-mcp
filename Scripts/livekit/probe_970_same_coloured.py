"""Measure Logic's Same-Colored relation on an already open disposable four-track fixture.

    python3 probe_970_same_coloured.py --disposable path/to/copy.logicx

Run with LIVE.lock configured, Mixer in Tracks view with all filters enabled, List Editors
closed, a non-editing focus and one matching selection on both surfaces. Changes selection,
never assigns a colour or saves. Discard the copy afterwards. The result describes membership
on this fixture only. It cannot identify an RGB value, palette entry or linked strip colour.
"""
import argparse
import json
from pathlib import Path
import sys
import time
from urllib.parse import unquote, urlsplit

from evidence import blocking_modal
from logic_live_ax import AX, HISERVICES, LOGIC_BUNDLE, matches

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "observations"))
import live_lock

FILE_SCHEME = "file"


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
        import objc
        from AppKit import NSRunningApplication
        from Foundation import NSBundle
        self.path = path.resolve(strict=True)
        require(self.path.suffix == ".logicx" and self.path.is_dir(), "expected a saved fixture")
        self.running, = NSRunningApplication.runningApplicationsWithBundleIdentifier_(LOGIC_BUNDLE)
        self.ax = AX()
        objc.loadBundleFunctions(NSBundle.bundleWithPath_(HISERVICES), self.ax.f, [
            ("AXUIElementIsAttributeSettable", b"i@@o^Z")])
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

    def check_focus(self):
        focus = self.ax.value(self.app, "AXFocusedUIElement")
        role = self.ax.value(focus, "AXRole") if focus else None
        require(role and role not in ("AXTextField", "AXTextArea", "AXComboBox"),
                "unreadable or editing focus")
        status, _ = self.ax.f["AXUIElementCopyAttributeValue"](
            focus, "AXInsertionPointLineNumber", None)
        if status in (-25205, -25212):  # Unsupported or no value.
            return
        require(status == 0, "unreadable insertion point")
        for attribute in ("AXSelectedTextRange", "AXValue"):
            status, writable = self.ax.f["AXUIElementIsAttributeSettable"](focus, attribute, None)
            require(status == 0 and writable is not None and not writable, "possible active edit")

    def check_window(self):
        require(blocking_modal() is None, "blocking panel or incomplete sheet search")
        v = self.ax.value
        modal = v(self.window, "AXModal") if self.window else None
        require(self.running.isActive() and self.window and v(self.app, "AXFocusedWindow") == self.window
                and modal is not None and not modal,
                "inactive, modal or changed window")
        document = urlsplit(v(self.window, "AXDocument") or "")
        require(document.scheme == FILE_SCHEME and not document.netloc
                and Path(unquote(document.path)).resolve() == self.path, "wrong fixture")
        self.check_focus()

    def items(self, rail):
        return [e for e in self.ax.children(rail) if self.ax.value(e, "AXRole") == "AXLayoutItem"]

    def inventory(self):
        rows = self.items(self.rail)
        require(len(rows) == 4 and not any(self.ax.value(c, "AXRole") == "AXDisclosureTriangle"
                for row in rows for c in self.ax.children(row)), "expected a flat fixture")
        return rows, self.items(self.mixer)

    def name(self, row, attribute="AXDescription"):
        field = next((c for c in self.ax.children(row)
                      if self.ax.value(c, "AXRole") == "AXTextField"), None)
        name = self.ax.value(field, attribute) if field else None
        require(isinstance(name, str) and name, "missing track or strip name")
        return name

    def check_layout(self):
        v = self.ax.value
        owner = v(self.mixer, "AXParent")
        siblings = self.ax.children(owner) if owner else []
        require(self.mixer in siblings, "missing mixer owner")
        modes, filters = [], []
        for sibling in siblings:
            if v(sibling, "AXRole") != "AXGroup":
                continue
            for control in self.ax.children(sibling):
                role = v(control, "AXRole")
                if role not in ("AXRadioGroup", "AXGroup"):
                    continue
                children = self.ax.children(control)
                roles = [v(child, "AXRole") for child in children]
                if role == "AXRadioGroup" and roles == ["AXRadioButton"] * 3:
                    modes.append(children)
                if role == "AXGroup" and roles == ["AXCheckBox"] * 8:
                    filters.append(children)
        labels = ("mixerPresentationSingle", "mixerPresentationTracks", "mixerPresentationAll")
        require(len(modes) == 1 and [v(c, "AXValue") for c in modes[0]] == [0, 1, 0]
                and all(matches(v(c, "AXDescription"), key) for c, key in zip(modes[0], labels)),
                "need Mixer in Tracks view")
        require(len(filters) == 1 and all(v(c, "AXValue") == 1 for c in filters[0]),
                "need all Mixer type filters")

    def check_binding(self):
        self.check_window()
        self.check_layout()
        require(self.inventory() == (self.rows, self.strips) and len(self.strips) == 6
                and [self.name(r) for r in self.rows] == self.names
                and [self.name(s, "AXValue") for s in self.strips[:4]] == self.names,
                "fixture changed or strips out of order")

    def selection(self):
        self.check_binding()
        flags = [self.ax.value(row, "AXSelected") for row in self.rows]
        require(all(f in (True, False) for f in flags), "unreadable selection")
        selected = tuple(i for i, flag in enumerate(flags) if flag)
        if len(selected) == 1:
            actual = self.ax.value(self.mixer, "AXSelectedChildren")
            require(actual is not None and list(actual) == [self.strips[selected[0]]],
                    "Mixer selection disagrees with the selected track")
        return selected

    def select(self, index):
        self.check_binding()
        # Inventory and name reads can outlive the focused project.
        self.check_window()
        require(self.ax.set(self.mixer, "AXSelectedChildren", [self.strips[index]]) == 0,
                "selection setter failed")
        time.sleep(0.5)

    def same_coloured(self, seed):
        # logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Same-Colored#value
        # value: Same-Colored
        menu = self.ax.value(self.app, "AXMenuBar")
        for titles in (("Edit", "편집"), ("Select Tracks", "트랙 선택")):
            item, = [e for e in self.ax.children(menu) if self.ax.value(e, "AXTitle") in titles]
            menu, = self.ax.children(item)
        item, = [e for e in self.ax.children(menu)
                 if self.ax.value(e, "AXTitle") in ("Same-Colored", "동일한 색상")]
        require(self.selection() == (seed,), "selection changed during menu lookup")
        require(self.ax.value(item, "AXEnabled"), "Same-Colored not available")
        self.check_window()
        require(self.ax.perform(item, "AXPress") == 0, "Same-Colored not available")
        time.sleep(0.5)


def run(path):
    held, release = live_lock.take("same-coloured-probe")
    if not held:
        raise ProbeError(release)
    try:
        return measure(Fixture(path))
    finally:
        release()


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--disposable", required=True, type=Path)
    groups = run(parser.parse_args().disposable)
    print(json.dumps({"same_coloured_rows": groups, "selection_restored": True,
                      "palette_index": None, "rgb": None}))
