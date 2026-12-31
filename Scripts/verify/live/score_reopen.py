"""Korean Logic Pro live qualification for ScoreMeasurement. Run under the live lock."""
import argparse
from functools import lru_cache
import ctypes
from hashlib import sha256
from io import BytesIO
import json
import os
from pathlib import Path
import plistlib
import re
import signal
import subprocess
import stat
import sys
import tempfile
import time
import unicodedata
from typing import NamedTuple, Optional
from urllib.parse import unquote, urlsplit

from AppKit import NSRunningApplication, NSApplicationActivateIgnoringOtherApps
import Quartz

from . import cfbridge, exclusive
from .score_fixture import (
    EDITS, FIRST, INSTRUMENT, MUTE, PITCH, REPEAT, STAGES, TIMING, VELOCITY, generate, verify_midi
)


def menu_entry(name):
    spec = COMMANDS[name]
    return spec if language == "ko" else dict(spec, path=spec["path_en"])


def check(ok, label):
    if not ok:
        raise RuntimeError(label)


HANGUL = re.compile("[가-힣]")
_TABLE = json.loads(Path(__file__).with_name("score_commands.json").read_text(encoding="utf-8"))
COMMANDS, ENGLISH = _TABLE["commands"], _TABLE["english"]
# The release gate runs this driver in Korean and in English. Host.require_locale sets which of them Logic shows.
language = "ko"


def ui(text):
    """The text below in the language of the running Logic. A Korean text without an English one is an error."""
    if language == "ko":
        return text
    return ENGLISH[text] if HANGUL.search(text) else ENGLISH.get(text, text)


def shows(value, text):
    """Whether an element says `text`. English titles and descriptions differ in their capitals only."""
    return value == ui(text) or (language == "en" and isinstance(value, str) and value.casefold() == ui(text).casefold())


class TransientRead(RuntimeError):
    """Logic was too busy to answer an AX read, or the element was replaced."""


# kAXErrorCannotComplete and kAXErrorInvalidUIElement.
TRANSIENT_AX = (-25204, -25202)


def wait(fn, label, timeout=10):
    """Poll fn within the deadline. A transient AX read is only "not yet":
    the next poll re-resolves from the window list. Outside wait() it
    remains a failure, and the deadline still fails closed."""
    until = time.monotonic() + timeout
    while True:
        try:
            result = fn()
        except TransientRead as error:
            if time.monotonic() > until:
                raise TimeoutError(f"{label} ({error})") from error
            time.sleep(0.12)
            continue
        if result:
            return result
        if time.monotonic() > until:
            raise TimeoutError(label)
        time.sleep(0.12)


def unique(items, label):
    check(len(items) == 1, f"{label} count {len(items)}")
    return items[0]


def clean(value):
    if isinstance(value, str):
        return unicodedata.normalize("NFC", value).replace("\xa0", " ")
    return value


def installed_host(app):
    """Refuse a second installation or an app replaced since this launch."""
    installed = Path("/Applications/Logic Pro.app").resolve(strict=True)
    bundle = Path(app.bundleURL().path()).resolve(strict=True)
    executable = Path(app.executableURL().path()).resolve(strict=True)
    check(bundle == installed and executable.parent == bundle / "Contents/MacOS"
          and not app.isTerminated(), "running Logic application")
    plist = bundle / "Contents/Info.plist"
    info = plistlib.loads(plist.read_bytes())
    pin = Path(__file__).resolve().parents[3] / "docs/locale/ui-labels.json"
    expected = json.loads(pin.read_text())["logic"]
    check(info.get("CFBundleIdentifier") == app.bundleIdentifier() == Host.bundle
          and info.get("CFBundleExecutable") == executable.name
          and info.get("CFBundleShortVersionString") == expected["version"]
          and info.get("CFBundleVersion") == expected["build"]
          and plist.stat().st_mtime <= app.launchDate().timeIntervalSince1970(), "running Logic build")


def identity(info):
    check(stat.S_ISREG(info.st_mode) and info.st_nlink == 1, "ordinary evidence file")
    return info.st_dev, info.st_ino, info.st_size, info.st_ctime_ns, info.st_mtime_ns


def snapshot(path):
    """Read a single ordinary private file once, with a stable path and identity."""
    before = identity(path.lstat())
    check(path.resolve(strict=True) == path and before[2] <= 32 * 1024 * 1024, "unexpected evidence file")
    with os.fdopen(os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK), "rb") as source:
        check(identity(os.fstat(source.fileno())) == before, "evidence replaced")
        data = source.read(before[2] + 1)
        check(len(data) == before[2] and identity(os.fstat(source.fileno())) == before
              and identity(path.lstat()) == before, "evidence changed")
    return data


class Window(NamedTuple):
    element: int
    subrole: str
    document: Optional[str]
    path: Optional[Path]


def document_path(document):
    """Only a local, identifiable document can prove that a package is absent."""
    check(isinstance(document, str) and document and not any(ord(c) < 32 for c in document),
          "unreadable document")
    if document.startswith("/"):
        path = document
    else:
        check(document.startswith(("file:///", "file://localhost/"))
              and not re.search(r"[%](?![0-9A-Fa-f]{2})|[?#]", document), "invalid document URL")
        path = unquote(urlsplit(document).path, errors="strict")
    check(path.startswith("/") and not path.startswith("//") and "\0" not in path
          and Path(path).name not in ("", ".."), "invalid document path")
    return Path(path).resolve()


class LaneUnavailable(RuntimeError):
    """The original live claim no longer proves exclusive access."""


class PendingWindowRead(Exception):
    """Only a read in the post-New poll can request another observation."""


@lru_cache(None)
def korean(key):
    catalog = Path(__file__).resolve().parents[3] / "docs/locale/ui-labels.json"
    entry = json.loads(catalog.read_text())["labels"][key]
    return unique([v for v in [entry["canonical"], *entry["variants"]] if HANGUL.search(v)],
                  "Korean label " + key)


def label(key):
    """The catalog's name for `key` in the language of the running Logic."""
    if language == "ko":
        return korean(key)
    catalog = Path(__file__).resolve().parents[3] / "docs/locale/ui-labels.json"
    return ENGLISH.get(korean(key)) or json.loads(catalog.read_text())["labels"][key]["canonical"]


class Host:
    polling_new = False
    bundle = "com.apple.logic10"

    def __init__(self):
        apps = NSRunningApplication.runningApplicationsWithBundleIdentifier_(self.bundle)
        self.host = unique(apps, "running instance")
        installed_host(self.host)
        self.ax = cfbridge.AX(self.host.processIdentifier(), messaging_timeout_s=1.5)
        check(self.ax.ax.AXIsProcessTrusted(), "Accessibility unavailable")
        vp = ctypes.c_void_p
        self.setter = self.ax.ax.AXUIElementSetAttributeValue
        self.setter.argtypes = [vp, vp, vp]
        self.setter.restype = ctypes.c_int
        self.hit = self.ax.ax.AXUIElementCopyElementAtPosition
        self.hit.argtypes = [vp, ctypes.c_float, ctypes.c_float, ctypes.POINTER(vp)]
        self.hit.restype = ctypes.c_int
        self.ax.ax.AXUIElementCreateSystemWide.argtypes = []
        self.ax.ax.AXUIElementCreateSystemWide.restype = vp
        initial = self.inventory()
        self.initial_documents = [(v.element, v.document) for v in initial if v.document]
        self.existing = [v.element for v in initial]
        self.existing_documents = {v.path for v in initial if v.path}
        check(all(self.value(w, "Identifier") != "newProjectDialog" for w in self.existing), "existing chooser")
        check(all(self.value(w, "Modal") == 0 and not self.find(w, "Sheet", depth=1)
                  and self.value(w, "Identifier") not in ("open-panel", "save-panel", "_NS:1217")
                  and self.value(w, "Title") not in ("설정", ENGLISH["설정"]) for w in self.existing), "existing dialog")
        self.check_lane()
        self.require_locale()
        self.host.activateWithOptions_(NSApplicationActivateIgnoringOtherApps)
        wait(lambda: self.value(self.ax.app, "Frontmost"), "frontmost Logic")

    def require_locale(self):
        status, bar = self.ax.copy(self.ax.app, "AXMenuBar")
        check(status == 0 and bar, "unreadable menu bar")
        global language
        titles = [self.value(item, "Title") for item in self.find(bar, "MenuBarItem", depth=1)]
        found = [name for name, title in (("ko", korean("trackMenuBar")), ("en", "Track")) if titles.count(title) == 1]
        check(len(found) == 1, "unsupported host locale")
        language = found[0]

    def active(self):
        self.check_lane()
        check(self.value(self.ax.app, "Frontmost") and not self.host.isTerminated(), "focus or process changed")

    def value(self, e, key):
        item = self.ax.value(e, "AX" + key)
        # An unsupported optional attribute (e.g. Document on the chooser)
        # still means absent. Required identity fields must actually be read.
        if self.polling_new and (item["status"] == cfbridge.AX_CANNOT_COMPLETE or
                                 (item["status"] == cfbridge.AX_ATTRIBUTE_UNSUPPORTED
                                  and key in ("Frontmost", "Role", "Subrole"))):
            raise PendingWindowRead
        if item["status"] in TRANSIENT_AX:
            raise TransientRead(f"read {key} {item['status']}")
        check(item["status"] in (0, *cfbridge.AX_ANSWERS), f"read {key} {item['status']}")
        return clean(item["value"])

    def children(self, e, name="Children"):
        item = self.ax.elements(e, "AX" + name)
        if self.polling_new and item["status"] in (cfbridge.AX_CANNOT_COMPLETE, cfbridge.AX_ATTRIBUTE_UNSUPPORTED):
            raise PendingWindowRead
        if item["status"] in TRANSIENT_AX:
            raise TransientRead(f"list {name} {item['status']}")
        check(item["status"] in (0, *cfbridge.AX_ANSWERS), f"list {name} {item['status']}")
        return item["elements"] or []

    def untitled(self, window):
        title = ui("무제") + r"(?: \d+)? - " + label("arrangeWindowTitleSuffix")
        return bool(re.fullmatch(title, self.value(window, "Title") or ""))

    def window(self, w):
        check(type(w) is int and w > 0, "window handle")
        role = self.value(w, "Role")
        if role == "AXHelpTag":
            check(not self.owned or not self.ax.same(w, self.owned), "owner role")
            return None
        check(role == "AXWindow", "invalid window member")
        kind = self.value(w, "Subrole")
        if kind in ("AXDialog", "AXSystemDialog", "AXFloatingWindow"):
            return Window(w, kind, None, None)
        check(kind == "AXStandardWindow", "unknown window type")
        doc = self.value(w, "Document")
        if doc is not None:
            return Window(w, kind, doc, document_path(doc))

        # Only the expected chooser, settings or a fresh untitled document
        # may lack a URL. None of those can prove the saved package is gone.
        chooser = self.creating and self.value(w, "Identifier") == "newProjectDialog"
        settings = self.in_settings and shows(self.value(w, "Title"), "설정")
        bound = self.owned and self.ax.same(w, self.owned) and self.document is None
        check(chooser or settings or ((self.creating or bound) and self.fresh(w) and self.untitled(w)),
              "unidentified standard window")
        return Window(w, kind, None, None)

    def inventory(self):
        """Missing, malformed or unidentified windows never establish disappearance."""
        for attempt in range(4):
            try:
                answer = self.ax.elements(self.ax.app, "AXWindows")
                if self.polling_new and answer.get("status") in (
                        cfbridge.AX_CANNOT_COMPLETE, cfbridge.AX_ATTRIBUTE_UNSUPPORTED):
                    raise PendingWindowRead
                if answer.get("status") in TRANSIENT_AX:
                    raise TransientRead(f"list Windows {answer.get('status')}")
                windows = answer.get("elements")
                check(answer.get("status") == 0 and isinstance(windows, list), "window list")
                views = []
                for w in windows:
                    view = self.window(w)
                    if view is not None:
                        check(not any(self.ax.same(w, v.element) for v in views), "duplicate window")
                        views.append(view)
                return views
            except TimeoutError:
                raise  # A termination or live deadline must unwind through cleanup.
            except (RuntimeError, ValueError, OSError) as error:
                if self.polling_new:
                    raise
                if attempt == 3:
                    if isinstance(error, TransientRead):
                        raise
                    raise RuntimeError("unreadable AXWindows inventory or document") from error
                time.sleep(.15)

    def windows(self):
        return [v.element for v in self.inventory()]

    def flag(self, element, key="Value"):
        value = self.value(element, key)
        check(type(value) in (int, float, bool) and value in (0, 1), "unreadable control " + key)
        return bool(value)

    def modal_owner(self, dialog):
        """AXMain can lag a focus switch. Check the first document behind the dialog too."""
        self.active()
        views = self.inventory()
        owner = next((v for v in views[1:] if v.subrole == "AXStandardWindow"), None)
        check(self.owned and owner and self.ax.same(owner.element, self.owned)
              and owner.document == self.document and self.fresh(self.owned)
              and views[0].subrole in ("AXDialog", "AXSystemDialog")
              and self.ax.same(views[0].element, dialog) and self.fresh(dialog)
              and self.flag(dialog, "Modal"), "modal owner changed")
        if owner.document is None:
            check(self.untitled(self.owned), "untitled owner changed")
        main = self.flag(owner.element, "Main")
        if owner.document is None or not main:
            # The release fixture stays open. Only unchanged, inactive documents
            # from the initial inventory may sit behind the generated project.
            check(views[1] is owner, "ambiguous modal owner")
            for other in views[2:]:
                check(other.subrole == "AXStandardWindow" and not self.fresh(other.element)
                      and any(self.ax.same(other.element, w) and other.document == doc
                              for w, doc in self.initial_documents)
                      and not self.flag(other.element, "Main") and not self.flag(other.element, "Modal")
                      and not self.find(other.element, "Sheet", depth=1), "ambiguous background owner")
        if main:
            check(all(not self.flag(v.element, "Main") for v in views[1:] if v is not owner),
                  "competing modal owner")
        else:
            # Opening and saving can clear AXMain even before the first save.
            ident = self.value(dialog, "Identifier")
            bound_bounce = (ident == "_NS:1217" and self.pending_bounce
                            and self.ax.same(self.pending_bounce, dialog) and owner.path == self.project)
            check(ident in ("open-panel", "save-panel") or bound_bounce,
                  "ambiguous panel owner")

    def front_view(self):
        self.active()
        views = self.inventory()
        return views[0] if views else None

    def front(self):
        view = self.front_view()
        return view.element if view else None

    def current(self, target):
        w = self.front()
        check(w and self.ax.same(target, w), "window changed")

    def fresh(self, w):
        return w and all(not self.ax.same(w, prior) for prior in self.existing)

    def walk(self, root, depth=10):
        if depth > 0:
            for kid in self.children(root):
                role = self.value(kid, "Role")
                yield kid, role
                if role not in ("AXMenu", "AXMenuItem", "AXToolbar", "AXTable", "AXList",
                                "AXOutline", "AXBrowser", "AXLayoutArea", "AXLayoutItem"):
                    yield from self.walk(kid, depth - 1)

    def find(self, root, role, name=None, ident=None, depth=10):
        return [e for e, kind in self.walk(root, depth) if kind == "AX" + role
                and (ident is None or self.value(e, "Identifier") == ident)
                and (name is None or any(shows(self.value(e, key), name) for key in ("Title", "Description")))]

    def one(self, root, *args, **kw):
        return unique(self.find(root, *args, **kw), f"{args} {kw}")

    def press(self, target, action="AXPress"):
        self.active()
        result = self.ax.perform(target, action)
        check(result in (0, cfbridge.AX_CANNOT_COMPLETE), f"{action} {result}")
        time.sleep(0.12)

    def set(self, e, val, key="Value"):
        self.active()
        attr = cfbridge.cfstring("AX" + key)
        flag = isinstance(val, bool)
        obj = (ctypes.c_void_p.in_dll(self.ax.cf, "kCFBoolean" + str(val)) if flag
               else cfbridge.cfstring(val))
        try:
            result = self.setter(e, attr, obj)
            check(result == 0, f"write {key} {result}")
        finally:
            if not flag:
                self.ax.cf.CFRelease(obj)
            self.ax.cf.CFRelease(attr)
        time.sleep(0.16)

    def click(self, w, e):
        pos, size = self.value(e, "Position"), self.value(e, "Size")
        x, y = pos["x"] + size["w"] / 2, pos["y"] + size["h"] / 2
        events = [Quartz.CGEventCreateMouseEvent(None, kind, (x, y), Quartz.kCGMouseButtonLeft)
                  for kind in (Quartz.kCGEventLeftMouseDown, Quartz.kCGEventLeftMouseUp)]
        check(all(event is not None for event in events), "mouse events")
        self.current(w)
        desktop = self.ax.ax.AXUIElementCreateSystemWide()
        check(desktop, "system-wide accessibility element")
        try:
            for root in (self.ax.app, desktop):
                hit = ctypes.c_void_p()
                try:
                    check(self.hit(root, x, y, ctypes.byref(hit)) == 0 and hit.value, "hit test")
                    check(self.ax.same(hit.value, e), "obscured element")
                finally:
                    if hit.value:
                        self.ax.cf.CFRelease(hit.value)
        finally:
            self.ax.cf.CFRelease(desktop)
        self.current(w)
        # Logic ignores clicks posted to its pid on track-header controls.
        # The hit tests above prove the element is topmost at this point.
        for event in events:
            Quartz.CGEventPost(Quartz.kCGHIDEventTap, event)
        time.sleep(0.35)

    def command_item(self, path, selector, position):
        """Re-read the menu bar each time. Logic can replace it after closing a panel."""
        status, bar = self.ax.copy(self.ax.app, "AXMenuBar")
        if status in TRANSIENT_AX:
            raise TransientRead(f"read MenuBar {status}")
        check(status in (0, cfbridge.AX_NO_VALUE), "unreadable menu bar")
        if not bar:
            return None
        menus = self.find(bar, "MenuBarItem", depth=1)
        entries = [e for e in menus if self.value(e, "Title") == path[0]]
        if not entries:
            return None
        parent = unique(entries, "menu bar entry")
        if selector == "globalMenuItemCall:":
            # This dispatcher is shared. Require the complete measured hierarchy too.
            if position >= len(menus) or not self.ax.same(menus[position], parent):
                return None
            for title in path[1:]:
                menus = self.find(parent, "Menu", depth=1)
                if not menus:
                    return None
                items = self.find(unique(menus, "submenu"), "MenuItem", title, depth=1)
                if not items:
                    return None
                parent = unique(items, "named command")
            check(self.value(parent, "Identifier") == selector, "wrong command identifier")
            return parent

        if selector == "saveDocumentAs:":
            roots = self.find(parent, "Menu", depth=1)
            if not roots:
                return None
            direct = self.find(unique(roots, "File menu"), "MenuItem", ident=selector, depth=1)
            return unique(direct, selector) if direct else None

        hits = []
        remaining = 768

        def visit(node, depth):
            nonlocal remaining
            listing = self.ax.elements(node, "AXChildren")
            status = listing["status"]
            if status in TRANSIENT_AX:
                raise TransientRead(f"list command tree {status}")
            if status in cfbridge.AX_ANSWERS and self.value(node, "Role") == "AXMenuItem":
                return
            check(status == 0 and type(listing["elements"]) is list, "unreadable command tree")
            for child in listing["elements"]:
                remaining -= 1
                check(remaining >= 0 and depth < 10, "incomplete command tree")
                role = self.value(child, "Role")
                check(role in ("AXMenu", "AXMenuItem"), "unexpected menu child")
                if role == "AXMenuItem" and self.value(child, "Identifier") == selector:
                    hits.append(child)
                visit(child, depth + 1)

        visit(parent, 0)
        return unique(hits, selector) if hits else None

    def tracks_key(self, w):
        """Require the owned Tracks window to have keyboard focus after MIDI export."""
        self.current(w)
        check(self.ax.same(w, self.owned) and self.document == self.value(w, "Document"),
              "selection target changed")
        status, key = self.ax.copy(self.ax.app, "AXFocusedWindow")
        if status in TRANSIENT_AX:
            raise TransientRead(f"read FocusedWindow {status}")
        check(status in (0, cfbridge.AX_NO_VALUE), "unreadable key window")
        if not key or not self.ax.same(w, key) or not self.flag(w, "Main"):
            return False
        tracks = self.one(w, "Group", label("arrangeWindowTitleSuffix"), depth=1)
        status, element = self.ax.copy(self.ax.app, "AXFocusedUIElement")
        for _ in range(16):
            if not element or status != 0:
                return False
            if self.ax.same(element, tracks):
                return True
            role = self.value(element, "Role")
            if not role or role in ("AXTextField", "AXTextArea", "AXComboBox", "AXWindow"):
                return False
            status, element = self.ax.copy(element, "AXParent")
        return False

    def selection_snapshot(self, window, title):
        """Only structural evidence. Never log project titles, paths or focused text."""
        self.current(window)
        status, key = self.ax.copy(self.ax.app, "AXFocusedWindow")
        key_owned = status == 0 and bool(key) and self.ax.same(window, key)
        status, focus = self.ax.copy(self.ax.app, "AXFocusedUIElement")
        role = self.value(focus, "Role") if status == 0 and focus else None
        status, bar = self.ax.copy(self.ax.app, "AXMenuBar")
        entries = self.find(bar, "MenuBarItem", title, depth=1) if status == 0 and bar else []
        menus = self.find(entries[0], "Menu", depth=1) if len(entries) == 1 else []
        count = len(self.find(menus[0], "MenuItem", depth=1)) if len(menus) == 1 else None
        return dict(window=self.value(window, "Role"), main=self.flag(window, "Main"),
                    key_owned=key_owned, focus_role=role, edit_children=count)

    def menu(self, name, window=None):
        spec = menu_entry(name)
        path, selector = spec["path"], spec["identifier"]
        select = selector == "selectAll:"
        check(not select or window, "selection requires Tracks")

        reason = "not observed"
        settled = []

        def ready():
            nonlocal reason
            self.active()
            if window:
                self.current(window)
            if select and not self.tracks_key(window):
                reason = "Tracks focus unavailable"
                return None
            command = self.command_item(path, selector, spec["bar"])
            if command and not self.flag(command, "Enabled") and not settled:
                settled.append(True)
                self.settle(command)
                if name == "export_midi":
                    self.probe("settled")
            if not command or not self.flag(command, "Enabled"):
                reason = "selector missing" if not command else "selector disabled"
                return None
            if window:
                self.current(window)
            if select:
                if not self.tracks_key(window):
                    reason = "Tracks focus changed"
                    return None
                self.tracks()
            check(self.value(command, "Identifier") == selector, "command changed")
            return command

        try:
            command = wait(ready, "menu not ready: " + selector + " " + path[-1], 8)
        except TimeoutError as error:
            if not select or not str(error).startswith("menu not ready: "):
                raise
            try:
                state = self.selection_snapshot(window, path[0])
            except TimeoutError:
                raise
            except (RuntimeError, ValueError, OSError) as diagnostic:
                state = {"unavailable": type(diagnostic).__name__}
            raise TimeoutError(f"{error} ({reason}) {json.dumps(state)}") from error
        self.press(command)

    def editing(self):
        """True when focus is an inline text editor, or unreadable (an open
        rename field reads that way)."""
        status, focus = self.ax.copy(self.ax.app, "AXFocusedUIElement")
        if status != 0 or not focus:
            return True
        role = self.ax.value(focus, "AXRole")
        return role["status"] != 0 or role["value"] in ("AXTextField", "AXTextArea")

    def send_key_code(self, code):
        script = ('tell application "System Events" to tell process "Logic Pro"\n'
                  f' if unix id is not {self.host.processIdentifier()} then error "process changed"\n'
                  ' if not frontmost then error "focus lost"\n'
                  f' key code {code}\nend tell')
        subprocess.run(["osascript", "-e", script], check=True, timeout=6)

    def settle(self, item, timeout=3.0):
        """An open inline editor (e.g. the rename field after creating a
        marker) disables every project-level File command. Commit it with
        Return, cancel with Escape only if still editing, then poll the item."""
        for code in (36, 53):
            if not self.editing():
                return
            self.send_key_code(code)
            end = time.monotonic() + timeout
            while True:
                if self.flag(item, "Enabled"):
                    return
                if time.monotonic() >= end:
                    break
                time.sleep(0.1)

    def probe(self, tag):
        """Read-only: log 파일 > 내보내기, its all-MIDI item and 저장 Enabled
        before the export press. Presses nothing; a read failure is logged,
        not raised. Only the deadline still unwinds."""
        top, parent, title = menu_entry("export_midi")["path"]
        state = dict(tag=tag)
        try:
            status, bar = self.ax.copy(self.ax.app, "AXMenuBar")
            check(status == 0 and bar, f"read MenuBar {status}")
            file = self.one(self.one(bar, "MenuBarItem", top, depth=1), "Menu", depth=1)
            export = self.one(file, "MenuItem", parent, depth=1)
            state["export"] = self.value(export, "Enabled")
            state["item"] = self.value(self.one(self.one(export, "Menu", depth=1), "MenuItem", title, depth=1),
                                       "Enabled")
            state["save"] = self.value(self.one(file, "MenuItem", "저장", depth=1), "Enabled")
        except TimeoutError:
            raise  # A termination or live deadline must unwind through cleanup.
        except Exception as error:
            state["error"] = repr(error)[:200]
        print("export probe", json.dumps(state, ensure_ascii=False), flush=True)

    def popup(self, w, popup, value, *, bound=False):
        value = ui(value)
        require_target = self.modal_owner if bound else self.current
        if self.value(popup, "Value") == value:
            return
        require_target(w)
        self.press(popup)
        menu = self.one(popup, "Menu", depth=1)
        item = self.one(menu, "MenuItem", value, depth=1)
        require_target(w)
        self.press(item)
        wait(lambda: self.value(popup, "Value") == value, "popup " + value)

    def dialog(self, ident=None, title=None, timeout=12):
        def found():
            w = self.front()
            if self.fresh(w) and (not ident or self.value(w, "Identifier") == ident) and (
                    not title or any(shows(self.value(w, key), title) for key in ("Title", "Description"))):
                return w
        return wait(found, "new dialog " + str(ident or title), timeout)

    def close_window(self, w):
        self.current(w)
        close = self.ax.copy(w, "AXCloseButton")[1]
        check(close and self.fresh(w), "own close control")
        self.press(close)
        wait(lambda: all(not self.ax.same(w, other) for other in self.windows()), "window closed")

    def destination(self, w, directory):
        where = self.one(w, "PopUpButton", ident="where popup")
        url = self.value(where, "URL")
        if url is None:
            # The open panel's location popup exposes only the folder name.
            # Fixture folders have unique random names.
            return self.value(where, "Value") == directory.name
        return isinstance(url, str) and url.startswith("file://") and document_path(url) == directory.resolve()

    def confirm_path(self, w, field, dest):
        self.modal_owner(w)
        check(self.ax.same(field, self.one(w, "TextField", ident="PathTextField"))
              and self.value(field, "Value").rstrip("/") == dest and self.flag(field, "Focused"),
              "path field changed")
        self.modal_owner(w)
        self.hid_key(36)

    def hid_key(self, code):
        # The file panel's Go To sheet ignores AXConfirm, AXPress and keys
        # posted to Logic's pid; it answers only the HID event stream (Return
        # commits, Escape dismisses). Callers have just verified it in front.
        events = [Quartz.CGEventCreateKeyboardEvent(None, code, down) for down in (True, False)]
        check(all(event is not None for event in events), "key event")
        self.active()
        for event in events:
            Quartz.CGEventPost(Quartz.kCGHIDEventTap, event)
        time.sleep(0.12)

    def go_to_folder(self, w):
        self.modal_owner(w)
        check(self.value(w, "Identifier") in ("open-panel", "save-panel"), "panel focus")
        script = ('tell application "System Events" to tell process "Logic Pro"\n'
                  f' if unix id is not {self.host.processIdentifier()} then error "process changed"\n'
                  ' if not frontmost then error "focus lost"\n'
                  ' if (value of attribute "AXIdentifier" of window 1) is not in '
                  '{"open-panel","save-panel"} then error "panel lost"\n'
                  f' key code 5 using {{command down, shift down}}\nend tell')
        subprocess.run(["osascript", "-e", script], check=True, timeout=6)

    def panel(self, path, button, opening=False, package=False):
        ident = "open-panel" if opening else "save-panel"
        w = self.dialog(ident)
        self.pending_panel = w
        self.modal_owner(w)
        time.sleep(0.35)
        if opening or not self.destination(w, path.parent):
            self.go_to_folder(w)
            field = wait(lambda: self.find(w, "TextField", ident="PathTextField"), "Go to Folder")[0]
            dest = str(path if opening else path.parent)
            self.modal_owner(w)
            self.set(field, dest)
            time.sleep(0.55)
            for _ in range(2):
                check(self.value(field, "Value").rstrip("/") == dest, "path autocomplete")
                time.sleep(0.15)
            if package and not opening and path == self.project:
                self.pending_save = (w, self.owned, field)
            self.confirm_path(w, field, dest)
            if package:
                self.pending_save = None
            wait(lambda: not self.find(w, "TextField", ident="PathTextField"), "Go to Folder closed")
            time.sleep(0.4)
        if not opening:
            if package:
                check(self.value(self.one(w, "RadioButton", "패키지"), "Value") == 1, "package")
            field = self.one(w, "TextField", ident="saveAsNameTextField")
            self.modal_owner(w)
            self.set(field, path.stem)
        for _ in range(2):
            time.sleep(0.26)
            self.modal_owner(w)
            check(self.destination(w, path.parent), "destination folder")
            if opening:
                listing = self.one(w, "Outline", ident="ListView")
                row = unique(self.children(listing, "SelectedRows"), "selected path")
                names = [self.value(f, "Value") for f in self.find(row, "TextField")]
                check(path.name in names and path.is_file(), "selected source")
            else:
                check(self.value(field, "Value") in (path.name, path.stem), "output name")
                check(not os.path.lexists(path) and not os.path.lexists(path.with_suffix("")), "occupied")
        ok = self.one(w, "Button", button, ident="OKButton")
        self.modal_owner(w)
        check(self.destination(w, path.parent), "destination folder")
        self.press(ok)
        wait(lambda: all(not self.ax.same(w, other) for other in self.windows()), "panel closed")
        self.pending_panel = None
        if not opening:
            wait(path.exists, "generated " + path.name, 120)
            check(not path.is_symlink() and path.resolve() == path, "output location")


class Qualification(Host):
    @property
    def keep(self):
        return ui("현재 프로젝트를 계속 열어두기")

    def __init__(self, root, check_lane):
        self.root = root
        self.source = root / (root.name + ".mid")
        self.project = root / ("Score-" + root.name + ".logicx")
        self.policy = None
        self.bounce_defaults = {}
        self.owned = None
        self.document = None
        self.open_pending = False
        self.creating = False
        self.in_settings = False
        self.restores = 0
        self.pending_bounce = None
        self.pending_save = None
        self.pending_panel = None
        self.validated = {}
        self.check_lane = check_lane
        super().__init__()

    def settings(self, restore=False, verify=False):
        self.menu("settings")
        self.in_settings = True
        w = None
        try:
            w = self.dialog(title="설정")
            time.sleep(0.4)
            if not self.find(w, "PopUpButton", ident="_NS:844"):
                self.press(self.one(w, "RadioButton", "프로젝트 제반"))
            control = self.one(w, "PopUpButton", ident="_NS:844")
            actual = self.value(control, "Value")
            check(isinstance(actual, str) and actual, "project policy")
            if verify:
                check(actual == self.policy, "project policy not restored")
            elif restore:
                check(actual in (self.keep, self.policy), "project setting changed externally")
                if actual == self.keep:
                    self.popup(w, control, self.policy)
            else:
                self.policy = actual
                (self.root / "initial-policy.json").write_text(json.dumps(actual))
                self.popup(w, control, self.keep)
        finally:
            try:
                if w is not None:
                    self.close_window(w)
            finally:
                self.in_settings = False

    def tracks(self):
        w = self.owned
        check(w and self.fresh(w), "no generated project")
        view = self.front_view()
        check(view and view.subrole == "AXStandardWindow" and self.ax.same(w, view.element)
              and view.document == self.document and self.flag(w, "Main"), "project changed")
        check(not self.find(w, "Sheet", depth=1), "unexpected sheet")
        return w

    def saved(self, w):
        button = self.ax.copy(w, "AXCloseButton")[1]
        return button and self.value(button, "Edited") == 0

    def new_window(self):
        view = self.front_view()
        if view and self.fresh(view.element) and (
                self.value(view.element, "Identifier") == "newProjectDialog"
                or self.find(view.element, "Sheet", "새로운 트랙", depth=1)):
            return view

    def poll_new_window(self):
        # AX messaging timeouts arrive as kAXErrorCannotComplete. Python
        # TimeoutError includes the live deadline and must unwind immediately.
        self.polling_new = True
        try:
            return self.new_window()
        except PendingWindowRead:
            return None
        finally:
            self.polling_new = False

    def new_project(self):
        self.creating = True
        self.menu("new")
        view = wait(self.poll_new_window, "empty project", 25)
        w = view.element
        if self.value(w, "Identifier") == "newProjectDialog":
            check(any(self.value(t, "Value") == ui("비어 있는 프로젝트 생성")
                      for t in self.find(w, "StaticText", depth=3)), "template")
            self.current(w)
            self.press(self.one(w, "Button", "선택"))
            wait(lambda: all(not self.ax.same(w, other) for other in self.windows()), "chooser closed")
            view = wait(self.new_window, "new track creation", 20)
            w = view.element
        check(view.subrole == "AXStandardWindow" and self.untitled(w), "untitled project")
        check(not view.path or view.path not in self.existing_documents, "document already existed")
        self.owned, self.document = w, view.document
        self.creating = False
        sheet = self.one(w, "Sheet", "새로운 트랙", depth=1)
        def midi():
            return unique([g for g in self.find(sheet, "Group")
                           if (self.value(g, "Description") or "").startswith("MIDI,")], "MIDI")
        radio = self.one(midi(), "RadioButton", "소프트웨어 악기")
        chosen = lambda: self.value(midi(), "Description") == ui("MIDI, 소프트웨어 악기, 선택됨")
        # Each kind keeps its own radio button on; Logic opens the sheet with the kind chosen last.
        if not chosen():
            self.current(w)
            self.press(radio)
        wait(chosen, "software instrument")
        self.one(sheet, "PopUpButton", "기본 패치")
        self.one(sheet, "PopUpButton", "Stereo Output")
        # The one inner number of these windows that differs between the two (navigated censuses of 2026-12-12).
        count = self.one(sheet, "TextField", ident={"ko": "_NS:601", "en": "_NS:597"}[language])
        check(str(self.value(count, "Value")) == "1", "track count")
        self.current(w)
        self.press(self.one(sheet, "Button", "생성"))
        wait(lambda: not self.find(w, "Sheet", "새로운 트랙", depth=1), "instrument created")
        time.sleep(1.2)
        self.menu("import_midi", window=self.tracks())
        self.panel(self.source, "가져오기", opening=True)
        time.sleep(0.6)
        if self.front() and not self.ax.same(w, self.front()):
            alert = self.dialog(title="경고")
            check(any(self.value(t, "Value") == ui("템포 정보도 가져오겠습니까?")
                      for t in self.find(alert, "StaticText")), "tempo prompt")
            self.modal_owner(alert)
            self.press(self.one(alert, "Button", "템포 가져오기"))
        wait(lambda: self.front() and self.ax.same(w, self.front()), "imported", 20)
        time.sleep(1.8)
        self.lanes()
        self.menu("save_as", window=self.tracks())
        self.panel(self.project, "저장", package=True)
        self.bind_package(wait(self.package_view, "saved package", 30))
        wait(lambda: self.saved(self.owned), "saved state")
        self.export("saved")
        self.close_project(clean_only=True)

    def package_view(self):
        view = self.front_view()
        if (view and view.path == self.project and self.fresh(view.element)
                and self.flag(view.element, "Main")):
            return view

    def bind_package(self, view):
        check(view and view.path == self.project, "package not confirmed")
        check(not self.owned or self.ax.same(self.owned, view.element), "saved owner changed")
        self.owned, self.document = view.element, view.document
        self.open_pending = False

    def project_front(self):
        view = self.package_view()
        if (view and self.owned and self.ax.same(view.element, self.owned)
                and view.document == self.document):
            return view.element

    def open_project(self):
        check(self.owned is None and not self.open_pending and self.project.is_dir()
              and not self.project.is_symlink(), "private package")
        self.active()
        # A launch can succeed even if its process times out. Never dispatch
        # another launch until we have accounted for the first one.
        self.open_pending = True
        subprocess.run(["open", "-b", self.bundle, str(self.project)], check=True, timeout=15)
        self.bind_package(wait(self.package_view, "reopened", 40))
        time.sleep(1.5)
        self.lanes()

    def close_project(self, clean_only=False, *, recovering=False):
        w = self.tracks()
        # tracks() bound the front window to this run's own window and
        # document, before or after the private save.
        name = (unicodedata.normalize("NFC", document_path(self.document).stem)
                if self.document else None)
        check(name in (self.project.stem, None) or self.untitled(w), "only close the generated project")
        # Never carry changed defaults through the gap between projects.
        if self.bounce_defaults and not recovering:
            self.restore_output()
            w = self.tracks()
        if clean_only:
            check(self.saved(w), "unexpected edits")
        self.menu("close", window=w)

        document = self.document

        def absent(views):
            # Gone means no window is this run's window, package or document.
            # A pathless window counts only if it is not from the initial
            # inventory: a new one could still be this project or its prompt.
            return all(not self.ax.same(w, v.element) and v.path != self.project
                       and (document is None or v.document != document)
                       and (v.path or not self.fresh(v.element))
                       for v in views)

        def closed():
            self.active()
            views = self.inventory()
            if absent(views):
                return True
            front = views[0].element
            if self.fresh(front) and any(shows(self.value(front, key), "경고") for key in ("Title", "Description")):
                return front
        status = wait(closed, "project close", 20)
        if status is not True:
            check(not clean_only, "unexpected save prompt")
            texts = [self.value(t, "Value") or "" for t in self.find(status, "StaticText")]
            quoted = ("‘%s’" if language == "ko" else "“%s”") % (name or self.project.stem)
            check(any(quoted in v and ui("저장").casefold() in v.casefold() for v in texts),
                  "only discard the generated project")
            self.modal_owner(status)
            self.press(self.one(status, "Button", "저장하지 않음"))
            wait(lambda: absent(self.inventory()), "discarded", 20)
        wait(lambda: absent(self.inventory()), "generated package still open", 20)
        self.owned = None
        self.document = None

    def lanes(self):
        w = self.tracks()
        tracks = self.one(w, "Group", label("arrangeWindowTitleSuffix"), depth=1)
        headers = self.one(tracks, "Group", label("trackHeadersDescription"))
        contents = self.one(tracks, "Group", label("trackContentExplicit"))
        rows = self.find(headers, "LayoutItem", depth=1)
        by_name = {self.value(row, "Description"): row for row in rows}
        check(len(by_name) == len(rows), "header identity")
        parts = {}
        for area in self.find(contents, "LayoutArea", depth=1):
            for region in self.find(area, "LayoutItem", depth=1):
                name = self.value(region, "Description").split(",")[0]
                key = name[6:].lower()
                check(name in ("QA1750Lead", "QA1750Bass") and key not in parts, "generated regions")
                row = by_name[self.value(area, "Description")]
                check(self.value(self.one(row, "CheckBox", label("trackSoloButton")), "Value") == 0, "solo")
                parts[key] = (row, region)
        check(set(parts) == {"lead", "bass"}, "two parts")
        check(not self.ax.same(parts["lead"][0], parts["bass"][0]), "separate instruments")
        return parts

    def export(self, change):
        path = self.root / (change + ".mid")
        window = self.tracks()
        self.probe(change)
        self.menu("export_midi", window=window)
        self.panel(path, "저장")
        time.sleep(0.3)
        notes = self.validate_midi(path, change, exported=True)
        print(change, "note events", notes, self.validated[path.name], flush=True)

    def validate_midi(self, path, change, *, exported=False):
        data = snapshot(path)
        notes = verify_midi(data, change, exported=exported)
        self.validated[path.name] = sha256(data).hexdigest()
        return notes

    def mute(self, lane, muted):
        row, region = self.lanes()[lane]
        button = self.one(row, "CheckBox", label("trackMuteButton"))
        if self.flag(button) != muted:
            # Logic ignores AXPress on a track header's mute button.
            self.click(self.tracks(), button)

        observed = {}

        def confirmed():
            row, region = self.lanes()[lane]
            header = self.value(self.one(row, "CheckBox", label("trackMuteButton")), "Value")
            marked = ui(", 음소거") in self.value(region, "Description")
            observed.update(header=header, region=marked)
            return header == int(muted) and marked == muted

        try:
            wait(confirmed, "mute readback", 4)
        except TimeoutError as error:
            raise TimeoutError(f"mute readback {lane} expected={muted} {observed}") from error

    def select_all(self):
        w = self.tracks()
        toolbar = self.one(w, "Toolbar", depth=1)
        cycle = self.one(toolbar, "CheckBox", ident="controlBar/cycleButton")
        if self.flag(cycle):
            self.click(w, cycle)
        check(self.value(cycle, "Value") == 0, "cycle off")
        # Export can leave keyboard focus on a table in the same key window.
        # Select the two verified regions directly, as for an isolated edit.
        for _, region in self.lanes().values():
            if not self.flag(region, "Selected"):
                self.current(w)
                self.set(region, True, "Selected")
        check(all(self.flag(region, "Selected") for _, region in self.lanes().values()), "bounce selection")


    def configure(self, dialog, restore=False, verify=False):
        def control(role, code):
            return self.one(dialog, role, ident="_NS:" + code)

        table = self.one(dialog, "Table")
        outputs = {}
        for row in self.children(table, "Rows"):
            enabled = self.one(row, "CheckBox", ident="enable")
            outputs[self.value(enabled, "Description")] = self.value(enabled, "Value")
            if shows(self.value(enabled, "Description"), "비압축"):
                check(self.value(row, "Selected"), "PCM selection")
        check(outputs == {ui("비압축"): 1, "MP3": 0, "M4A": 0, ui("CD/DVD에 굽기"): 0}, f"only PCM {outputs}")
        for key, expected in {"911": 0, "731": 0, "739": 0, "277": 0, "30": 0, "44": 1}.items():
            check(self.value(control("CheckBox", key), "Value") == expected, "bounce option " + key)
        positions = []
        for group in self.find(dialog, "Group", depth=1):
            text = self.value(group, "Value")
            if isinstance(text, str) and len(text.split()) == 4:
                positions.append(text.split())
        check(positions == [["1", "1", "1", "1"], ["5", "1", "1", "1"]], f"bounce range {positions}")
        for key, expected in {"773": "WAVE", "812": "24비트", "837": "44.1kHz",
                              "894": "인터리브", "746": "없음"}.items():
            check(self.value(control("PopUpButton", key), "Value") == ui(expected),
                  f"PCM setting {key} {self.value(control('PopUpButton', key), 'Value')}")
        settings = {"295": ui("오프라인"), "710": ui("끔")}
        actual = {key: self.value(control("PopUpButton", key), "Value") for key in settings}
        if verify:
            check(actual == self.bounce_defaults, "bounce defaults not restored")
            return
        if not self.bounce_defaults:
            check(not restore and all(isinstance(v, str) and v for v in actual.values()), "bounce defaults")
            initial = self.root / "initial-output.json"
            if initial.exists():
                check(actual == json.loads(initial.read_text()), "bounce defaults changed between projects")
            else:
                initial.write_text(json.dumps(actual))
            self.bounce_defaults = actual
        desired = self.bounce_defaults if restore else settings
        for key, target in desired.items():
            check(actual[key] in (self.bounce_defaults[key], settings[key]), "external setting change")
            self.modal_owner(dialog)
            self.popup(dialog, control("PopUpButton", key), target, bound=True)
        for key, target in desired.items():
            check(self.value(control("PopUpButton", key), "Value") == target, "bounce readback")

    def bounce_dialog(self):
        self.select_all()
        self.menu("bounce", window=self.tracks())
        dialog = self.dialog("_NS:1217")
        self.pending_bounce = dialog
        time.sleep(0.3)
        self.modal_owner(dialog)
        return dialog

    def cancel_bounce(self, dialog):
        cancel = self.one(dialog, "Button", "취소")
        self.modal_owner(dialog)
        self.press(cancel)
        wait(self.project_front, "bounce dialog closed")
        self.pending_bounce = None

    def recover_bounce(self):
        if self.pending_bounce is None:
            return
        front = self.front()
        if self.ax.same(front, self.owned) and self.project_front():
            self.pending_bounce = None
            return
        check(self.ax.same(front, self.pending_bounce)
              and self.value(front, "Identifier") == "_NS:1217", "bounce dialog changed")
        self.cancel_bounce(front)

    def restore_output(self):
        # Logic persists these controls when it renders. Verify in a fresh
        # dialog, without writing either value during the independent check.
        self.restores += 1
        self.bounce(f"restore-{self.last_stage}-{self.restores}", restore=True)
        dialog = self.bounce_dialog()
        try:
            self.configure(dialog, verify=True)
        finally:
            self.cancel_bounce(dialog)
        self.bounce_defaults.clear()

    def bounce(self, label, restore=False):
        path = self.root / (label + ".wav")
        dialog = self.bounce_dialog()
        self.modal_owner(dialog)
        try:
            self.configure(dialog, restore)
        except BaseException:
            self.cancel_bounce(dialog)
            raise
        confirm = self.one(dialog, "Button", "확인")
        self.modal_owner(dialog)
        self.press(confirm)
        self.panel(path, "바운스")
        self.pending_bounce = None
        wait(lambda: path.stat().st_size >= 338688 * 6, "render", 120)
        time.sleep(0.45)
        wait(self.project_front, "return to generated project", 20)
        import soundfile
        time.sleep(0.35)
        data = snapshot(path)
        meta = soundfile.info(BytesIO(data))
        check(meta.channels == 2 and meta.samplerate == 44100 and meta.subtype == "PCM_24"
              and meta.frames == 338688 and meta.format in ("WAV", "WAVEX"), "render format and length")
        digest = sha256(data).hexdigest()
        if not restore:
            check(path.name not in self.validated, "duplicate render")
            self.validated[path.name] = digest
        print(label, meta.frames, digest, flush=True)

    def triplet(self, stage):
        self.last_stage = stage
        try:
            for output in ["mix", "lead", "bass"]:
                self.mute("lead", output == "bass" or stage == MUTE)
                self.mute("bass", output == "lead")
                self.bounce(f"{stage}-{output}")
        finally:
            if self.project_front():
                self.mute("lead", False)
                self.mute("bass", False)

    def select_lead(self):
        w = self.tracks()
        row, _ = self.lanes()["lead"]
        self.click(w, self.one(row, "RadioButton", "포커스 있음"))
        lead, region = self.lanes()["lead"]
        check(self.value(self.one(lead, "RadioButton", "포커스 있음"), "Value") == 1, "lead focus")
        for lane, (_, item) in self.lanes().items():
            selected = lane == "lead"
            if self.flag(item, "Selected") != selected:
                self.current(w)
                self.set(item, selected, "Selected")
        check(all(self.flag(r, "Selected") == (lane == "lead")
                  for lane, (_, r) in self.lanes().items()), "lead only")

    def replace_patch(self):
        self.select_lead()
        w = self.tracks()
        before = {name: self.value(row, "Description") for name, (row, _) in self.lanes().items()}
        if not self.find(w, "Group", "브라우저", depth=1):
            self.menu("browser", window=w)
            time.sleep(0.6)
        panel = self.one(w, "Group", "브라우저", depth=1)
        for title in ["선택 부분에 연결", "선택 부분에서 대치"]:
            check(self.value(self.one(panel, "CheckBox", title), "Value") == 1, title)
        patch = "Solid Soul Electric Bass"
        fields = [e for e in self.find(panel, "TextField") if self.value(e, "Subrole") == "AXSearchField"]
        search = unique(fields, "patch search")
        self.current(w)
        self.set(search, patch)
        self.press(search, "AXConfirm")
        time.sleep(1.2)
        matches = []
        for table in self.find(panel, "Table"):
            for row in self.children(table, "Rows"):
                if any(self.value(e, "Value") == patch for e in self.find(row, "StaticText", depth=2)):
                    matches.append(row)
        self.current(w)
        target = unique(matches, "factory patch")
        lanes = self.lanes()
        check(set(lanes) == {"lead", "bass"}, "unexpected lanes")
        for name, (row, region) in lanes.items():
            check(self.flag(self.one(row, "RadioButton", "포커스 있음")) == (name == "lead")
                  and self.flag(region, "Selected") == (name == "lead"), "lead focus or selection changed")
        self.current(w)
        self.set(target, True, "Selected")
        time.sleep(1.5)
        after = {name: self.value(row, "Description") for name, (row, _) in self.lanes().items()}
        check(patch in after["lead"] and patch not in before["lead"]
              and before["bass"] == after["bass"], "instrument change")
        self.current(w)
        self.press(self.one(panel, "Button", "모든 활성 필터 제거"))


    def note_controls(self, w):
        self.current(w)
        check(self.project == document_path(self.value(w, "Document")), "event list project")
        matches = []
        for table in self.find(w, "Table"):
            for row in self.children(table, "Rows"):
                cells = self.children(row)
                if len(cells) != 8:
                    continue
                fields = {i: self.children(cells[i]) for i in (2, 3, 5, 6)}
                if not all(len(fields[i]) == 1 for i in (2, 3, 5, 6)):
                    continue
                pos, kind, num, vel = (fields[i][0] for i in (2, 3, 5, 6))
                if self.value(kind, "Description") not in ("노트", "Note", "음표"):
                    continue
                location = self.value(pos, "Description").split()
                key = self.value(num, "Value")
                velocity = self.value(vel, "ValueDescription")
                matches.append((pos, num, vel, location, key, velocity))
        return unique(matches, "single lead note")

    def step(self, w, element, target):
        # These Event List sliders move one unit towards AXValue. AXIncrement
        # moved the key by ten semitones. Verify each unit before the next.
        ptr = ctypes.c_void_p
        make = self.ax.cf.CFNumberCreate
        make.argtypes = [ptr, ctypes.c_long, ptr]
        make.restype = ptr
        number = ctypes.c_double(target)
        value = make(None, 13, ctypes.byref(number))
        attr = cfbridge.cfstring("AXValue")
        try:
            self.current(w)
            check(self.setter(element, attr, value) == 0, "event adjustment")
        finally:
            self.ax.cf.CFRelease(value)
            self.ax.cf.CFRelease(attr)
        time.sleep(0.038)

    def adjust(self, w, change):
        total = {"pitch": 1, "timing": 60, "velocity": 20}[change]
        for i in range(total):
            pos, key, vel, location, number, velocity = self.note_controls(w)
            offset = i if change == TIMING else 0
            check(location == ["2", "1", "3", str(1 + offset)] and number == 69
                  and str(velocity) == str(96 - (i if change == VELOCITY else 0)), "lead event")
            if change == PITCH:
                self.step(w, key, 70)
            elif change == VELOCITY:
                self.step(w, vel, 0)
            else:
                sliders = self.find(pos, "Slider", depth=1)
                check(len(sliders) == 4, "tick control")
                self.step(w, sliders[-1], 61)

    def edit(self, change):
        self.select_lead()
        self.menu("events", window=self.tracks())
        w = self.dialog(title=self.project.stem + " - QA1750Lead - " + ui("이벤트 목록"))
        time.sleep(0.65)
        try:
            self.adjust(w, change)
            _, _, _, new_position, new_key, new_velocity = self.note_controls(w)
            check(new_position == ["2", "1", "3", "61" if change == TIMING else "1"]
                  and new_key == (70 if change == PITCH else 69)
                  and str(new_velocity) == ("76" if change == VELOCITY else "96"), "edited event")
        finally:
            self.close_window(w)

    def run(self):
        generate(self.source)
        self.validate_midi(self.source, FIRST)
        incomplete = {"residual": ["interrupted"], "failures": {}}
        (self.root / "cleanup.json").write_text(json.dumps(incomplete))

        def expired(number, frame):
            raise TimeoutError("qualification deadline")

        term = signal.signal(signal.SIGTERM, expired)
        alarm = signal.signal(signal.SIGALRM, expired)
        try:
            signal.alarm(900)
            self.settings()
            self.new_project()
            self.open_project()
            self.export(FIRST)
            check(self.validated["first.mid"] == self.validated["saved.mid"],
                  "MIDI export changed after reopening")
            self.triplet(FIRST)
            self.triplet(REPEAT)
            for change in EDITS:
                self.close_project()
                self.open_project()
                if change == INSTRUMENT:
                    self.replace_patch()
                elif change != MUTE:
                    self.edit(change)
                self.export(change)
                self.triplet(change)
        finally:
            signal.alarm(0)
            signal.signal(signal.SIGTERM, signal.SIG_IGN)
            try:
                self.cleanup()
            finally:
                signal.signal(signal.SIGTERM, term)
                signal.signal(signal.SIGALRM, alarm)

    def recover_private_save(self):
        """Resume only a verified first-save folder entry interrupted before Return."""
        panel, owner, field = self.pending_save
        # modal_owner already admits only the unchanged fixture behind the project.
        self.modal_owner(panel)
        check(self.ax.same(owner, self.owned)
              and self.untitled(owner) and self.value(panel, "Identifier") == "save-panel"
              and self.ax.same(field, self.one(panel, "TextField", ident="PathTextField"))
              and self.value(field, "Value").rstrip("/") == str(self.root)
              and self.root.resolve() == self.root and not os.path.lexists(self.project),
              "private save changed")
        self.confirm_path(panel, field, str(self.root))
        wait(lambda: not self.find(panel, "TextField", ident="PathTextField"), "folder entry closed")
        wait(lambda: self.destination(panel, self.root), "private destination")
        self.modal_owner(panel)
        self.panel(self.project, "저장", package=True)
        self.bind_package(wait(self.package_view, "private package", 30))
        wait(lambda: self.saved(self.owned), "saved state")
        self.pending_save = None

    def recover_panel(self):
        """Cancel this run's own file panel so its project can close."""
        w = self.pending_panel
        self.modal_owner(w)
        check(self.value(w, "Identifier") in ("open-panel", "save-panel"), "file panel changed")
        if self.find(w, "Sheet", ident="GoToWindow", depth=2):
            self.modal_owner(w)
            self.hid_key(53)
            wait(lambda: not self.find(w, "Sheet", ident="GoToWindow", depth=2), "Go to Folder dismissed")
        cancel = self.one(w, "Button", ident="CancelButton")
        self.modal_owner(w)
        self.press(cancel)
        wait(lambda: all(not self.ax.same(w, other) for other in self.windows()), "file panel cancelled")
        self.pending_panel = None

    def cleanup(self):
        # A competing test may have appeared during a panel operation. The
        # capture stays failed. Wait only for cleanup, using the original claim
        # and all the same checks, without replaying the interrupted command.
        def safe_to_restore():
            try:
                self.check_lane()
            except LaneUnavailable:
                return False
            return True

        if (self.pending_save or self.pending_panel or self.pending_bounce or self.owned
                or self.policy or self.open_pending):
            wait(safe_to_restore, "exclusive access for cleanup", 30)
        residual = []
        failures = {}

        def attempt(name, operation):
            try:
                operation()
            except Exception as error:
                failures[name] = type(error).__name__
                residual.append(name)

        def recover_pending():
            self.bind_package(self.package_view())

        def restore_output():
            # Recovery may reopen only this run's saved package.
            if self.owned is None:
                check(not self.open_pending, "pending reopen")
                self.open_project()
            check(self.project_front(), "generated project unavailable")
            self.restore_output()

        def restore_policy():
            self.settings(restore=True)
            self.settings(verify=True)

        if self.pending_save is not None:
            attempt("private_save", self.recover_private_save)
        elif self.pending_panel is not None:
            attempt("file_panel", self.recover_panel)
        if self.pending_bounce is not None:
            attempt("bounce_dialog", self.recover_bounce)
        if self.open_pending:
            attempt("generated_project", recover_pending)
        if self.bounce_defaults:
            attempt("bounce_defaults", restore_output)
            if self.pending_bounce is not None and "bounce_dialog" not in residual:
                attempt("bounce_dialog", self.recover_bounce)
        if self.creating or self.open_pending or self.pending_save is not None:
            if "generated_project" not in residual:
                residual.append("generated_project")
        elif self.owned is not None:
            # A failed restore remains a blocking residual. Still release the
            # verified fixture when it is safe to close its Tracks window.
            if self.bounce_defaults:
                attempt("generated_project", lambda: self.close_project(recovering=True))
            else:
                attempt("generated_project", self.close_project)
        if self.policy:
            if self.pending_save is not None:
                residual.append("project_policy")
            else:
                attempt("project_policy", restore_policy)
        state = {"residual": residual, "failures": failures}
        report = json.dumps(state, sort_keys=True)
        print("cleanup", report, file=sys.stderr, flush=True)
        pending = self.root / "cleanup-pending.json"
        pending.write_text(report)
        pending.replace(self.root / "cleanup.json")
        check(not residual, "unverified cleanup: " + ", ".join(residual))


def seal(root, validated):
    # Only a completed run with the AX session closed and lock released qualifies.
    cleanup_data = snapshot(root / "cleanup.json")
    cleanup = json.loads(cleanup_data)
    check(cleanup == {"residual": [], "failures": {}}, "unverified cleanup")
    files = ["cleanup.json", "initial-output.json", "initial-policy.json",
             "saved.mid", root.name + ".mid"]
    for stage in STAGES:
        if stage != REPEAT:
            files.append(stage + ".mid")
        files.extend(f"{stage}-{part}.wav" for part in ("mix", "lead", "bass"))
    hashes = {}
    known = {}
    for name in files:
        known[name] = identity((root / name).lstat())
        data = snapshot(root / name)
        hashes[name] = sha256(data).hexdigest()
        if name.endswith((".mid", ".wav")):
            check(validated.get(name) == hashes[name], "changed validated media " + name)
        if name == "cleanup.json":
            check(data == cleanup_data, "changed cleanup")
    temporary = root / "pending.json"
    payload = json.dumps(hashes, sort_keys=True).encode()
    with temporary.open("xb") as output:
        output.write(payload)
    # A later read must not mask a replacement of an earlier capture.
    for name, previous in known.items():
        check(identity((root / name).lstat()) == previous, "changed during publication " + name)
    os.link(temporary, root / "complete.json")
    temporary.unlink()
    return sha256(payload).hexdigest()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--output-root", type=Path, required=True)
    parser.add_argument("--release-test", action="store_true")
    args = parser.parse_args()
    root = Path(tempfile.mkdtemp(dir=args.output_root.resolve(strict=True), prefix="ScoreQA-"))
    record = {}
    options = {}
    if args.release_test:
        check(os.environ.get("LOGIC_PRO_MCP_RUN_LIVE_QA") == "1", "live lane required")
        options["parent_test_filter"] = (
            r"^(?:LogicProMCPTests\.ScoreReopenTests/(?:compareReopenedRenders\(\)))(?:/|$)")
    with exclusive.claim("score measurement", 15, record, **options) as acquired:
        check(acquired, record.get("refused"))

        def check_lane():
            if not exclusive.still_exclusive(record, **options):
                raise LaneUnavailable("live lane changed")

        fixture = Qualification(root, check_lane)
        try:
            fixture.run()
        finally:
            fixture.ax.close()
    if record.get("borrowed"):
        check(record.get("retained"), "pipeline lock changed")
    else:
        check(record.get("release", {}).get("released"), "live lock release unverified")
    digest = seal(root, fixture.validated)
    print("LOGIC_SCORE_E2E_SHA256=" + digest, flush=True)
    print("LOGIC_SCORE_E2E_DIR=" + str(root), flush=True)


if __name__ == "__main__":
    main()
