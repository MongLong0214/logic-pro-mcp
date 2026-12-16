"""Measure Logic's Same-Colored relation on an already open disposable four-track fixture.

    python3 probe_970_same_coloured.py --disposable path/to/copy.logicx

Run with LIVE.lock configured, Mixer in Tracks view with all filters enabled, List Editors
closed, a non-editing focus and one matching selection on both surfaces. Changes selection,
never assigns a colour or saves. Discard the copy afterwards. The result describes membership
on this fixture only. It cannot identify an RGB value, palette entry or linked strip colour.
"""
import argparse
import json
import os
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
    expected = original
    try:
        for seed in (0, 1, 2, 3, 3, 2, 1, 0):
            host.select(seed, expected=expected)
            expected = (seed,)
            require(host.selection() == expected, "exclusive selection failed")
            host.same_coloured(seed)
            group = host.selection()
            # Same-Colored includes its seed. A selection without it may
            # belong to the user, even if both surfaces agree on the change.
            if seed not in group:
                expected = None
                raise ProbeError("selection lost the seed after Same-Colored; left unchanged")
            expected = group
            require(len(group) == 2 and all(i in range(4) for i in group),
                    "expected the seed and one matching peer")
            # Both members must continue to identify the same pair. Stop before
            # selecting another seed if either has already appeared elsewhere.
            for peer in group:
                require(groups.setdefault(peer, group) == group, "inconsistent colour groups")
        return sorted(set(groups.values()))
    finally:
        if expected is not None:
            if expected != original:
                host.select(original[0], expected=expected)
            require(host.selection() == original, "could not restore track selection")


class Fixture:
    def __init__(self, path):
        import objc
        from AppKit import NSRunningApplication
        from Foundation import NSBundle
        self.path = path.resolve(strict=True)
        require(self.path.suffix == ".logicx" and self.path.is_dir(), "expected a saved fixture")
        self.fixture_stat = self.path.stat()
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
        # The app can report the fixture as focused while its active control
        # belongs to another window. The window itself has no enclosing window.
        require(focus == self.window or self.ax.value(focus, "AXWindow") == self.window,
                "missing or changed focus owner")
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
                and v(self.app, "AXMainWindow") == self.window and modal is not None and not modal,
                "inactive, modal or changed window")
        raw = v(self.window, "AXDocument")
        require(isinstance(raw, str), "wrong fixture")
        try:
            document = urlsplit(raw)
            require(document.scheme == FILE_SCHEME and not document.netloc
                    and document.path.startswith("/") and not document.query and not document.fragment,
                    "wrong fixture")
            # A package can be moved and replaced while the AX URL stays unchanged.
            current = Path(unquote(document.path, errors="strict")).resolve(strict=True)
            require(current == self.path and os.path.samestat(self.fixture_stat, current.stat()), "wrong fixture")
        except (OSError, ValueError) as error:
            raise ProbeError("wrong fixture") from error
        self.check_focus()

    def inventory_role(self, element):
        role = self.ax.value(element, "AXRole")
        require(isinstance(role, str) and role, "unreadable role in fixture inventory")
        return role

    def items(self, rail):
        return [e for e in self.ax.children(rail) if self.inventory_role(e) == "AXLayoutItem"]

    def inventory(self):
        rows = self.items(self.rail)
        require(len(rows) == 4 and not any(self.inventory_role(c) == "AXDisclosureTriangle"
                for row in rows for c in self.ax.children(row)), "expected a flat fixture")
        strips = self.items(self.mixer)
        require(all(strips.count(strip) == 1 for strip in strips), "duplicate strip in fixture")
        return rows, strips

    def name(self, row, *, mixer=False):
        fields = []
        for child in self.ax.children(row):
            if self.inventory_role(child) != "AXTextField":
                continue
            if mixer:
                # Match the physical Mixer name plate, not another editable value.
                description = self.ax.value(child, "AXDescription")
                require(isinstance(description, str), "unreadable name field description")
                if not matches(description, "mixerStripNameField"):
                    continue
            fields.append(child)
        require(len(fields) == 1, "missing or ambiguous name field")
        name = self.ax.value(fields[0], "AXValue" if mixer else "AXDescription")
        require(isinstance(name, str) and name.strip(), "missing track or strip name")
        return name

    def check_layout(self):
        v = self.ax.value
        owner = v(self.mixer, "AXParent")
        siblings = self.ax.children(owner) if owner else []
        require(siblings.count(self.mixer) == 1, "missing or ambiguous mixer owner")
        modes, filters = [], []
        for sibling in siblings:
            if self.inventory_role(sibling) != "AXGroup":
                continue
            for control in self.ax.children(sibling):
                role = self.inventory_role(control)
                if role not in ("AXRadioGroup", "AXGroup"):
                    continue
                children = self.ax.children(control)
                roles = [self.inventory_role(child) for child in children]
                if role == "AXRadioGroup" and roles == ["AXRadioButton"] * 3:
                    modes.append(children)
                if role == "AXGroup" and roles == ["AXCheckBox"] * 8:
                    filters.append(children)
        labels = ("mixerPresentationSingle", "mixerPresentationTracks", "mixerPresentationAll")
        require(len(modes) == 1 and [v(c, "AXValue") for c in modes[0]] == [0, 1, 0]
                and all(matches(v(c, "AXDescription"), key) for c, key in zip(modes[0], labels)),
                "need Mixer in Tracks view")
        require(len(filters) == 1 and all(filters[0].count(c) == 1 and v(c, "AXValue") == 1
                                          for c in filters[0]),
                "need all Mixer type filters")

    def check_binding(self):
        self.check_window()
        self.check_layout()
        require(self.inventory() == (self.rows, self.strips) and len(self.strips) == 6
                and [self.name(r) for r in self.rows] == self.names
                and [self.name(s, mixer=True) for s in self.strips[:4]] == self.names,
                "fixture changed or strips out of order")

    def selection(self):
        self.check_binding()
        return self.read_selection()

    def read_selection(self):
        flags = [self.ax.value(row, "AXSelected") for row in self.rows]
        require(all(f in (True, False) for f in flags), "unreadable selection")
        selected = tuple(i for i, flag in enumerate(flags) if flag)
        # The setter replaces the Mixer selection, including after a group read.
        # Native selection order need not follow track order.
        actual = self.ax.value(self.mixer, "AXSelectedChildren")
        require(actual is not None, "unreadable Mixer selection")
        strips = list(actual)
        require(len(strips) == len(selected) and all(strips.count(self.strips[i]) == 1 for i in selected),
                "Mixer selection disagrees with the selected tracks")
        # Retained rows can still agree after their container changes windows.
        require(all(self.ax.value(area, "AXWindow") == self.window for area in (self.rail, self.mixer)),
                "missing or changed fixture window")
        # The final restoration read must retain the same project and focus
        # as the reads that authorize a setter or menu press.
        self.check_window()
        return selected

    def select(self, index, *, expected):
        # The next seed and cleanup can replace only the selection just observed.
        require(self.selection() == expected, "selection changed before setter")
        require(self.ax.set(self.mixer, "AXSelectedChildren", [self.strips[index]]) == 0,
                "selection setter failed")
        time.sleep(0.5)

    def colour_menu_path(self):
        # logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Same-Colored#value
        # value: Same-Colored
        path = [self.ax.value(self.app, "AXMenuBar")]
        require(path[0] is not None, "missing menu path")
        titles = (("Edit", "편집"), ("Select Tracks", "트랙 선택"), ("Same-Colored", "동일한 색상"))
        for index, names in enumerate(titles):
            items = [e for e in self.ax.children(path[-1]) if self.ax.value(e, "AXTitle") in names]
            require(len(items) == 1, "missing or ambiguous menu path")
            path.append(items[0])
            if index < len(titles) - 1:
                menus = self.ax.children(items[0])
                require(len(menus) == 1, "missing or ambiguous submenu path")
                path.append(menus[0])
        return path

    def same_coloured(self, seed):
        path = self.colour_menu_path()
        item = path[-1]
        require(self.ax.value(item, "AXEnabled"), "Same-Colored not available")
        require(self.selection() == (seed,), "selection changed during menu lookup")

        def check_command():
            require(self.colour_menu_path() == path, "menu path changed before press")
            require(self.ax.value(item, "AXRole") == "AXMenuItem"
                    and self.ax.value(item, "AXEnabled") is True, "Same-Colored not available")

        check_command()
        require(self.selection() == (seed,), "selection changed before press")
        # The complete fixture scan can outlast the command. Recheck the path
        # and then the seed on both surfaces without another inventory walk.
        check_command()
        require(self.read_selection() == (seed,), "selection changed before press")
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
