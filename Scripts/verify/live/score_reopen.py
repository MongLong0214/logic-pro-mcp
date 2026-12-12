"""Korean Logic Pro live qualification for ScoreMeasurement. Run under the live lock."""
import argparse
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
from urllib.parse import unquote, urlsplit

from AppKit import NSRunningApplication, NSApplicationActivateIgnoringOtherApps
import Quartz

from . import cfbridge, exclusive
from .score_fixture import (
    EDITS, FIRST, INSTRUMENT, MUTE, PITCH, REPEAT, STAGES, TIMING, VELOCITY, generate, verify_midi
)


def check(ok, label):
    if not ok:
        raise RuntimeError(label)


def wait(fn, label, timeout=10):
    until = time.monotonic() + timeout
    while True:
        result = fn()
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


class Host:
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
        self.existing = self.windows()
        self.existing_documents = {self.value(w, "Document") for w in self.existing}
        check(all(self.value(w, "Identifier") != "newProjectDialog" for w in self.existing), "existing chooser")
        check(all(self.value(w, "Modal") == 0 and not self.find(w, "Sheet", depth=1)
                  and self.value(w, "Identifier") not in ("open-panel", "save-panel", "_NS:1217")
                  and self.value(w, "Title") != "설정" for w in self.existing), "existing dialog")
        self.check_lane()
        self.host.activateWithOptions_(NSApplicationActivateIgnoringOtherApps)
        wait(lambda: self.value(self.ax.app, "Frontmost"), "frontmost Logic")

    def active(self):
        self.check_lane()
        check(self.value(self.ax.app, "Frontmost") and not self.host.isTerminated(), "focus or process changed")

    def value(self, e, key):
        item = self.ax.value(e, "AX" + key)
        check(item["status"] in (0, *cfbridge.AX_ANSWERS), f"read {key} {item['status']}")
        return clean(item["value"])

    def children(self, e, name="Children"):
        item = self.ax.elements(e, "AX" + name)
        check(item["status"] in (0, *cfbridge.AX_ANSWERS), f"list {name} {item['status']}")
        return item["elements"] or []

    def windows(self):
        # The only proof of absence is a successfully read array. A value
        # missing during a transition cannot serve as an empty inventory.
        for attempt in range(4):
            answer = self.ax.elements(self.ax.app, "AXWindows")
            windows = answer.get("elements")
            if answer.get("status") == 0 and isinstance(windows, list) and all(windows):
                roles = [self.value(w, "Role") for w in windows]
                if all(isinstance(role, str) and role for role in roles):
                    return [w for w, role in zip(windows, roles) if role != "AXHelpTag"]
            if attempt < 3:
                time.sleep(.15)
        raise RuntimeError("unreadable AXWindows inventory")

    def flag(self, element, key="Value"):
        value = self.value(element, key)
        check(type(value) in (int, float, bool) and value in (0, 1), "unreadable control " + key)
        return bool(value)

    def modal_owner(self, dialog):
        """Bind a modal and the main document behind it to the generated window."""
        self.active()
        windows = self.windows()
        check(self.owned and windows and self.ax.same(windows[0], dialog)
              and self.fresh(dialog) and self.fresh(self.owned)
              and not self.ax.same(dialog, self.owned)
              and sum(self.ax.same(w, self.owned) for w in windows[1:]) == 1
              and self.value(self.owned, "Document") == self.document, "modal owner changed")
        if self.flag(self.owned, "Main"):
            check(all(not self.flag(w, "Main") for w in windows[1:] if not self.ax.same(w, self.owned)),
                  "competing modal owner")
        else:
            # A native file panel temporarily clears AXMain on the project.
            # Only the same document alone behind that panel is unambiguous.
            check(self.document and len(windows) == 2 and self.flag(dialog, "Modal")
                  and self.value(dialog, "Identifier") in ("open-panel", "save-panel"),
                  "ambiguous panel owner")
        if not self.document:
            check(re.fullmatch(r"무제(?: \d+)? - 트랙", self.value(self.owned, "Title") or ""),
                  "untitled owner changed")

    def front(self):
        self.active()
        w = self.windows()
        return w[0] if w else None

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
                and (name is None or name in (self.value(e, "Title"), self.value(e, "Description")))]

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
        pid = self.host.processIdentifier()
        for event in events:
            Quartz.CGEventPostToPid(pid, event)
        time.sleep(0.35)

    def menu(self, *path, window=None):
        self.active()
        root = self.ax.copy(self.ax.app, "AXMenuBar")[1]
        check(root, "application menu")
        for index, title in enumerate(path):
            if index:
                root = self.one(root, "Menu", depth=1)
            root = self.one(root, "MenuItem" if index else "MenuBarItem", title, depth=1)
        if window:
            self.current(window)
        check(self.value(root, "Enabled"), "disabled menu " + path[-1])
        self.press(root)

    def popup(self, w, popup, value, *, bound=False):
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
                    not title or title in (self.value(w, "Title"), self.value(w, "Description"))):
                return w
        return wait(found, "new dialog " + str(ident or title), timeout)

    def close_window(self, w):
        self.current(w)
        close = self.ax.copy(w, "AXCloseButton")[1]
        check(close and self.fresh(w), "own close control")
        self.press(close)
        wait(lambda: all(not self.ax.same(w, other) for other in self.windows()), "window closed")

    def key_in_panel(self, w, code):
        self.modal_owner(w)
        check(self.value(w, "Identifier") in ("open-panel", "save-panel"), "panel focus")
        script = ('tell application "System Events" to tell process "Logic Pro"\n'
                  f' if unix id is not {self.host.processIdentifier()} then error "process changed"\n'
                  ' if not frontmost then error "focus lost"\n'
                  ' if (value of attribute "AXIdentifier" of window 1) is not in '
                  '{"open-panel","save-panel"} then error "panel lost"\n'
                  f' key code {code}\nend tell')
        subprocess.run(["osascript", "-e", script], check=True, timeout=6)

    def panel(self, path, button, opening=False, package=False):
        ident = "open-panel" if opening else "save-panel"
        w = self.dialog(ident)
        self.modal_owner(w)
        time.sleep(0.35)
        where = self.one(w, "PopUpButton", ident="where popup")
        if opening or self.value(where, "Value") != path.parent.name:
            self.key_in_panel(w, "5 using {command down, shift down}")
            field = wait(lambda: self.find(w, "TextField", ident="PathTextField"), "Go to Folder")[0]
            dest = str(path if opening else path.parent)
            self.modal_owner(w)
            self.set(field, dest)
            time.sleep(0.55)
            for _ in range(2):
                check(self.value(field, "Value").rstrip("/") == dest, "path autocomplete")
                time.sleep(0.15)
            self.key_in_panel(w, "36")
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
            where = self.one(w, "PopUpButton", ident="where popup")
            check(self.value(where, "Value") == path.parent.name, "destination folder")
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
        self.press(ok)
        wait(lambda: all(not self.ax.same(w, other) for other in self.windows()), "panel closed")
        if not opening:
            wait(path.exists, "generated " + path.name, 120)
            check(not path.is_symlink() and path.resolve() == path, "output location")


class Qualification(Host):
    keep = "현재 프로젝트를 계속 열어두기"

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
        self.restores = 0
        self.validated = {}
        self.check_lane = check_lane
        super().__init__()

    def settings(self, restore=False, verify=False):
        self.menu("Logic Pro", "설정", "일반…")
        w = self.dialog(title="설정")
        try:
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
            self.close_window(w)

    def tracks(self):
        w = self.owned
        check(w and self.fresh(w), "no generated project")
        self.current(w)
        check(self.value(w, "Main") and self.value(w, "Document") == self.document, "project changed")
        check(not self.find(w, "Sheet", depth=1), "unexpected sheet")
        return w

    def saved(self, w):
        button = self.ax.copy(w, "AXCloseButton")[1]
        return button and self.value(button, "Edited") == 0

    def new_project(self):
        self.creating = True
        self.menu("파일", "신규")
        def new():
            w = self.front()
            if self.fresh(w) and (self.value(w, "Identifier") == "newProjectDialog"
                                  or self.find(w, "Sheet", "새로운 트랙", depth=1)):
                return w
        w = wait(new, "empty project", 25)
        if self.value(w, "Identifier") == "newProjectDialog":
            check(any(self.value(t, "Value") == "비어 있는 프로젝트 생성"
                      for t in self.find(w, "StaticText", depth=3)), "template")
            self.current(w)
            self.press(self.one(w, "Button", "선택"))
            wait(lambda: all(not self.ax.same(w, other) for other in self.windows()), "chooser closed")
            w = wait(new, "new track creation", 20)
        check(re.fullmatch(r"무제(?: \d+)? - 트랙", self.value(w, "Title")), "untitled project")
        self.owned = w
        self.creating = False
        self.document = self.value(w, "Document")
        check(not self.document or self.document not in self.existing_documents, "document already existed")
        sheet = self.one(w, "Sheet", "새로운 트랙", depth=1)
        def midi():
            return unique([g for g in self.find(sheet, "Group")
                           if (self.value(g, "Description") or "").startswith("MIDI,")], "MIDI")
        radio = self.one(midi(), "RadioButton", "소프트웨어 악기")
        if not self.flag(radio):
            self.current(w)
            self.press(radio)
        wait(lambda: self.value(midi(), "Description") == "MIDI, 소프트웨어 악기, 선택됨", "software instrument")
        self.one(sheet, "PopUpButton", "기본 패치")
        self.one(sheet, "PopUpButton", "Stereo Output")
        check(str(self.value(self.one(sheet, "TextField", ident="_NS:601"), "Value")) == "1", "track count")
        self.current(w)
        self.press(self.one(sheet, "Button", "생성"))
        wait(lambda: not self.find(w, "Sheet", "새로운 트랙", depth=1), "instrument created")
        time.sleep(1.2)
        self.menu("파일", "가져오기", "MIDI 파일…", window=self.tracks())
        self.panel(self.source, "가져오기", opening=True)
        time.sleep(0.6)
        if self.front() and not self.ax.same(w, self.front()):
            alert = self.dialog(title="경고")
            check(any(self.value(t, "Value") == "템포 정보도 가져오겠습니까?"
                      for t in self.find(alert, "StaticText")), "tempo prompt")
            self.modal_owner(alert)
            self.press(self.one(alert, "Button", "템포 가져오기"))
        wait(lambda: self.front() and self.ax.same(w, self.front()), "imported", 20)
        time.sleep(1.8)
        self.lanes()
        self.menu("파일", "별도 저장…", window=self.tracks())
        self.panel(self.project, "저장", package=True)
        saved = wait(self.project_front, "saved package", 30)
        check(self.ax.same(w, saved), "saved owner changed")
        self.owned = saved
        self.document = self.value(self.owned, "Document")
        wait(lambda: self.saved(self.owned), "saved state")
        self.export("saved")
        self.close_project(clean_only=True)

    def shows_package(self, window):
        path = unquote(urlsplit(self.value(window, "Document") or "").path)
        return bool(path and Path(path).resolve() == self.project)

    def project_front(self):
        w = self.front()
        if self.fresh(w) and self.value(w, "Main") and self.shows_package(w):
            return w

    def open_project(self):
        check(self.owned is None and not self.open_pending and self.project.is_dir()
              and not self.project.is_symlink(), "private package")
        self.active()
        # A launch can succeed even if its process times out. Never dispatch
        # another launch until we have accounted for the first one.
        self.open_pending = True
        subprocess.run(["open", "-b", self.bundle, str(self.project)], check=True, timeout=15)
        self.owned = wait(self.project_front, "reopened", 40)
        self.document = self.value(self.owned, "Document")
        self.open_pending = False
        time.sleep(1.5)
        self.lanes()

    def close_project(self, clean_only=False):
        w = self.tracks()
        front = self.project_front()
        check(front and self.ax.same(w, front), "only close the generated project")
        # Never carry changed defaults through the gap between projects.
        if self.bounce_defaults:
            self.restore_output()
            w = self.tracks()
        if clean_only:
            check(self.saved(w), "unexpected edits")
        self.menu("파일", "프로젝트 닫기", window=w)
        def closed():
            if all(not self.ax.same(w, other) for other in self.windows()):
                return True
            front = self.front()
            if self.fresh(front) and "경고" in (self.value(front, "Title"), self.value(front, "Description")):
                return front
        status = wait(closed, "project close", 20)
        if status is not True:
            check(not clean_only, "unexpected save prompt")
            texts = [self.value(t, "Value") or "" for t in self.find(status, "StaticText")]
            check(any("‘" + self.project.stem + "’" in v and "저장" in v for v in texts),
                  "only discard the generated project")
            self.modal_owner(status)
            self.press(self.one(status, "Button", "저장하지 않음"))
            wait(lambda: all(not self.ax.same(w, other) for other in self.windows()), "discarded", 20)
        wait(lambda: not any(self.shows_package(other) for other in self.windows()),
             "generated package still open", 20)
        self.owned = None
        self.document = None

    def lanes(self):
        w = self.tracks()
        tracks = self.one(w, "Group", "트랙", depth=1)
        headers = self.one(tracks, "Group", "트랙 헤더")
        contents = self.one(tracks, "Group", "트랙 콘텐츠")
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
                check(self.value(self.one(row, "CheckBox", "솔로"), "Value") == 0, "solo")
                parts[key] = (row, region)
        check(set(parts) == {"lead", "bass"}, "two parts")
        check(not self.ax.same(parts["lead"][0], parts["bass"][0]), "separate instruments")
        return parts

    def export(self, change):
        path = self.root / (change + ".mid")
        self.menu("파일", "내보내기", "모든 MIDI 트랙을 MIDI 파일로…", window=self.tracks())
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
        button = self.one(row, "CheckBox", "음소거")
        if self.flag(button) != muted:
            self.click(self.tracks(), button)
        row, region = self.lanes()[lane]
        check(self.value(self.one(row, "CheckBox", "음소거"), "Value") == int(muted)
              and ("음소거" in self.value(region, "Description")) == muted, "mute readback")

    def select_all(self):
        w = self.tracks()
        row, _ = self.lanes()["lead"]
        self.click(w, self.one(row, "RadioButton", "포커스 있음"))
        toolbar = self.one(w, "Toolbar", depth=1)
        cycle = self.one(toolbar, "CheckBox", ident="controlBar/cycleButton")
        if self.flag(cycle):
            self.click(w, cycle)
        check(self.value(cycle, "Value") == 0, "cycle off")
        self.menu("편집", "선택", "모두", window=self.tracks())
        check(all(self.value(region, "Selected") for _, region in self.lanes().values()), "bounce selection")


    def configure(self, dialog, restore=False, verify=False):
        def control(role, code):
            return self.one(dialog, role, ident="_NS:" + code)

        table = self.one(dialog, "Table")
        outputs = {}
        for row in self.children(table, "Rows"):
            enabled = self.one(row, "CheckBox", ident="enable")
            outputs[self.value(enabled, "Description")] = self.value(enabled, "Value")
            if self.value(enabled, "Description") == "비압축":
                check(self.value(row, "Selected"), "PCM selection")
        check(outputs == {"비압축": 1, "MP3": 0, "M4A": 0, "CD/DVD에 굽기": 0}, "only PCM")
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
            check(self.value(control("PopUpButton", key), "Value") == expected, "PCM setting " + key)
        settings = {"295": "오프라인", "710": "끔"}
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
        self.menu("파일", "바운스", "프로젝트 또는 섹션…", window=self.tracks())
        dialog = self.dialog("_NS:1217")
        time.sleep(0.3)
        self.modal_owner(dialog)
        return dialog

    def cancel_bounce(self, dialog):
        cancel = self.one(dialog, "Button", "취소")
        self.modal_owner(dialog)
        self.press(cancel)
        wait(self.project_front, "bounce dialog closed")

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
            self.menu("보기", "브라우저", window=w)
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
        self.set(unique(matches, "factory patch"), True, "Selected")
        time.sleep(1.5)
        after = {name: self.value(row, "Description") for name, (row, _) in self.lanes().items()}
        check(patch in after["lead"] and patch not in before["lead"]
              and before["bass"] == after["bass"], "instrument change")
        self.current(w)
        self.press(self.one(panel, "Button", "모든 활성 필터 제거"))


    def note_controls(self, w):
        self.current(w)
        check(self.project == Path(unquote(urlsplit(self.value(w, "Document") or "").path)).resolve(),
              "event list project")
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
        self.menu("윈도우", "이벤트 목록 열기", window=self.tracks())
        w = self.dialog(title=self.project.stem + " - QA1750Lead - 이벤트 목록")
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

    def cleanup(self):
        residual = []
        failures = {}

        def attempt(name, operation):
            try:
                operation()
            except Exception as error:
                failures[name] = type(error).__name__
                residual.append(name)

        def recover_pending():
            front = self.project_front()
            check(front, "reopen not confirmed")
            self.document = self.value(front, "Document")
            self.owned = front
            self.open_pending = False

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

        if self.open_pending:
            attempt("generated_project", recover_pending)
        if self.bounce_defaults:
            attempt("bounce_defaults", restore_output)
        if self.creating or self.open_pending or self.bounce_defaults and self.owned is not None:
            if "generated_project" not in residual:
                residual.append("generated_project")
        elif self.owned is not None:
            attempt("generated_project", self.close_project)
        if self.policy:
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
            check(exclusive.still_exclusive(record, **options), "live lane changed")

        fixture = Qualification(root, check_lane)
        try:
            fixture.run()
        finally:
            fixture.ax.close()
    check(record.get("release", {}).get("released"), "live lock release unverified")
    digest = seal(root, fixture.validated)
    print("LOGIC_SCORE_E2E_SHA256=" + digest, flush=True)
    print("LOGIC_SCORE_E2E_DIR=" + str(root), flush=True)


if __name__ == "__main__":
    main()
