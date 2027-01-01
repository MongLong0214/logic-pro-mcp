"""Guarded host operations. Import only in the foreground macOS worker, under both locks."""

import ctypes
import json
import os
from pathlib import Path
import re
import subprocess
import time
import unicodedata
from urllib.parse import unquote, urlsplit

from Scripts.verify.live import cfbridge as axb
from .storage import digest as sha, data
from Scripts import ui_flows

base = None
owner = None


class Q:
    """Load PyObjC only at the mouse event boundary. Live calls require real Quartz."""

    @staticmethod
    def CGEventCreateMouseEvent(kind, pos):
        import Quartz

        return Quartz.CGEventCreateMouseEvent(None, getattr(Quartz, kind), pos, Quartz.kCGMouseButtonLeft)

    @staticmethod
    def CGEventSetIntegerValueField(event, count):
        import Quartz

        Quartz.CGEventSetIntegerValueField(event, Quartz.kCGMouseEventClickState, count)

    @staticmethod
    def CGEventPost(event):
        import Quartz

        Quartz.CGEventPost(Quartz.kCGHIDEventTap, event)


def check_lock():
    if owner is None:
        raise RuntimeError("missing live lease")
    owner()


def checked(pid, ax, workspace, record):
    app = workspace()
    if not app or not ax or app.processIdentifier() != pid:
        record(dict(foreground=False))
        raise RuntimeError("Logic lost focus")


_JOURNAL = []  # the session whose journal note() writes to (set by Session.log)


def note(*args):
    # Only the local session log contains project and instrument details.
    if _JOURNAL:
        _JOURNAL[0].log("note", [str(a) for a in args])


def depth_labels(locale):
    return {"8비트": ui_flows.label("8비트", "8-bit", locale),
            "16비트": ui_flows.label("16비트", "16-bit", locale),
            "24비트": ui_flows.label("24비트", "24-bit", locale),
            "32비트 부동소수": ui_flows.label("32비트 부동소수", "32-bit float", locale)}


def untitled_tracks(session, window):
    return re.fullmatch(ui_flows.label('무제(?: \\d+)? - 트랙', 'Untitled(?: \\d+)? - Tracks', session.locale), session.v(window, "Title") or "")


def ensure(cond, why):
    if not cond:
        raise RuntimeError(why)


def one(values, label="target"):
    ensure(len(values) == 1, f"{label} observed {len(values)}")
    return values[0]


def wait(fn, label="wait", duration=15, period=0.15):
    deadline = time.monotonic() + duration
    while True:
        y = fn()
        if y:
            return y
        if time.monotonic() > deadline:
            raise TimeoutError(label)
        time.sleep(period)


def seconds(raw):
    values = re.findall(rb'^\s*"HIDIdleTime"\s*=\s*(.*?)\s*$', raw, re.MULTILINE)
    if len(values) != 1 or not re.fullmatch(rb"[0-9]{1,20}", values[0]):
        raise ValueError("cannot identify system input idle time")
    return int(values[0]) // 1_000_000_000


def idle():
    raw = subprocess.check_output(["/usr/sbin/ioreg", "-c", "IOHIDSystem", "-r", "-d1"], timeout=6)
    return seconds(raw)


NAMES = {
    "securityagent",
    "usernotificationcenter",
    "notificationcenterui",
    "loginwindow",
    "authorizationhost",
    "coreauthui",
    "securityagenthelper",
    "usernotificationcenterservice",
    "screenlock",
    "screensaverengine",
}


def allowed(app):
    if app is None:
        return False
    raw = app.bundleIdentifier()
    url = app.executableURL()
    if not raw or not url:
        return False
    name = url.lastPathComponent()
    if not name:
        return False

    def collapse(v):
        return str(v).lower().replace(" ", "").replace("-", "")

    return all(collapse(n) not in NAMES for n in [name, str(raw).split(".")[-1], app.localizedName() or ""])


def available():
    from AppKit import NSWorkspace, NSRunningApplication
    import Quartz as Q

    owners = {
        a.processIdentifier()
        for a in NSRunningApplication.runningApplicationsWithBundleIdentifier_(
            "com.apple.UserNotificationCenter"
        )
    }
    if owners:
        windows = Q.CGWindowListCopyWindowInfo(
            Q.kCGWindowListOptionOnScreenOnly | Q.kCGWindowListExcludeDesktopElements, 0
        )
        if windows is None or any(w.get(Q.kCGWindowOwnerPID) in owners for w in windows):
            return False
    return allowed(NSWorkspace.sharedWorkspace().frontmostApplication())


def keyboard_id():
    """Read the live input source. A configured layout need not be the active one."""
    carbon = ctypes.CDLL("/System/Library/Frameworks/Carbon.framework/Carbon")
    cf = ctypes.CDLL("/System/Library/Frameworks/CoreFoundation.framework/CoreFoundation")
    ptr = ctypes.c_void_p
    carbon.TISCopyCurrentKeyboardInputSource.restype = ptr
    carbon.TISGetInputSourceProperty.argtypes = [ptr, ptr]
    carbon.TISGetInputSourceProperty.restype = ptr
    cf.CFStringGetCString.argtypes = [ptr, ctypes.c_char_p, ctypes.c_long, ctypes.c_uint32]
    cf.CFStringGetCString.restype = ctypes.c_bool
    cf.CFRelease.argtypes = [ptr]
    cf.CFRelease.restype = None
    source = carbon.TISCopyCurrentKeyboardInputSource()
    ensure(source, "missing input source")
    try:
        key = ptr.in_dll(carbon, "kTISPropertyInputSourceID")
        value = carbon.TISGetInputSourceProperty(source, key)
        buf = ctypes.create_string_buffer(512)
        ensure(value and cf.CFStringGetCString(value, buf, len(buf), 0x08000100), "unreadable input source")
        return buf.value.decode("utf-8")
    finally:
        cf.CFRelease(source)


def automate(script):
    from .storage import Refuse
    try:
        subprocess.run(["/usr/bin/osascript", "-e", script], check=True, timeout=8,
                       stdin=subprocess.DEVNULL, capture_output=True)
    except subprocess.TimeoutExpired as exc:
        raise Refuse("system_events_unavailable") from exc
    except subprocess.CalledProcessError as exc:
        message = (exc.stderr or b"").lower()
        if re.search(rb"(?<!\d)-1743(?!\d)|\bnot authorized\b", message):
            raise Refuse("system_events_unavailable") from exc
        for reason in ("panel lost", "process lost", "focus lost"):
            if reason.encode() in message:
                raise Refuse(reason) from exc
        raise


def preflight(pid):
    ensure(keyboard_id() == "com.apple.keylayout.ABC", "ABC input source required")
    automate('tell application "System Events" to tell process "Logic Pro"\n'
             f'if unix id is not {int(pid)} then error "process lost"\nend tell')


def clear_host(ax):
    for _ in range(2):
        obs = ax.elements(ax.app, "AXWindows")
        if type(obs) is not dict or type(obs.get("status")) is not int or obs["status"] != 0:
            raise RuntimeError("incomplete host window inventory")
        views = obs.get("elements")
        if type(views) is not list:
            raise RuntimeError("missing host window inventory")
        # A help tag is a transient tooltip, not a window; read() allows it too. Any other window refuses.
        for item in views:
            answer = ax.value(item, "AXRole")
            if type(answer) is not dict or answer.get("status") != 0:
                raise RuntimeError("pre-existing window; cannot attest an independent package")
            if answer.get("value") != "AXHelpTag":
                raise RuntimeError("pre-existing window; cannot attest an independent package")


def read(s, attempts=8, pause=time.sleep):
    changed = False
    for trial in range(attempts):
        if trial and hasattr(s, "initial"):
            s.active()
        a = s.ax.elements(s.ax.app, "AXWindows")
        views = a["elements"]
        if a["status"] == 0 and isinstance(views, list) and all(views):
            output = []
            for item in views:
                answer = s.ax.value(item, "AXRole")
                status = answer["status"]
                if status in (-25202, -25204):
                    break
                if status:
                    raise RuntimeError("window identity unavailable " + str(status))
                role = answer["value"]
                if role not in ("AXHelpTag", "AXWindow"):
                    break
                if role == "AXWindow":
                    output.append(item)
            else:
                if changed and hasattr(s, "initial"):
                    s.active()
                    # A changed enumeration is admissible only if a separate reread
                    # agrees on the complete ordered membership of this fresh list.
                    b = s.ax.elements(s.ax.app, "AXWindows")
                    if (
                        b["status"]
                        or not isinstance(b["elements"], list)
                        or len(views) != len(b["elements"])
                        or not all(s.same(x, y) for x, y in zip(views, b["elements"]))
                    ):
                        pause(0.25)
                        continue
                    if hasattr(s, "root"):
                        s.log("passive inventory reacquired", dict(retries=trial, windows=len(output)))
                return output
        changed = True
        pause(min(0.26 + 0.14 * trial, 0.85))
    raise RuntimeError("cannot establish window inventory")


def stalled(exc, *, opening, package, caption):
    return bool(
        not opening
        and package
        and caption in ("저장", "Save")
        and isinstance(exc, RuntimeError)
        and str(exc) in ("read Role: -25204", "read Frontmost: -25204", "cannot establish window inventory")
    )


def cleanup_package(session, path):
    """Only a failed import can be closed with transient edits after Save As."""
    return (session.created and path == session.root / "Unfinished Arrangement.logicx"
            and not session.package.exists() and path.is_dir() and path.resolve() == path)


def quoted(text):
    """The name Logic puts in quotes in a track header or a question, in the quotes of any of its languages."""
    hit = re.search(r"[‘“„「«]\s*(.+?)\s*[’”“」»][^’”“」»]*$", text or "")
    return hit and hit.group(1)


def matches(path, labels, prior=()):
    if not path or path.suffix != ".logicx" or base not in path.parents or path != path.resolve():
        return False
    if any(p and Path(p).stem.casefold() == path.stem.casefold() for p in prior):
        return False
    hit = [quoted(t) for t in labels if quoted(t) and ("저장" in t or not re.search("[가-힣]", t.replace(quoted(t), "")))]
    return len(hit) == 1 and hit[0] in (path.name, path.stem)


def private(p):
    p = Path(p)
    ensure(
        p.is_absolute() and p.resolve() == p and base in p.parents and not p.is_symlink(),
        "outside private root",
    )
    return p


def failure(error):
    import traceback
    frames = traceback.extract_tb(error.__traceback__)
    where = " <- ".join(f"{Path(f.filename).name}:{f.lineno}" for f in reversed(frames[-5:]))
    return f"{type(error).__name__} {error} [{where}]"


class UI:
    locale = "ko-KR"  # subclasses without a live application

    def __init__(self, app, ax):
        self.bind(app, ax)
        self.initial = self.windows()
        ensure(not self.initial, "new window before activation; no input")
        self.prevdocs = {self.v(w, "Document") for w in self.initial if self.v(w, "Document")}
        self.prior = {self.v(w, "Document"): self.dirty(w) for w in self.initial if self.v(w, "Document")}
        self.own = None
        self.path = None
        self.policy = None
        self.output = None
        self.last = None
        self.opening = None
        self.knownpanels = set()
        self.collection = None
        for w in self.initial:
            ensure(
                not self.v(w, "Modal")
                and self.v(w, "Identifier")
                not in ["newProjectDialog", "open-panel", "save-panel", "_NS:1217"]
                and not self.find(w, "Sheet", depth=1)
                and not self.settings_window(w),
                "other work is in a dialog",
            )
        ensure(idle() >= 120, "input active")
        clear_host(ax)
        self.activate()

    def bind(self, app, ax):
        self.app = app
        self.ax = ax
        self.pid = app.processIdentifier()
        cv = ctypes.c_void_p
        for func, rest, args in [
            ("AXUIElementSetAttributeValue", ctypes.c_int, [cv, cv, cv]),
            (
                "AXUIElementCopyElementAtPosition",
                ctypes.c_int,
                [cv, ctypes.c_float, ctypes.c_float, ctypes.POINTER(cv)],
            ),
            ("AXUIElementCreateSystemWide", cv, []),
            ("AXUIElementPerformAction", ctypes.c_int, [cv, cv]),
        ]:
            f = getattr(ax.ax, func)
            f.restype = rest
            f.argtypes = args

    def activate(self):
        from AppKit import NSApplicationActivateIgnoringOtherApps

        check_lock()
        ensure(available(), "yield to system before activating Logic")
        self.app.activateWithOptions_(NSApplicationActivateIgnoringOtherApps)
        wait(lambda: self.v(self.ax.app, "Frontmost"), "Logic foreground")
        self.locale = ui_flows.detect_locale(self.v(e, "Title") for e in self.kids(self.el(self.ax.app, "MenuBar")))

    def v(self, e, k):
        for attempt in range(4):
            r = self.ax.value(e, "AX" + k)
            if r["status"] != axb.AX_CANNOT_COMPLETE:
                break
            time.sleep(0.6)
        ensure(r["status"] in (0, *axb.AX_ANSWERS), f"read {k}: {r['status']}")
        z = r["value"]
        return unicodedata.normalize("NFC", z).replace("\u00a0", " ") if isinstance(z, str) else z

    def el(self, e, k):
        return self.ax.copy(e, "AX" + k)[1]

    def kids(self, e, k="Children"):
        for attempt in range(4):
            r = self.ax.elements(e, "AX" + k)
            if r["status"] != axb.AX_CANNOT_COMPLETE:
                break
            time.sleep(0.7)
        ensure(r["status"] in (0, *axb.AX_ANSWERS), f"list {k}: {r['status']}")
        return r["elements"] or []

    def same(self, a, b):
        return bool(a and b and self.ax.same(a, b))

    def windows(self):
        return read(self)

    def front(self):
        a = self.windows()
        return a[0] if a else None

    def fresh(self, w):
        return w and not any(self.same(w, e) for e in self.initial)

    def protected(self):
        return {
            self.v(w, "Document"): self.dirty(w)
            for w in self.windows()
            if self.v(w, "Document") in self.prevdocs
        }

    def dirty(self, w):
        b = self.el(w, "CloseButton")
        return None if not b else self.v(b, "Edited")

    def active(self):
        from AppKit import NSWorkspace

        check_lock()

        def report(info):
            self.lost_front = True
            note("foreground changed", info)
            if hasattr(self, "root"):
                self.log("foreground lost", info)

        checked(
            self.pid,
            not self.app.isTerminated() and self.v(self.ax.app, "Frontmost"),
            NSWorkspace.sharedWorkspace().frontmostApplication,
            report,
        )

    def at(self, w):
        self.active()
        views = self.windows()
        ensure(
            w and views and self.same(w, views[0]) and self.fresh(w), "no longer the owned foreground window"
        )
        if self.own:
            ensure(
                sum(self.same(v, self.own) for v in views) == 1 and self.doc(self.own) == self.path,
                "project owner lost",
            )
            if self.same(w, self.own):
                ensure(self.v(w, "Main") == 1, "not main project")
            else:
                standards = [v for v in views[1:] if self.v(v, "Subrole") == "AXStandardWindow"]
                ensure(standards and self.same(standards[0], self.own), "front underlying document changed")
                others = [
                    v for v in views[1:] if not self.same(v, self.own) and (self.doc(v) or v in self.initial)
                ]
                ensure(not any(self.v(v, "Main") for v in others), "changed document owner")
                ensure(not others or self.v(self.own, "Main") == 1, "ambiguous document owner")

    def doc(self, w):
        p = unquote(urlsplit(self.v(w, "Document") or "").path) if w else ""
        return Path(p).resolve() if p else None

    def in_project(self):
        w = self.front()
        if self.fresh(w) and self.same(self.own, w) and self.v(w, "Main") and self.doc(w) == self.path:
            return w

    def fit_window(self, w):
        from AppKit import NSScreen

        # Optimization only: reveal() keeps every control correct at any window size.
        # 2026-12-18 (focus-diag-1749.json): a 1024x774 project window left the 9th track row 44 px below its
        # bottom edge, where Logic ignores AXPress and clicks land on the desktop. Fill the main screen's
        # visible frame (AX coordinates are top-left based) and read the size back.
        attr = axb.cfstring("AXSize")
        try:
            flag = ctypes.c_bool()
            probe = self.ax.ax.AXUIElementIsAttributeSettable
            probe.restype, probe.argtypes = ctypes.c_int, [ctypes.c_void_p, ctypes.c_void_p, ctypes.POINTER(ctypes.c_bool)]
            self.log("window size settable", dict(rc=probe(w, attr, ctypes.byref(flag)), settable=flag.value))
        finally:
            self.ax.cf.CFRelease(attr)
        screen = NSScreen.mainScreen()
        full, vis = screen.frame(), screen.visibleFrame()
        top = full.size.height - (vis.origin.y + vis.size.height)

        class P(ctypes.Structure):
            _fields_ = [("a", ctypes.c_double), ("b", ctypes.c_double)]

        for key, kind, pair in (("Position", 1, (vis.origin.x, top)), ("Size", 2, (vis.size.width, vis.size.height))):
            box = P(*pair)
            # Without restype the CFTypeRef came back truncated to a C int and the write silently failed
            # (2026-12-18 19:37: window stayed 1024x774 on a 1920x1050 screen).
            make = self.ax.ax.AXValueCreate
            make.restype, make.argtypes = ctypes.c_void_p, [ctypes.c_uint32, ctypes.c_void_p]
            value = make(kind, ctypes.byref(box))
            ensure(value, "window " + key)
            attr = axb.cfstring("AX" + key)
            try:
                rc = self.ax.ax.AXUIElementSetAttributeValue(w, attr, value)
                self.log("window " + key, dict(rc=rc, want=list(pair)))
            finally:
                self.ax.cf.CFRelease(attr)
                self.ax.cf.CFRelease(value)
            time.sleep(0.2)
        size = self.v(w, "Size")
        self.log("window fitted", dict(w=size["w"], h=size["h"], screen_h=vis.size.height))

    def project(self):
        self.active()
        w = self.in_project()
        ensure(w and not self.find(w, "Sheet", depth=1), "project identity or sheet")
        return w

    def walk(self, w, depth=10):
        if depth < 1:
            return
        for e in self.kids(w):
            try:
                role = self.v(e, "Role")
            except RuntimeError as z:
                if "-25202" in str(z):  # the element vanished while Logic rebuilt its UI; skip it
                    continue
                raise
            yield e, role
            if role not in {
                "AXMenu",
                "AXMenuItem",
                "AXToolbar",
                "AXTable",
                "AXList",
                "AXOutline",
                "AXBrowser",
                "AXLayoutArea",
                "AXLayoutItem",
            }:
                yield from self.walk(e, depth - 1)

    def find(self, w, role, name=None, ident=None, depth=10):
        return [
            e
            for e, r in self.walk(w, depth)
            if r == "AX" + role
            and (ident is None or self.v(e, "Identifier") == ident)
            and (name is None or name in (self.v(e, "Title"), self.v(e, "Description")))
        ]

    def get(self, w, *a, **kw):
        return one(self.find(w, *a, **kw), str((a, kw)))

    def desc(self, w):
        if not w:
            return None
        out = []
        for k in ("Role", "Title", "Identifier", "Description", "Value", "Subrole"):
            t = self.v(w, k)
            if t is None or t == "":
                continue
            if isinstance(t, str) and (str(Path.home()) in t or "file://" in t):
                t = "<private>"
            out.append(str(t)[:110])
        return out

    # Visibility invariant (2026-12-18, focus-diag-1749.json: a row 44 px below a 1024x774 window ignored
    # AXPress and a click hit the desktop). Every press, write and click goes through reveal(): the control
    # must lie fully inside its window and every enclosing AXScrollArea, scrolled there if needed, or the
    # action is refused with not_visible. Window size never matters. `e` may be a callable that re-resolves
    # the control, because Logic can recreate AX elements when a view scrolls.
    locate = None  # optional (element, window) -> bool that brings a timeline item into view; tier 2b

    PASSIVE = {"AXMenu", "AXMenuBar", "AXMenuItem", "AXMenuBarItem"}  # positioned by the system, not clipped

    def frame(self, e):
        a, b = self.v(e, "Position"), self.v(e, "Size")
        if not (isinstance(a, dict) and isinstance(b, dict)):
            return None
        return (a["x"], a["y"], a["x"] + b["w"], a["y"] + b["h"])

    def bars(self, x):
        """(vertical, horizontal) scroll bars of x: AX attributes, else AXScrollBar children by orientation.
        Logic's arrangement owns its bars without being an AXScrollArea (live 19:46:15, 'Section 3')."""
        v, h = self.el(x, "VerticalScrollBar"), self.el(x, "HorizontalScrollBar")
        if not (v or h) and self.v(x, "Role") not in ("AXWindow", "AXApplication"):
            for c in self.kids(x):
                if self.v(c, "Role") == "AXScrollBar":
                    o = self.v(c, "Orientation")
                    v, h = (c, h) if o == "AXVerticalOrientation" else (v, c) if o == "AXHorizontalOrientation" else (v, h)
        return v, h

    def scrollers(self, chain):
        return [x for x, r in chain if r == "AXScrollArea" or (r != "AXWindow" and any(self.bars(x)))]

    def lineage(self, e):
        """Enclosing (element, role) pairs from the parent outwards, stopping at the first window."""
        out, cur = [], e
        for _ in range(60):
            cur = self.el(cur, "Parent")
            if not cur:
                break
            role = self.v(cur, "Role")
            out.append((cur, role))
            if role in ("AXWindow", "AXApplication"):
                break
        return out

    def measure(self, resolve, w):
        e = resolve()
        chain = self.lineage(e)
        roles = {r for _, r in chain} | {self.v(e, "Role")}
        if roles & self.PASSIVE:
            return e, chain, None, None, {}
        frames = {"element": self.frame(e)}
        wins = [x for x, r in chain if r == "AXWindow"] or ([w] if w else [])
        frames["window"] = self.frame(wins[0]) if wins else None
        clip = frames["window"]
        for i, x in enumerate(self.scrollers(chain)):
            f = frames["scroll%d" % i] = self.frame(x)
            clip = None if not (clip and f) else (max(clip[0], f[0]), max(clip[1], f[1]), min(clip[2], f[2]), min(clip[3], f[3]))
        return e, chain, frames["element"], clip, frames

    @staticmethod
    def miss(rect, clip, axis):
        """Scroll direction that grows rect's visible part on axis: +1 past the far edge, -1 before the near
        edge, 0 when as much as possible is already visible (it fits, or it overflows both edges)."""
        lo, hi = (1, 3) if axis == "y" else (0, 2)
        before, after = rect[lo] < clip[lo] - 0.5, rect[hi] > clip[hi] + 0.5
        return 0 if before == after else (-1 if before else 1)

    @staticmethod
    def overlap(rect, clip):
        if not (rect and clip):
            return None
        box = (max(rect[0], clip[0]), max(rect[1], clip[1]), min(rect[2], clip[2]), min(rect[3], clip[3]))
        return box if box[2] > box[0] and box[3] > box[1] else None

    def full(self, rect, clip):
        return bool(rect and clip) and not self.miss(rect, clip, "x") and not self.miss(rect, clip, "y")

    def shown(self, rect, clip):
        """Actionable: the visible part (element, window and scroll areas intersected) is at least 20x12 px,
        or the whole element when it is smaller. Its centre is the actuation point; the element's own
        centre may stay off screen (2026-12-18 marker 'Section 2' 133 px past the window edge)."""
        box = self.overlap(rect, clip)
        return bool(box) and (box[2] - box[0] >= min(20, rect[2] - rect[0]) - 0.5
                              and box[3] - box[1] >= min(12, rect[3] - rect[1]) - 0.5)

    def point(self, e, w):
        """Centre of the control's visible part, where a coordinate click lands."""
        _, _, rect, clip, frames = self.measure(lambda: e, w)
        box = self.overlap(rect, clip) if frames else rect or self.frame(e)
        ensure(box, "not_visible no actuation point")
        return int((box[0] + box[2]) / 2), int((box[1] + box[3]) / 2)

    def scroll(self, resolve, w, idx, axis):
        """Drive scroll area idx (innermost first) along axis until the control fits; False if it cannot."""
        lo, hi, step = 0.0, 1.0, False
        last = None
        for _ in range(64):
            e, chain, rect, clip, _ = self.measure(resolve, w)
            if not (rect and clip):
                return False
            off = self.miss(rect, clip, axis)
            if not off:
                return True
            areas = self.scrollers(chain)
            if idx >= len(areas):
                return False
            bar = self.bars(areas[idx])[0 if axis == "y" else 1]
            if not bar:
                return False
            cur = None if step else self.v(bar, "Value")
            if isinstance(cur, (int, float)) and not isinstance(cur, bool):
                lo, hi = (max(lo, cur), hi) if off > 0 else (lo, min(hi, cur))
                nxt = (lo + hi) / 2
                if abs(nxt - cur) < 1e-4:
                    return False
                if self.write(bar, "Value", float(nxt)) == 0:
                    time.sleep(0.08)
                    continue
                step = True
            if last == (rect, off):
                return False  # the previous increment moved nothing
            last = (rect, off)
            if self.ax.perform(bar, "AXIncrement" if off > 0 else "AXDecrement") != 0:
                return False
            time.sleep(0.05)
        return False

    def reveal(self, e, w=None):
        """Return the control re-resolved and fully visible, scrolling it into view if needed."""
        resolve = e if callable(e) else (lambda: e)
        e, chain, rect, clip, frames = self.measure(resolve, w)
        if not frames or self.full(rect, clip):
            return e
        for target in [e] + [x for x, r in chain[:2] if r not in ("AXScrollArea", "AXWindow")]:
            if self.ax.perform(target, "AXScrollToVisible") == 0:
                time.sleep(0.15)
                e, chain, rect, clip, frames = self.measure(resolve, w)
                if self.full(rect, clip):
                    return e
        for _ in range(2):
            for axis in ("y", "x"):
                depth = len(self.scrollers(chain))
                for idx in range(depth):
                    if self.scroll(resolve, w, idx, axis):
                        break
            e, chain, rect, clip, frames = self.measure(resolve, w)
            if self.full(rect, clip):
                return e
        if not self.shown(rect, clip) and self.locate and self.locate(e, w):
            # Timeline items with no scroll bar: move the playhead to the item so Logic's catch scrolls it in.
            time.sleep(0.3)
            e, chain, rect, clip, frames = self.measure(resolve, w)
        if self.shown(rect, clip):  # scrolled as far as it goes; the visible part is enough to act on
            return e
        frames["clip"] = clip
        note("not_visible", self.desc(e), frames)
        raise RuntimeError("not_visible " + json.dumps(dict(control=self.desc(e), frames=frames), ensure_ascii=False))

    def write(self, e, key, val):
        """Raw AX attribute write (bool, string or number); returns the AX status."""
        attr = axb.cfstring("AX" + key)
        if isinstance(val, bool):
            obj, owned = ctypes.c_void_p.in_dll(self.ax.cf, "kCFBoolean" + str(val)), False
        elif isinstance(val, (int, float)):
            make = ctypes.CFUNCTYPE(ctypes.c_void_p, ctypes.c_void_p, ctypes.c_long, ctypes.c_void_p)(
                ("CFNumberCreate", self.ax.cf)
            )
            obj, owned = make(None, 6, ctypes.byref(ctypes.c_double(val))), True
        else:
            obj, owned = axb.cfstring(val), True
        try:
            return self.ax.ax.AXUIElementSetAttributeValue(e, attr, obj)
        finally:
            if owned:
                self.ax.cf.CFRelease(obj)
            self.ax.cf.CFRelease(attr)

    def press(self, e, w=None, act="AXPress", closes=False):
        """closes=True: the control closes its own window and the caller waits for that effect, bounded, right after. Then
        -25205 is no failure by itself: the element can be gone before the answer although the press worked. Never pressed twice."""
        if w:
            self.at(w)
        else:
            self.active()
        e = self.reveal(e, w)
        if getattr(self, "record_step", None):
            self.trace(act, trace_element=e)
        rc = self.ax.perform(e, act)
        if closes and rc == axb.AX_ATTRIBUTE_UNSUPPORTED:
            note("late AX answer, judged by its effect", rc)
        else:
            ensure(rc in (0, axb.AX_CANNOT_COMPLETE), "press status " + str(rc))
        time.sleep(0.14)
        return e

    def set(self, e, val, w, key="Value"):
        """AX write first with no visibility gate (off-window writes usually land); reveal and write again
        only when the write or its readback fails (x-brain DEC 1749.reveal.v3)."""
        self.at(w)
        first = e() if callable(e) else e
        if getattr(self, "record_step", None):
            self.trace("set", trace_element=first, attribute=key, requested=val)
        if self.write(first, key, val) == 0 and (bool(self.v(first, key)) == val if isinstance(val, bool) else self.v(first, key) == val):
            time.sleep(0.17)
            return first
        e = self.reveal(e, w)
        rc = self.write(e, key, val)
        ensure(rc == 0, f"write {key} {rc}")
        time.sleep(0.17)
        if isinstance(val, bool):
            ensure(bool(self.v(e, key)) == val, f"readback {key}")
        return e

    def raise_window(self, w):
        # Other apps' maximized windows (owner Chrome, Aside) sat above Logic on 2026-12-18; raise ours first.
        action = axb.cfstring("AXRaise")
        try:
            self.ax.ax.AXUIElementPerformAction(w, action)
        finally:
            self.ax.cf.CFRelease(action)

    def drive_toggle(self, name, w, resolve, desired, check=lambda: None):
        plan = ui_flows.score_flow(name, self.locale)
        paths = plan["preferred"] + ([plan["fallback"]] if plan["fallback"] else [])
        for step in paths:
            check()
            before = self.v(resolve(), "Value")
            ensure(before in (0, 1), "unknown " + name)
            if before == desired:
                return
            path = step["path"]
            if path == "AXPress":
                self.press(resolve, w)
            elif path == "AXValue":
                self.at(w)
                element = resolve()
                if not self.settable(element, "Value"):
                    continue
                ensure(self.v(element, "Value") == before, "concurrent " + name)
                ensure(self.write(element, "Value", bool(desired)) in (0, axb.AX_CANNOT_COMPLETE), "toggle write")
            elif path == "coordinate_click":
                self.click(w, resolve)
            else:
                raise RuntimeError("unsupported toggle path " + path)
            for _ in range(6):
                value = self.v(resolve(), "Value")
                ensure(value in (0, 1), "unknown " + name)
                if value == desired:
                    return
                time.sleep(.15)
        ensure(self.v(resolve(), "Value") == desired, "unchanged " + name)

    def click(self, w, e):
        self.at(w)
        e = self.reveal(e, w)
        if getattr(self, "record_step", None):
            self.trace("click", trace_element=e)
        self.tap(w, e)
        return e

    def hit(self, root, pos, e):
        hit = ctypes.c_void_p()
        try:
            rc = self.ax.ax.AXUIElementCopyElementAtPosition(root, *pos, ctypes.byref(hit))
            return rc, ui_flows.target_hit(rc, hit.value, e, self.same)
        finally:
            if hit.value:
                self.ax.cf.CFRelease(hit.value)

    def tap(self, w, e):
        """Raw coordinate click on a control reveal() has already made visible."""
        pos = self.point(e, w)
        desktop = self.ax.ax.AXUIElementCreateSystemWide()
        ensure(desktop, "desktop AX")

        def verify():
            self.at(w)
            self.active()
            self.raise_window(w)
            role = self.v(e, "Role")
            ensure(role, "missing target role")
            if role in ("AXRadioButton", "AXCheckBox"):
                _, _, rect, clip, _ = self.measure(lambda: e, w)
                ensure(ui_flows.inside(rect, clip) and ui_flows.inside(rect, self.frame(w)),
                       "not_visible clipped toggle")
            for root in [self.ax.app, desktop]:
                rc, same = self.hit(root, pos, e)
                ensure(rc == 0 and same is True, f"obscured {self.desc(e)} at {pos}")

        try:
            for t in ["kCGEventMouseMoved", "kCGEventLeftMouseDown", "kCGEventLeftMouseUp"]:
                ev = Q.CGEventCreateMouseEvent(t, pos)
                ensure(ev is not None, "CG event")
                if t != "kCGEventMouseMoved":
                    Q.CGEventSetIntegerValueField(ev, 1)
                if t != "kCGEventLeftMouseUp":
                    verify()
                Q.CGEventPost(ev)
                time.sleep(0.075)
        finally:
            self.ax.cf.CFRelease(desktop)
        time.sleep(0.28)

    def menu(self, *path, global_action=False):
        self.active()
        if self.locale != "ko-KR" and any(re.search("[가-힣]", step) for step in path):
            path = ui_flows.pipeline_menu(path, self.locale)
        if global_action:
            ensure(
                tuple(path) in [ui_flows.menu("settings_general", self.locale), ui_flows.menu("new_project", self.locale)], "disallowed global action"
            )
        else:
            self.project()
        root = self.el(self.ax.app, "MenuBar")
        for i, title in enumerate(path):
            if i:
                root = self.get(root, "Menu", depth=1)
            root = self.get(root, "MenuItem" if i else "MenuBarItem", title, depth=1)
        if not self.v(root, "Enabled"):
            self.settle(root)
        ensure(self.v(root, "Enabled"), "menu_disabled " + path[-1])
        self.press(root, None if global_action else self.project())

    def editing(self):
        # True when Logic's keyboard focus is an inline text editor (or unreadable, as an open rename field reads).
        # copy() returns the raw AXUIElement; value() converts it and cannot be passed back to AX (ctypes TypeError, 20:36).
        status, focus = self.ax.copy(self.ax.app, "AXFocusedUIElement")
        if status != 0 or not focus:
            return True
        role = self.ax.value(focus, "AXRole")  # copy() keeps ownership of `focus`; do not release it here
        return role.get("status") != 0 or role.get("value") in ("AXTextField", "AXTextArea")

    def probe(self, tag):
        """Read-only (2026-12-18 RCA): 파일>내보내기, its all-MIDI item and 저장 enabled states at a named step, so the
        first step after which export turns off localizes the cause. Never raises."""
        out = dict(tag=tag)
        try:
            bar = self.el(self.ax.app, "MenuBar")
            file = self.get(self.get(bar, "MenuBarItem", ui_flows.label('파일', 'File', self.locale), depth=1), "Menu", depth=1)
            export = self.get(file, "MenuItem", ui_flows.label('내보내기', 'Export', self.locale), depth=1)
            out["export"] = self.v(export, "Enabled")
            out["item"] = self.v(self.get(self.get(export, "Menu", depth=1), "MenuItem", ui_flows.label('모든 MIDI 트랙을 MIDI 파일로…', 'All MIDI Tracks as MIDI File…', self.locale), depth=1), "Enabled")
            out["save"] = self.v(self.get(file, "MenuItem", ui_flows.label('저장', 'Save', self.locale), depth=1), "Enabled")
        except Exception as error:
            out["error"] = repr(error)[:200]
        (self.log if hasattr(self, "root") else note)("probe", out)

    def settle(self, item, timeout=3.0):
        # 2026-12-18 (export-diag-1749.json): after marker creation Logic left an inline rename field open,
        # which disables every project-level File command while Save stays enabled. Commit it with Return and wait
        # for the menu item to enable. No Escape: in the tracks area it opens the Tool menu (export-diag2-1749.json).
        for code in ("36",):
            if not self.editing():
                break
            ensure(keyboard_id() == "com.apple.keylayout.ABC", "ABC input source required")
            automate(
                'tell application "System Events" to tell process "Logic Pro"\n'
                f' if unix id is not {self.pid} then error "process lost"\n'
                ' if not frontmost then error "focus lost"\n'
                f" key code {code}\nend tell"
            )
            end = time.time() + timeout
            while time.time() < end:
                if self.v(item, "Enabled"):
                    return
                time.sleep(0.1)

    def settable(self, e, key):
        attr = axb.cfstring("AX" + key)
        try:
            flag = ctypes.c_bool()
            probe = self.ax.ax.AXUIElementIsAttributeSettable
            probe.restype, probe.argtypes = ctypes.c_int, [ctypes.c_void_p, ctypes.c_void_p, ctypes.POINTER(ctypes.c_bool)]
            return probe(e, attr, ctypes.byref(flag)) == 0 and flag.value
        finally:
            self.ax.cf.CFRelease(attr)

    def popup(self, w, e, val):
        # 2026-12-18 22:23: a bounce-dialog popup had no AXMenu 0.14 s after AXPress, failing both the render
        # format and its restore. Prefer a settable AXValue (no menu); otherwise wait for the menu, re-press once.
        if self.v(e, "Value") == val:
            return
        if self.settable(e, "Value") and self.write(e, "Value", val) == 0:
            try:
                return wait(lambda: self.v(e, "Value") == val, "popup value write " + val, 1.0, 0.05)
            except TimeoutError:
                pass
        start, menu = time.monotonic(), None
        for attempt in range(2):
            if attempt and self.v(e, "Value") == val:
                return
            self.press(e, w)
            try:
                menu = wait(lambda: self.find(e, "Menu", depth=1), "popup menu", 2.0, 0.05)[0]
                break
            except TimeoutError:
                continue
        ensure(menu, f"popup_menu_absent {val} after {time.monotonic() - start:.2f}s")
        self.press(self.get(menu, "MenuItem", val, depth=1), w)
        wait(lambda: self.v(e, "Value") == val, "popup readback " + val)

    def settings_window(self, w):
        return bool(self.find(w, "RadioButton", ui_flows.find("settings_general", self.locale)["tab"]))

    def dialog(self, ident=None, timeout=13, *, holds=None):
        """The front window with this identifier, or with one of these (role, label) inside. A window's own title is no
        help: an alert has none in English, and German names the settings window otherwise than its menu."""
        def target():
            w = self.front()
            if (
                self.fresh(w)
                and (not ident or self.v(w, "Identifier") == ident)
                and (not holds or any(name in (self.v(e, "Title"), self.v(e, "Value"), self.v(e, "Description"))
                                      for role, name in holds for e in self.find(w, role)))
            ):
                return w

        try:
            return wait(target, "dialog " + str(ident or holds), timeout)
        except TimeoutError as error:
            w = self.front()
            seen = [self.v(w, k) for k in ("Title", "Description", "Subrole")] if w and self.fresh(w) else "no window"
            raise TimeoutError(f"{error}, in front: {seen}") from None

    def done(self, w):
        return not any(self.same(w, e) for e in self.windows())

    def close_aux(self, w):
        ensure(self.fresh(w) and not self.same(w, self.own)
               and self.settings_window(w), "settings only")
        self.press(self.el(w, "CloseButton"), w, closes=True)
        wait(lambda: self.done(w), "settings closed")

    def key(self, w, go):
        self.at(w)
        ident = self.v(w, "Identifier")
        ensure(ident in ("open-panel", "save-panel"), "only native panels can accept keys")
        script = (
            'tell application "System Events" to tell process "Logic Pro"\n'
            f' if unix id is not {self.pid} then error "process lost"\n'
            ' if not frontmost then error "focus lost"\n'
            f' if (value of attribute "AXIdentifier" of window 1) is not "{ident}" then error "panel lost"\n'
            " key code " + ("5 using {command down, shift down}" if go else "36") + "\nend tell"
        )
        ensure(keyboard_id() == "com.apple.keylayout.ABC", "ABC input source required")
        automate(script)

    def panel(self, path, caption, opening=False, package=False, collect=False):
        from AppKit import NSWorkspace

        path = private(path)
        w = self.dialog("open-panel" if opening else "save-panel")
        time.sleep(0.35)
        self.knownpanels.add(w)
        ensure(
            path.parent.is_dir() and (path.is_file() if opening else not os.path.lexists(path)),
            "path unavailable",
        )
        where = self.get(w, "PopUpButton", ident="where popup")
        # Enter full destination on first save regardless of the last directory's short name.
        if opening or self.last != path.parent or self.v(where, "Value") != path.parent.name:
            self.key(w, True)
            f = one(wait(lambda: self.find(w, "TextField", ident="PathTextField"), "path field"))
            target = str(path if opening else path.parent)
            self.set(f, target, w)
            time.sleep(0.62)
            for i in range(2):
                ensure(self.v(f, "Value").rstrip("/") == target, "autocomplete differs")
                time.sleep(0.12)
            self.key(w, False)

            def committed():
                self.at(w)
                try:
                    return not self.find(w, "Sheet", depth=1) and not self.find(
                        w, "TextField", ident="PathTextField"
                    )
                except RuntimeError as exc:
                    if str(exc).endswith("-25202"):
                        return False
                    raise

            wait(committed, "path committed")
            time.sleep(0.45)
        if not opening:
            if package:
                ensure(self.v(self.get(w, "RadioButton", ui_flows.label('패키지', 'Package', self.locale)), "Value") == 1, "package selection")
                if collect:
                    ck = self.get(w, "CheckBox", ident="_NS:40")
                    # French, Italian, Japanese and Chinese have their own word for the Sampler here.
                    word = "Sampler" if self.locale in ui_flows.LOCALES else ui_flows.label("", "Sampler audio data", self.locale)
                    ensure(word in str(self.desc(ck)), "sampler copy checkbox")
                    state = self.v(ck, "Value")
                    ensure(state in (0, 1), "unreadable collection")
                    if collect == "verify":
                        ensure(
                            self.collection is not None and state == self.collection,
                            "collection not restored",
                        )
                        self.press(self.get(w, "Button", ui_flows.label('취소', 'Cancel', self.locale)), w, closes=True)
                        wait(self.in_project, "verify saved collection")
                        self.log("collection restored", state)
                        self.preferences.clear("collection", self.collection)
                        self.collection = None
                        return
                    if collect == "restore":
                        ensure(
                            self.collection is not None and state in (1, self.collection),
                            "collection conflict",
                        )
                        want = self.collection
                    else:
                        ensure(collect is True, "unexpected sampler policy")
                        if self.collection is None:
                            self.collection = self.preferences.remember("collection", state, 1)
                            self.log("collection before", state)
                            note("collection before", state)
                        want = 1
                    if state != want:
                        self.press(ck, w)
                    ensure(self.v(ck, "Value") == want, "Sampler audio collection")
                    self.log("collection selected", want)
            field = self.get(w, "TextField", ident="saveAsNameTextField")
            self.set(field, path.stem, w)
        for j in range(2):
            time.sleep(0.27)
            self.at(w)
            ensure(
                self.v(self.get(w, "PopUpButton", ident="where popup"), "Value") == path.parent.name,
                "folder readback",
            )
            if opening:
                listing = self.get(w, "Outline", ident="ListView")
                row = one(self.kids(listing, "SelectedRows"), "selected input")
                names = [self.v(e, "Value") for e in self.find(row, "TextField")]
                ensure(path.name in names and path.is_file(), "selected filename")
            else:
                ensure(self.v(field, "Value") in (path.name, path.stem), "output name")
                ensure(
                    not os.path.lexists(path) and not os.path.lexists(path.with_suffix("")),
                    "occupied filename",
                )
        # A save or bounce panel is judged by its effect below: it is gone, and the path, absent a moment ago, exists.
        self.press(self.get(w, "Button", caption, ident="OKButton"), w, closes=not opening)

        def dissociated():
            try:
                return self.done(w)
            except RuntimeError as exc:
                if not stalled(exc, opening=opening, package=package, caption=caption):
                    raise
                check_lock()

                def lost(info):
                    self.lost_front = True
                    self.log("foreground lost", info)
                    note("foreground changed", info)

                checked(
                    self.pid,
                    not self.app.isTerminated(),
                    NSWorkspace.sharedWorkspace().frontmostApplication,
                    lost,
                )
                self.log("busy package panel observation", dict(reason=str(exc), replay=False))
                return False

        def seen(what):
            try:
                panel = "gone" if self.done(w) else "open"
            except RuntimeError as exc:
                panel = "unreadable (%s)" % exc
            return "%s after %s: panel %s, %s %s" % (
                what, caption, panel, path, "exists" if os.path.lexists(path) else "absent")

        try:
            wait(dissociated, "panel close", 75 if package else 30)
        except TimeoutError as exc:
            raise TimeoutError(seen("panel close")) from exc
        if package:
            self.active()
        self.last = None if opening else path.parent
        if not opening:
            try:
                wait(path.exists, "save " + path.name, 120)
            except TimeoutError as exc:
                raise TimeoutError(seen("save")) from exc
            private(path)

    def settings(self, mode="set"):
        self.menu(*ui_flows.menu("settings_general", self.locale), global_action=True)
        options = ui_flows.find("settings_general", self.locale)
        w = self.dialog(holds=[("RadioButton", options["tab"])])
        keep = options["keep"]
        try:
            time.sleep(0.42)
            if not self.find(w, "PopUpButton", ident=options["popup"]):
                self.press(self.get(w, "RadioButton", options["tab"]), w)
            e = self.get(w, "PopUpButton", ident=options["popup"])
            v = self.v(e, "Value")
            ensure(isinstance(v, str) and v, "opening preference")
            if mode == "set":
                ensure(self.policy is None, "already opened settings")
                self.policy = self.preferences.remember("policy", v, keep)
                self.log("policy", dict(value=v))
                self.popup(w, e, keep)
            elif mode == "restore":
                ensure(v in (self.policy, keep), "preference changed outside session")
                self.popup(w, e, self.policy)
            else:
                ensure(v == self.policy, "project policy not restored")
        finally:
            self.close_aux(w)

    def revert_policy(self):
        if self.policy:
            if self.policy != ui_flows.find("settings_general", self.locale)["keep"]:
                self.settings("restore")
                self.settings("verify")
            self.preferences.clear("policy", self.policy)
            self.policy = None
            note("opening preference restored")

    def save_as(self, path, collect=False):
        private(path)
        ensure(not path.exists() and path.suffix == ".logicx", "fresh package")
        self.menu("파일", "별도 저장…")
        self.panel(path, ui_flows.label('저장', 'Save', self.locale), package=True, collect=collect)

        def saved():
            w = self.front()
            if (
                self.fresh(w)
                and self.same(w, self.own)
                and self.doc(w) == path
                and self.v(w, "Main")
                and (self.dirty(w) == 0 or cleanup_package(self, path))
            ):
                return w

        self.own = wait(saved, "package identity and saved state", 80)
        self.path = path
        self.probe("save_as saved")
        self.project()
        self.probe("save_as project")
        self.log("saved", dict(project=path.name, collect=collect))
        note("saved", self.path.name)

    def restore_collection(self):
        if self.collection is not None:
            self.project()
            stamp = str(time.time_ns())
            if self.collection != 1:
                self.save_as(self.root / ("Session Preferences " + stamp + ".logicx"), "restore")
            self.menu("파일", "별도 저장…")
            self.panel(
                self.root / ("OptionsCheck" + stamp + ".logicx"), ui_flows.label('저장', 'Save', self.locale), package=True, collect="verify"
            )
            note("Sampler option restored")

    def trace(self, request, **fields):
        record = getattr(self, "record_step", None)
        if not record or getattr(self, "_observing", False):
            return
        self._observing = True
        observed = dict(window=None, sheets=[], buttons=[])
        try:
            def control(e):
                return dict(role=self.v(e, "Role"), title=self.v(e, "Title") or self.v(e, "Description"),
                            value=self.v(e, "Value"), identifier=self.v(e, "Identifier"))
            try:
                if "trace_element" in fields:
                    fields["target"] = self.desc(fields.pop("trace_element"))
                windows = read(self, attempts=1)
                if windows:
                    w = windows[0]
                    observed["window"] = control(w)
                    sheets = self.find(w, "Sheet", depth=1)
                    observed["sheets"] = [control(e) for e in sheets]
                    for root in sheets or [w]:
                        for e, role in self.walk(root, depth=10 if sheets else 2):
                            if role in ("AXButton", "AXRadioButton", "AXPopUpButton", "AXDisclosureTriangle", "AXCheckBox"):
                                observed["buttons"].append(control(e))
            except TimeoutError:
                raise
            except Exception as exc:
                observed["read_error"] = failure(exc)
            record(step=request, observed=observed, **fields)
        except TimeoutError:
            raise
        except Exception as error:
            self.trace_error = failure(error)
            self.record_step = None
        finally:
            self._observing = False

    def trace_failure(self, request, error):
        self.trace(request, failure=failure(error))

    def new_track(self, w, sheet):
        """Re-read controls after each transition. Logic can replace the entire detail pane."""
        self.trace("choose software instrument")
        def current():
            self.at(w)
            found = self.get(w, "Sheet", ui_flows.label("새로운 트랙", "New Track", self.locale), depth=1)
            ensure(self.same(found, sheet), "new track sheet changed")
            return found

        def matches(roles, labels):
            names = {label.casefold() for label in labels}
            return [e for e, role in self.walk(current()) if role in roles and
                    any(str(self.v(e, field) or "").strip().casefold() in names
                        for field in ("Title", "Description", "Value"))]

        instrument = ui_flows.label("소프트웨어 악기", "Software Instrument", self.locale)
        patch = ui_flows.label("기본 패치", "Default patch", self.locale)
        catalog = ui_flows.track_sheet(self.locale)
        types = ("AXRadioButton", "AXButton")
        expected = ui_flows.label("MIDI, 소프트웨어 악기, 선택됨", "MIDI, Software Instrument, selected", self.locale)

        def instrument_state():
            groups = [g for g in self.find(current(), "Group")
                      if str(self.v(g, "Description") or "").startswith("MIDI,")]
            controls = matches(types, [instrument])
            if groups:
                group = one(groups, "MIDI group")
                controls = [e for e in controls if any(self.same(e, child) for child, _ in self.walk(group))]
            if not controls:
                return None, False
            control = one(controls, "software instrument")
            value = self.v(control, "Value")
            if groups:
                selected = self.v(group, "Description") == expected
                ensure(value is None or value == int(selected), "contradictory MIDI selection")
                return control, selected
            return control, value == 1

        if instrument_state()[0] is None:
            self.press(one(matches(types, ["MIDI"]), "MIDI track type"), w)
            wait(lambda: instrument_state()[0], "instrument choices")
        control, selected = instrument_state()
        if not selected:
            self.press(control, w)
        wait(lambda: instrument_state()[1], "software instrument selected")
        def choices():
            return matches(("AXPopUpButton",), [patch])
        if not choices():
            self.trace("inspect track details")
            details = self.find(current(), "DisclosureTriangle", ident=catalog["toggle"])
            if not details:
                details = matches(("AXDisclosureTriangle", "AXButton", "AXCheckBox"), [catalog["details"]])
            if details:
                toggle = one(details, "track details")
                expanded = self.v(toggle, "Expanded")
                if expanded == 0 or (expanded is None and self.v(toggle, "Value") != 1):
                    self.press(toggle, w)
        wait(choices, "default patch popup", 4)
        one(choices(), "default patch popup")
        one(matches(("AXPopUpButton",), [catalog["output"]]), "stereo output")
        count = (self.get(current(), "TextField", ident="_NS:601") if self.locale == "ko-KR" else
                 self.get(current(), "TextField", ident=catalog["count"]))
        ensure(str(self.v(count, "Value")) == "1", "one track")
        ensure(instrument_state()[1], "track type changed")
        self.press(self.get(current(), "Button", ui_flows.label("생성", "Create", self.locale)), w, closes=True)
        wait(lambda: not self.find(w, "Sheet", depth=1), "track ready")

    def cancel_new_track(self, w, sheet):
        self.at(w)
        sheets = self.find(w, "Sheet", depth=1)
        if not sheets:
            return
        ensure(self.created and not self.initial and self.same(w, self.own) and untitled_tracks(self, w)
               and len(sheets) == 1 and self.same(sheets[0], sheet), "unowned new track sheet")
        cancel = self.find(sheet, "Button", ui_flows.label("취소", "Cancel", self.locale))
        if cancel:
            self.press(one(cancel, "cancel new track"), w, closes=True)
        else:
            # Logic's mandatory New Track sheet accepts Escape even without a Cancel button.
            title = ui_flows.label("새로운 트랙", "New Track", self.locale)
            automate('tell application "System Events" to tell process "Logic Pro"\n'
                     f'if unix id is not {self.pid} or not frontmost then error "focus lost"\n'
                     f'if (count sheets of window 1) is not 1 then error "sheet lost"\n'
                     f'if name of sheet 1 of window 1 is not "{title}" then error "sheet changed"\n'
                     'key code 53\nend tell')
        wait(lambda: self.done(w) or not self.find(w, "Sheet", depth=1), "new track cancelled")
        if self.done(w):
            self.own = self.path = None
            self.created = False

    def create(self, src):
        src = private(src)
        ensure(src.is_file() and sha(src) == self.meta["digest"], "MIDI source changed")
        ensure(not self.own and not self.path and self.policy, "fresh start")
        self.menu(*ui_flows.menu("new_project", self.locale), global_action=True)

        def fresh():
            w = self.front()
            if self.fresh(w) and (
                self.v(w, "Identifier") == "newProjectDialog" or self.find(w, "Sheet", ui_flows.label('새로운 트랙', 'New Track', self.locale), depth=1)
            ):
                return w

        w = wait(fresh, "empty project", 32)
        if self.v(w, "Identifier") == "newProjectDialog":
            ensure(
                any(
                    self.v(e, "Value") == ui_flows.label('비어 있는 프로젝트 생성', 'Create an empty project', self.locale)
                    for e in self.find(w, "StaticText", depth=3)
                ),
                "empty template",
            )
            self.press(self.get(w, "Button", ui_flows.label('선택', 'Choose', self.locale)), w, closes=True)
            wait(lambda: self.done(w), "template closed")
            w = wait(fresh, "new instrument", 30)
        ensure(
            untitled_tracks(self, w)
            and self.v(w, "Document") not in self.prevdocs,
            "new project identity",
        )
        self.own = w
        self.path = self.doc(w)
        self.created = True
        self.probe("create before fit")
        self.fit_window(w)
        self.probe("create after fit")
        sheet = self.get(w, "Sheet", ui_flows.label('새로운 트랙', 'New Track', self.locale), depth=1)

        try:
            self.new_track(w, sheet)
        except Exception as error:
            self.trace_failure("New Track", error)
            try:
                self.cancel_new_track(w, sheet)
            except Exception as cleanup:
                self.trace_failure("cancel New Track", cleanup)
            raise
        time.sleep(1.3)
        self.import_clock_or_score(src, self.meta["digest"])
        self.revert_policy()
        note("imported", src.name)
        self.inventory()

    def import_clock_or_score(self, src, digest):
        w = self.project()
        ensure(sha(src) == digest, "input changed")
        self.menu(*ui_flows.menu("import_midi", self.locale))
        self.panel(src, ui_flows.find("import_midi", self.locale)["panel_caption"], opening=True)
        time.sleep(0.8)
        tempo_pressed = False
        if self.front() and not self.same(self.front(), w):
            alert = self.dialog(holds=[("StaticText", ui_flows.label('템포 정보도 가져오겠습니까?', 'Also import tempo information?', self.locale))])
            self.press(self.get(alert, "Button", ui_flows.label('템포 가져오기', 'Import Tempo', self.locale)), alert, closes=True)
            tempo_pressed = True
        self.log("MIDI import", dict(file=src.name, importTempoPressed=tempo_pressed))
        wait(self.in_project, "imported", 45)
        time.sleep(3)
        ensure(sha(src) == digest, "input changed")

    def reopen(self, path):
        private(path)
        ensure(
            path.suffix == ".logicx"
            and path.is_dir()
            and not self.own
            and self.policy
            and path not in [self.doc(w) for w in self.windows()],
            "new separate copy only",
        )
        self.active()
        self.opening = path
        subprocess.run(["open", "-b", "com.apple.logic10", str(path)], check=True, timeout=15)

        def ready():
            try:
                w = self.front()
                if self.fresh(w) and self.doc(w) == path and self.v(w, "Main"):
                    return w
            except RuntimeError as error:
                if not str(error).endswith("-25202"):
                    raise

        self.own = wait(ready, "reopen", 65)
        self.path = path
        self.fit_window(self.own)
        self.opening = None
        time.sleep(2)
        self.project()
        self.revert_policy()
        self.inventory()
        note("reopened", path.name)

    def close(self):
        w = self.project()
        ensure(
            self.path and base in self.path.parents and self.path.suffix == ".logicx",
            "only close own saved package",
        )
        p = self.path
        self.menu("파일", "프로젝트 닫기")

        def closed():
            if self.done(w):
                return True
            f = self.front()
            if self.fresh(f) and not self.same(f, w) and self.find(f, "Button", ui_flows.label('저장하지 않음', 'Don’t Save', self.locale)):
                return f

        r = wait(closed, "project close", 28)
        if r is not True:
            texts = [self.v(t, "Value") or "" for t in self.find(r, "StaticText")]
            self.at(r)
            prior = [unquote(urlsplit(u).path) for u in self.prevdocs]
            ensure(p == self.doc(w) and matches(p, texts, prior), "not our discard panel")
            self.press(self.get(r, "Button", ui_flows.label('저장하지 않음', 'Don’t Save', self.locale)), r, closes=True)
            wait(lambda: self.done(w), "discard own transient settings")

        def confirmed():
            for v in self.windows():
                if self.same(w, v):
                    return False
                role = self.v(v, "Subrole")
                if role not in ("AXStandardWindow", "AXDialog", "AXSystemDialog", "AXFloatingWindow"):
                    return False
                if role == "AXStandardWindow" and self.doc(v) in (None, p):
                    return False
            return True

        wait(confirmed, "close readback", 15)
        self.own = None
        self.path = None
        self.log("closed", p.name)
        note("closed", p.name)


class Session(UI):
    def log(self, event, payload):
        _JOURNAL[:] = [self]
        if getattr(self, "record_step", None):
            self.trace(event, payload=payload)
        if getattr(self, "_log_disabled", False):
            return
        try:
            with (self.root / "session.jsonl").open("a") as out:
                out.write(json.dumps(dict(time=time.time(), event=event, payload=payload), ensure_ascii=False) + "\n")
        except OSError as error:
            if not hasattr(self, "record_step") or isinstance(error, TimeoutError):
                raise
            self.trace_error = failure(error)
            self._log_disabled = True

    def track_groups(self):
        main = self.get(self.project(), "Group", ui_flows.label('트랙', 'Tracks', self.locale), depth=1)
        return self.get(main, "Group", ui_flows.label('트랙 헤더', 'Tracks header', self.locale)), self.get(main, "Group", ui_flows.label('트랙 콘텐츠', 'Tracks contents', self.locale))

    def rows(self):
        ht, ct = self.track_groups()
        return self.find(ht, "LayoutItem", depth=1), self.find(ct, "LayoutArea", depth=1)

    def inventory(self):
        rows, areas = self.rows()
        items = []
        for idx, r in enumerate(rows):
            group = areas[idx] if idx < len(areas) else None
            regs = self.find(group, "LayoutItem", depth=1) if group else []
            items.append(
                [
                    self.v(r, "Description"),
                    self.v(group, "Description") if group else None,
                    [self.v(e, "Description") for e in regs],
                ]
            )
        note("inventory", len(rows), len(areas), items)
        self.log("inventory", items)

    def mapping(self, check_all=True):
        rows, areas = self.rows()
        result = {}
        used = set()
        isolated = self.meta.get("isolated", ())
        helpers = []
        for a in areas:
            for e in self.find(a, "LayoutItem", depth=1):
                desc = self.v(e, "Description") or ""
                name = desc.split(",")[0].strip()
                ensure(
                    (name in self.meta["lanes"] or name in isolated) and name not in result,
                    "unrecognized or duplicate region " + name,
                )
                rd = self.v(a, "Description")
                matches = [
                    (i, r) for i, r in enumerate(rows) if self.v(r, "Description") == rd and i not in used
                ]
                if len(matches) > 1:
                    z = self.v(a, "Position")
                    h = self.v(a, "Size")
                    matches = [
                        (i, r)
                        for i, r in matches
                        if abs(
                            (self.v(r, "Position")["y"] + self.v(r, "Size")["h"] / 2) - (z["y"] + h["h"] / 2)
                        )
                        < 3
                    ]
                i, row = one(matches, "owned row " + name)
                ensure(self.v(self.get(row, "CheckBox", ui_flows.label('솔로', 'Solo', self.locale)), "Value") == 0, "solo active or not measured")
                used.add(i)
                if name in isolated:
                    ensure(self.header_muted(row, e, name), "helper_unmuted")
                    helpers.append((i, name))
                else:
                    result[name] = (row, e)
        ensure(helpers == list(enumerate(isolated, len(rows)-len(isolated))), "helper_isolation")
        if check_all:
            ensure(
                result.keys() == self.meta["lanes"].keys(),
                "incomplete lane coverage: " + str(list(result.keys())),
            )
        return result

    def export_bytes(self, label):
        self.trace("export", label=label)
        path = private(self.root / (label + ".mid"))
        ensure(not os.path.lexists(path), "existing export")
        self.menu("파일", "내보내기", "모든 MIDI 트랙을 MIDI 파일로…")
        self.panel(path, ui_flows.label('저장', 'Save', self.locale))
        time.sleep(0.5)
        self.project()
        self.trace("exported", label=label, sha256=sha(path))
        return data(path)

    def export(self, label):
        from . import midi

        _, report = midi.verify(self.score, self.export_bytes(label))
        self.log("export", report)
        return report

    def focus(self, lane):
        w = self.project()

        def radio():
            return self.get(self.mapping()[lane][0], "RadioButton", ui_flows.find("track_focus", self.locale)["title"])

        self.drive_toggle("track_focus", w, radio, 1)
        ensure(self.v(radio(), "Value") == 1, "focus " + lane)
        for name in self.mapping():
            if bool(self.v(self.mapping()[name][1], "Selected")) != (lane == name):
                self.set(lambda n=name: self.mapping()[n][1], lane == name, w, "Selected")
        ensure(
            all(bool(self.v(e, "Selected")) == (name == lane) for name, (r, e) in self.mapping().items()),
            "selection " + lane,
        )

    def inspector_mutes(self):
        from . import exchange
        values = {}
        for lane, title in self.titles.items():
            self.focus(lane)
            exchange.focus_ok(self, lane)
            details = list(exchange.deep(self, exchange.inspector(self)))
            labels = exchange.texts(self, details)
            ensure(lane in labels and title in labels, "wrong inspector")
            strip = one([e for e, role in details if role == "AXLayoutItem" and title in self.desc(e)],
                        "instrument strip")
            values[lane] = exchange.strip_muted(self, exchange.deep(self, strip))
        return values

    def header_muted(self, row, region, name):
        control = ui_flows.find("track_mute", self.locale)
        value = self.v(self.get(row, "CheckBox", control["title"]), "Value")
        description = self.v(region, "Description") or ""
        ensure(value in (0, 1) and description and (control["region"].casefold() in description.casefold()) == bool(value),
               "header / MIDI disagree " + name)
        return bool(value)

    def mute_state(self):
        return {k: self.header_muted(row, region, k) for k, (row, region) in self.mapping().items()}

    def set_mutes(self, targets):
        ensure(set(targets) == set(self.meta["lanes"]), "complete mute set")
        current = self.mute_state()
        for k, m in targets.items():
            if bool(m) == current[k]:
                continue
            def button(k=k):
                return self.get(self.mapping()[k][0], "CheckBox", ui_flows.find("track_mute", self.locale)["title"])

            ensure(bool(self.v(button(), "Value")) == current[k], "concurrent mute")
            def unchanged_neighbors():
                state = self.mute_state()
                ensure(all(state[n] == current[n] for n in current if n != k), "neighbor mute changed")

            self.drive_toggle("track_mute", self.project(), button, m, unchanged_neighbors)
            current[k] = bool(m)
            ensure(self.mute_state() == current, "unexpected mute change " + k)
        ensure(self.mute_state() == targets, "mute final")

    def select_all(self):
        w = self.project()
        group = self.get(w, "Toolbar", depth=1)
        def cycle():
            return self.get(group, "CheckBox", ident=ui_flows.find("cycle", self.locale)["identifier"])

        self.drive_toggle("cycle", w, cycle, 0)
        ensure(self.v(cycle(), "Value") == 0, "cycle active or missing")
        a = self.mapping()
        if not all(self.v(e, "Selected") for r, e in a.values()):
            for name, (r, e) in a.items():
                if not self.v(e, "Selected"):
                    self.set(lambda n=name: self.mapping()[n][1], True, w, "Selected")
        ensure(all(self.v(e, "Selected") for r, e in self.mapping().values()), "select all regions")

    def render_dialog(self):
        self.select_all()
        self.menu(*ui_flows.menu("bounce_project", self.locale))
        d = self.dialog(ident="_NS:1217")
        time.sleep(0.38)
        return d

    def advance_end(self, w, group, bar):
        """The segmented control takes a direction relative to its raw clock value."""
        sliders = self.find(group, "Slider", depth=1)
        ensure(len(sliders) == 4 and self.v(sliders[0], "Description") == "Segment 0",
               "ambiguous end bar")
        raw = self.v(sliders[0], "Value")
        ensure(type(raw) in (int, float) and 0 < raw < 1e20, "invalid end position")
        self.at(w)
        ensure(self.v(group, "Value").split() == [str(bar), "1", "1", "1"]
               and self.v(sliders[0], "Value") == raw, "end position changed")
        rc = self.write(self.reveal(sliders[0], w), "Value", 2 * raw)
        ensure(rc in (0, axb.AX_CANNOT_COMPLETE), "end bar write failed")
        time.sleep(.25)

    def render_bounds(self, w, end):
        def read_bounds():
            groups, positions = [], []
            for group in self.find(w, "Group", depth=1):
                value = self.v(group, "Value")
                if isinstance(value, str) and len(value.split()) == 4:
                    groups.append(group)
                    positions.append(value.split())
            return groups, positions

        groups, positions = read_bounds()
        start = ["1"] * 4
        # Logic may round the last partially occupied measure down.
        if positions == [start, [str(end - 1), "1", "1", "1"]] and end > 2:
            self.advance_end(w, groups[1], end - 1)
            _, positions = read_bounds()
        ensure(positions == [start, [str(end), "1", "1", "1"]],
               f"expected 1 to {end} observed {positions}")
        return positions

    def configure(self, w, mode, depth="24비트"):
        def e(role, key):
            return self.get(w, role, ident="_NS:" + key)

        table = self.get(w, "Table")
        destinations = {}
        for row in self.kids(table, "Rows"):
            flag = self.get(row, "CheckBox", ident="enable")
            name = self.v(flag, "Description")
            destinations[name] = self.v(flag, "Value")
            if name == ui_flows.label('비압축', 'Uncompressed', self.locale):
                ensure(self.v(row, "Selected"), "no PCM panel")
        ensure(
            destinations == {ui_flows.label('비압축', 'Uncompressed', self.locale): 1, "MP3": 0, "M4A": 0, ui_flows.label('CD/DVD에 굽기', 'Burn to CD / DVD', self.locale): 0},
            "destinations " + str(destinations),
        )
        for k, x in {"911": 0, "731": 0, "739": 0, "277": 0, "30": 0, "44": 1}.items():
            ensure(self.v(e("CheckBox", k), "Value") == x, "bounce option " + k)
        end = self.meta["clock"].get("bars", self.meta["clock"]["endtick"] // 3840) + 1
        positions = self.render_bounds(w, end)
        labels = depth_labels(self.locale)
        depths = {key: labels[key] for key in DEPTHS}
        required = {
            "773": "WAVE",
            "812": depths[depth],
            "837": ui_flows.label('44.1kHz', '44.1 kHz', self.locale),
            "894": ui_flows.label('인터리브', 'Interleaved', self.locale),
            "746": ui_flows.label('없음', 'None', self.locale),
            "295": ui_flows.label('오프라인', 'Offline', self.locale),
            "710": ui_flows.label('끔', 'Off', self.locale),
        }
        actual = {k: self.v(e("PopUpButton", k), "Value") for k in required}
        if mode == "range":
            self.log("range only", dict(options=actual, region=positions))
            note("observed bounce interval", positions, actual)
            return
        if mode == "verify":
            ensure(actual == self.output, "output restore failed " + str(actual))
            return
        if self.output is None:
            ensure(
                mode == "render" and all(isinstance(z, str) and z for z in actual.values()),
                "output not readable",
            )
            # The bit depth is chosen per bounce (24-bit, or float for bounces that may clip); both are ours, so the
            # journal records the allowed set, not one op's choice (22:29 settings_version_changed between ops).
            self.output = self.preferences.remember("output", actual, dict(required, **{"812": sorted(depths.values())}))
            self.log("bounce before", actual)
        want = required if mode == "render" else self.output
        for k, val in want.items():
            ensure(actual[k] in (self.output[k], required[k], *(depths.values() if k == "812" else ())), "output changed " + k)
            self.popup(w, e("PopUpButton", k), val)
        ensure(all(self.v(e("PopUpButton", k), "Value") == val for k, val in want.items()), "PCM contract")
        self.log("format", dict(options=want, region=positions))

    def bounce(self, name, mode="render", depth="24비트"):
        """depth: "24비트" (PCM_24) or "32비트 부동소수" (FLOAT, for bounces that may exceed full scale)."""
        ensure(depth in DEPTHS, "bit depth " + depth)
        check_lock()
        locale = getattr(self, "locale", UI.locale)
        path = private(self.root / (name + ".wav"))
        ensure(not path.exists(), "occupied render")
        before = self.mute_state()
        verify = getattr(self, "verify_bounce_mutes", False) and mode == "render"
        if verify:
            ensure(self.inspector_mutes() == before == self.mute_state(), "mute_unconfirmed")
        note("render request", name, [k for k, v in before.items() if not v])
        start = time.time()
        w = self.render_dialog()
        try:
            self.configure(w, mode, depth)
        except BaseException:
            self.press(self.get(w, "Button", ui_flows.label('취소', 'Cancel', locale)), w, closes=True)
            wait(self.in_project, "bounce dialog closed")
            raise
        self.press(self.get(w, "Button", ui_flows.label('확인', 'OK', locale)), w, closes=True)
        self.log("request", dict(name=name, mutes=before, mode=mode))
        self.output_committed = True
        self.depth = depth if mode == "render" else self.output["812"]
        if mode != "render" and locale != "ko-KR":
            originals = {label: key for key, label in depth_labels(locale).items()}
            self.depth = originals[self.depth]
        self.panel(path, ui_flows.find("bounce_project", locale)["panel_caption"])
        # Read with the depth Logic actually wrote: a restore bounce writes the original output depth (22:51: a
        # float-size wait on a 24-bit reset file ran to its 740 s timeout, twice).
        result = self.read_render(name, before, start, mode, self.depth)
        if verify:
            ensure(self.inspector_mutes() == before == self.mute_state(), "bounce_unverified")
        return result

    def read_render(self, name, before, start, mode="render", depth="24비트"):
        import soundfile as sf
        import numpy as np

        path = private(self.root / (name + ".wav"))
        expected = round(self.meta["clock"]["end"] * 44100)
        wait(
            lambda: path.stat().st_size >= max(30, (expected - 100) * FRAME_BYTES[depth]),
            "writing PCM",
            max(150, self.meta["clock"]["end"] * 3),
            0.45,
        )
        wait(self.in_project, "render return", 80)
        time.sleep(0.55)
        size = path.stat().st_size
        m = sf.info(path)
        peak = 0.0
        eng = 0
        rails = 0
        for x in sf.blocks(str(path), blocksize=65536, dtype="float64"):
            peak = max(peak, np.abs(x).max())
            eng += np.sum(x * x)
            rails += np.count_nonzero((x >= 1 - 2**-23) | (x <= -1))
        result = dict(
            name=name,
            seconds=round(time.time() - start, 2),
            frames=m.frames,
            expected=expected,
            peak=float(peak),
            rails=int(rails),
            rms=float((eng / (m.frames * 2)) ** 0.5),
            subtype=m.subtype,
            channels=m.channels,
            rate=m.samplerate,
            sha256=sha(path),
            mutes=before,
        )
        self.log("bounce", result)
        note(
            "render",
            name,
            "frames",
            m.frames,
            expected,
            "peak",
            round(float(peak), 6),
            "rails",
            rails,
            "sec",
            result["seconds"],
        )
        ensure(
            m.channels == 2
            and m.format.startswith("WAV")
            and m.samplerate == 44100
            and (m.subtype.startswith("PCM_") or m.subtype == "FLOAT")
            and path.stat().st_size == size,
            "format mismatch",
        )
        if mode == "render":
            ensure(
                abs(m.frames - expected) <= max(7, len(self.meta["clock"]["tempi"]) * 2)
                and m.subtype == DEPTHS[depth][0],
                "unverified frames",
            )
            ensure(before == self.mute_state(), "mutes changed")
        return result

    def restore_output(self):
        if self.output:
            if getattr(self, "output_committed", False) and (
                self.output["295"] != ui_flows.label('오프라인', 'Offline', self.locale) or self.output["710"] != ui_flows.label('끔', 'Off', self.locale)
                or getattr(self, "depth", "24비트") != self.output["812"]
            ):
                self.bounce("reset-" + str(time.time_ns()), "restore")
            w = self.render_dialog()
            try:
                self.configure(w, "verify")
            finally:
                self.press(self.get(w, "Button", ui_flows.label('취소', 'Cancel', self.locale)), w, closes=True)
                wait(self.in_project, "restore dialog closed")
            self.preferences.clear("output", self.output)
            self.output = None
            self.output_committed = False
            self.log("output restored", True)
            note("output restored")


# Bounce bit-depth popup value (Logic 13 Bounce.strings 23 / 300763) -> (soundfile subtype, bytes per stereo frame).
DEPTHS = {"24비트": ("PCM_24", 6), "32비트 부동소수": ("FLOAT", 8)}
# What a file may have when a bounce puts the user's own setting back.
FRAME_BYTES = {"8비트": 2, "16비트": 4, **{name: size for name, (_, size) in DEPTHS.items()}}


def front(pid, attempts=10):
    """Re-activate Logic if another app took the foreground (bounded ~5 s); False if it stays behind."""
    from AppKit import NSRunningApplication, NSWorkspace
    import time
    for _ in range(attempts):
        f = NSWorkspace.sharedWorkspace().frontmostApplication()
        if f and f.processIdentifier() == pid:
            return True
        app = NSRunningApplication.runningApplicationWithProcessIdentifier_(pid)
        if app is None:
            return False
        app.activateWithOptions_(0)
        time.sleep(.5)
    return False
