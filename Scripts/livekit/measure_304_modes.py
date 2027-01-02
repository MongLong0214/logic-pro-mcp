#!/usr/bin/env python3
"""#304 discovery under LIVE.lock, English Logic 13.0.1, no open documents.
Use a fresh --out. --binary is accepted for livekit compatibility. No server.
"""
import argparse
import json
import os
from pathlib import Path
import re
import shutil
import signal
import subprocess
import time
import traceback

from probe_304 import owned, read, require
from probe_305 import audio_source, foreground_tracks
from probe_1516 import display_candidates
from recipe_runner import FIXTURE, Live


def emit(point, **data):
    print(json.dumps(dict(point=point, **data), ensure_ascii=False, default=str), flush=True)


def attempt(point, fn):
    try:
        return fn()
    except TimeoutError:
        raise
    except Exception as exc:
        emit(point, error=repr(exc), line=traceback.extract_tb(exc.__traceback__)[-1].lineno)
        return None


def mode(text):
    match = re.match(r"(?i)^\s*(keep|adapt|auto(?:matic)?)\b", str(text))
    return match[1].lower().replace("automatic", "auto") if match else None


def label(row):
    return " ".join(str(row.get(k) or "") for k in ("AXDescription", "AXTitle", "AXValue"))


def flex(row):
    return bool(re.search(r"flex\s*(?:&|and)\s*(?:follow|smart tempo)", label(row), re.I))


def control(rows, surface):
    candidates = [r for r in rows if r["AXRole"] in
                  ("AXButton", "AXMenuButton", "AXPopUpButton", "AXComboBox")]
    if surface == "bar":
        return [r for r in candidates if "project tempo" in (label(r) + str(r["AXHelp"])).lower()]
    if surface == "settings":
        def matches(r):
            return "project tempo mode" in label(r).lower()
    else:
        matches = flex
    direct = [r for r in candidates if matches(r)]
    if len(direct) == 1:
        return direct
    if surface == "settings":
        named = [r for r in candidates if mode(r["AXValue"]) or mode(r["AXTitle"])]
        if len(named) == 1:
            return named
    if direct:
        return [r for r in direct if r["AXValue"] or ", " in str(r["AXDescription"])]
    # Some rows expose a static label and an unnamed popup to its right.
    def same_line(a, b):
        return a and b and b[0] >= a[0] and abs(a[1]+a[3]/2-b[1]-b[3]/2) < 6
    return [r for r in candidates if any(matches(t) and same_line(t["frame"], r["frame"]) for t in rows)]


def current(row, items):
    marked = [i["AXTitle"] for i in items if str(i["AXMenuItemMarkChar"] or "").strip()]
    if len(marked) == 1:
        return marked[0]
    modes = [title for title in marked if mode(title)]
    if len(modes) == 1:
        return modes[0]
    values = [row[k] for k in ("AXValue", "AXTitle", "AXValueDescription")]
    values.extend(re.split(r"[:,]\s*", str(row["AXDescription"]), maxsplit=1)[-1:])
    hits = [i["AXTitle"] for i in items if i["AXTitle"] and any(
        str(v).strip().casefold() == i["AXTitle"].strip().casefold() or
        (mode(v) and mode(v) == mode(i["AXTitle"])) for v in values)]
    return hits[0] if len(hits) == 1 else None


class Measure(Live):
    settings = tempo = None

    def windows(self):
        return list(self.get(self.root, "AXWindows") or [])

    def guard(self):
        require(owned(self, self.tracks) and self.front() == self.L.LOGIC_BUNDLE
                and self.tracks in self.windows(), "lost foreground fixture")

    def describe(self, e):
        keys = ("AXRole", "AXSubrole", "AXIdentifier", "AXDescription", "AXTitle",
                "AXValue", "AXValueDescription", "AXHelp", "AXEnabled", "AXSelected")
        return dict({k: self.get(e, k) for k in keys}, frame=self.ax.frame(e))

    def menu_path(self, *path):
        self.guard()
        menu = self.get(self.root, "AXMenuBar")
        for title in path:
            items = self.ax.children(menu)
            hits = [e for e in items if str(self.get(e, "AXTitle")).rstrip("….") == title]
            require(len(hits) == 1, (title, [self.get(e, "AXTitle") for e in items]))
            item, = hits
            if title != path[-1]:
                menu, = [e for e in self.ax.children(item) if self.get(e, "AXRole") == "AXMenu"]
        require(self.get(item, "AXEnabled"), path)
        emit("menu_path", path=path, status=self.ax.perform(item, "AXPress"))
        time.sleep(1)

    def open_list(self):
        old = self.windows()
        self.press_menu(["editMenuBar", "tempoMenuItem", "showTempoListMenuItem"])
        time.sleep(1)
        self.tempo, = [w for w in self.windows() if w not in old and owned(self, w)]
        emit("tempo_list", events=read(self, self.tempo))

    def inspector(self):
        pane = self.inside(9, "AXGroup", "mixerInspectorContext")
        require(pane is not None, "Inspector absent")
        box, = [e for e in self.ax.children(pane) if self.get(e, "AXRole") == "AXList"]
        for group in self.ax.children(box):
            for header in self.ax.children(group):
                if self.get(header, "AXRole") != "AXGroup":
                    continue
                nodes = list(self.ax.walk(header, 8))
                if any(self.get(e, "AXDescription") == "Region" for e, _ in nodes):
                    return nodes
        raise RuntimeError("Region section absent")

    def expand(self):
        if self.inside(9, "AXGroup", "mixerInspectorContext") is None:
            self.ax.perform(self.pane("inspector", self.tracks), "AXPress")
            time.sleep(.6)
        for name in ("Region", "More"):
            for e, _ in self.inspector():
                if self.get(e, "AXRole") == "AXButton" and self.get(e, "AXDescription") == name:
                    if self.get(e, "AXValue") == "Collapsed" or self.get(e, "AXHelp") == "Activate to expand":
                        self.ax.perform(e, "AXPress")
                        time.sleep(.5)
                    break

    def nodes(self, surface):
        if surface == "settings":
            return list(self.ax.walk(self.settings, 12))
        if surface == "bar":
            return [(e, depth) for bar, _ in self.ax.walk(self.tracks, 3)
                    if self.get(bar, "AXRole") == "AXToolbar"
                    for e, depth in self.ax.walk(bar, 8)]
        return self.inspector()

    def find(self, surface, dump=False):
        nodes = self.nodes(surface)
        rows = [dict(self.describe(e), depth=d, index=i) for i, (e, d) in enumerate(nodes)]
        hits = control(rows, surface)
        if dump or len(hits) != 1:
            emit(surface, tree=rows, candidates=hits, windows=[self.get(w, "AXTitle") for w in self.windows()])
        require(len(hits) == 1, (surface, len(hits)))
        row, = hits
        return nodes[row["index"]][0], row

    def popup(self, button):
        for action in ("AXPress", "AXShowMenu"):
            status = self.ax.perform(button, action)
            time.sleep(.25)
            menus = []
            focus = self.get(self.root, "AXFocusedUIElement")
            for _ in range(5):
                if focus is None:
                    break
                if self.get(focus, "AXRole") == "AXMenu":
                    menus.append(focus)
                    break
                focus = self.get(focus, "AXParent")
            for parent in (button, self.root, self.settings or self.tracks):
                for e in self.ax.children(parent):
                    if self.get(e, "AXRole") == "AXMenu" and e not in menus:
                        menus.append(e)
            if not menus and self.popup_windows():
                for offset in (5, 20, -15, 40):
                    menus = display_candidates(self, button, offset)
                    if menus:
                        break
            if menus:
                menu, = menus
                return menu
            emit("popup_missing", action=action, status=status, button=self.describe(button))
            require(not self.popup_windows(), "unresolved popup")
        raise RuntimeError("no AXMenu")

    def menu(self, surface, choose=None, dump=False):
        self.guard()
        button, row = self.find(surface, dump)
        require(not self.popup_windows(), "popup already open")
        menu = None
        pressed = False
        try:
            menu = self.popup(button)
            children = self.ax.children(menu)
            items = [dict(self.describe(e), AXMenuItemMarkChar=self.get(e, "AXMenuItemMarkChar"),
                          submenu=any(self.get(c, "AXRole") == "AXMenu" for c in self.ax.children(e)))
                     for e in children]
            value = current(row, items)
            emit("menu", surface=surface, control=row, entries=items, current=value, choose=choose)
            if choose is not None:
                target, = [e for e, item in zip(children, items) if item["AXTitle"] == choose
                           and item["AXRole"] == "AXMenuItem" and item["AXEnabled"] and not item["submenu"]]
                self.guard()
                start = time.monotonic()
                status = self.ax.perform(target, "AXPress")
                pressed = True
                emit("press", surface=surface, choice=choose, status=status)
                self.observe(surface, choose, start)
            return value, items
        finally:
            if menu is not None and (not pressed or self.popup_windows()):
                self.ax.perform(menu, "AXCancel")
                time.sleep(.25)
            popups = self.popup_windows()
            if popups and self.popup_escape_allowed(popups[0][1]) and self.popup_windows() == popups:
                import Quartz
                for down in (True, False):
                    Quartz.CGEventPostToPid(popups[0][1], Quartz.CGEventCreateKeyboardEvent(None, 53, down))
                time.sleep(.3)

    def dialogs(self):
        result = []
        for w in self.windows():
            if w != self.settings and (self.get(w, "AXModal") or
                    self.get(w, "AXSubrole") in ("AXDialog", "AXSystemDialog")):
                result.append(w)
            result.extend(self.get(w, "AXSheets") or [])
            for child in self.ax.children(w):
                if self.get(child, "AXRole") == "AXSheet" and child not in result:
                    result.append(child)
        return result

    def snapshot(self, surface, choice, phase, start):
        elapsed = round((time.monotonic()-start)*1000)
        events = attempt("events", lambda: read(self, self.tempo)) if self.tempo is not None else None
        regions = [dict(self.describe(e), lane=self.get(self.get(e, "AXParent"), "AXDescription"))
                   for e in self.regions(self.tracks)]
        emit(phase, surface=surface, choice=choice, elapsed_ms=elapsed, events=events, regions=regions,
             dialogs=[self.overlay_text(w) for w in self.dialogs()])
        if phase == "settled" and surface != "flex":
            attempt("region_after_mode", lambda: emit("region_after_mode", choice=choice,
                    inspector=[self.describe(e) for e, _ in self.inspector()]))

    def observe(self, surface, choice, start):
        attempt("immediate", lambda: self.snapshot(surface, choice, "immediate", start))
        for _ in range(15):
            time.sleep(.1)
            dialogs = self.dialogs()
            if dialogs:
                for w in dialogs:
                    emit("dialog", choice=choice, tree=[self.describe(e) for e, _ in self.ax.walk(w, 6)])
                    self.guard()
                    ok = [e for e, _ in self.ax.walk(w, 6) if self.get(e, "AXRole") == "AXButton"
                          and self.get(e, "AXTitle") == "OK"]
                    if len(ok) == 1 and self.get(w, "AXCancelButton") is None:
                        self.ax.perform(ok[0], "AXPress")
                    else:
                        self.dismiss(w)
                time.sleep(.4)
                require(not self.dialogs(), "dialog remains")
                break
        attempt("settled", lambda: self.snapshot(surface, choice, "settled", start))

    def readback(self, surface):
        # Analysis can temporarily replace or disable the inspector control.
        end = time.monotonic() + (10 if surface == "flex" else 2)
        while True:
            try:
                value, _ = self.menu(surface)
                if value is not None or time.monotonic() >= end:
                    return value
            except (ValueError, RuntimeError) as exc:
                if time.monotonic() >= end or self.dialogs() or self.popup_windows():
                    raise
                emit("readback_retry", surface=surface, reason=str(exc))
            time.sleep(.5)

    def select(self, indices):
        self.guard()
        regions = self.regions(self.tracks)
        for selected in (False, True):
            for i, e in enumerate(regions):
                if (i in indices) == selected and bool(self.get(e, "AXSelected")) != selected:
                    self.ax.set(e, "AXSelected", selected)
        time.sleep(.5)
        actual = self.regions(self.tracks)
        flags = [self.get(e, "AXSelected") for e in actual]
        emit("selection", requested=indices, flags=flags, regions=self.region_details(actual))
        require(len(actual) == len(regions) and flags == [i in indices for i in range(len(actual))],
                "selection mismatch")

    def audio_indices(self):
        regions = self.regions(self.tracks)
        target, = [i for i, e in enumerate(regions) if self.get(e, "AXDescription") == "v030-tone2"
                   and self.get(self.get(e, "AXParent"), "AXDescription") == self.lane]
        peers = [i for i, e in enumerate(regions) if i != target
                 and "audio region" in str(self.get(e, "AXHelp")).lower()]
        return target, next(iter(peers), None)

    def duplicate(self):
        foreground_tracks(self, self.tracks)
        lane = self.lane
        headers = self.headers(self.tracks)
        index, = [i for i, h in enumerate(headers) if lane and self.get(h, "AXDescription") == lane]
        if self.read_tracks_selected() != [index]:
            self.ax.set(self.get(headers[index], "AXParent"), "AXSelectedChildren", [headers[index]])
            time.sleep(.5)
        if self.read_tracks_selected() != [index]:
            # AXSelectedChildren can succeed without selecting the header (probe_305).
            import objc
            import Quartz
            from Foundation import NSBundle
            api = {}
            objc.loadBundleFunctions(NSBundle.bundleWithPath_(self.L.HISERVICES), api,
                                     [("AXUIElementCopyElementAtPosition", b"i@ffo^@")])
            header = headers[index]
            x, y, w, h = self.ax.frame(header)
            self.guard()
            for u, v in ((.65, .25), (.8, .5), (.45, .25), (.65, .75)):
                point = (x+w*u, y+h*v)
                if api["AXUIElementCopyElementAtPosition"](self.root, *point, None) == (0, header):
                    for kind in (Quartz.kCGEventLeftMouseDown, Quartz.kCGEventLeftMouseUp):
                        event = Quartz.CGEventCreateMouseEvent(None, kind, point, Quartz.kCGMouseButtonLeft)
                        Quartz.CGEventPost(Quartz.kCGHIDEventTap, event)
                    time.sleep(.6)
                    break
        require(self.read_tracks_selected() == [index], "audio header not selected")
        self.menu_path("Track", "Other", "New Track With Duplicate Settings and Content")
        pair = self.regions(self.tracks)
        emit("duplicate", regions=self.region_details(pair))
        require(self.audio_indices()[1] is not None, "need two audio regions")

    def mixed(self, changed):
        self.select([self.audio_indices()[1]])
        peer = self.readback("flex")
        require(peer and changed and peer != changed, ("no contrast", changed, peer))
        self.select(list(self.audio_indices()))
        rows = [dict(self.describe(e), depth=d) for e, d in self.inspector()]
        emit("mixed", single_values=[changed, peer], inspector=rows, candidates=control(rows, "flex"))
        return True

    def trials(self, surface):
        original, items = self.menu(surface, dump=True)
        choices = [i["AXTitle"] for i in items if i["AXRole"] == "AXMenuItem" and i["AXEnabled"]
                   and i["AXTitle"] and not i["submenu"] and (surface == "flex" or mode(i["AXTitle"]))]
        require(original in choices, ("cannot establish inverse", original, choices))
        pair = surface == "flex" and self.audio_indices()[1] is not None
        mixed = False
        for choice in choices:
            if choice == original:
                continue
            self.snapshot(surface, choice, "before", time.monotonic())
            try:
                self.menu(surface, choice)
                changed = self.readback(surface)
                emit("readback", surface=surface, choice=choice, observed=changed)
                if surface == "settings":
                    attempt("bar_with_settings", lambda: emit("bar_with_settings", control=self.find("bar")[1]))
                if pair and not mixed and changed == choice:
                    mixed = attempt("mixed", lambda: self.mixed(changed))
            finally:
                if surface == "flex":
                    self.select([self.audio_indices()[0]])
                observed = self.readback(surface)
                if observed != original:
                    self.menu(surface, original)
                restored = self.readback(surface)
                emit("restore", surface=surface, choice=choice, expected=original, observed=restored)
                require(restored == original, "inverse unconfirmed")
        if pair:
            self.select([self.audio_indices()[1]])
            emit("peer_after", value=self.menu("flex")[0])
            self.select([self.audio_indices()[0]])

    def page(self):
        foreground_tracks(self, self.tracks)
        old = self.windows()
        self.menu_path("File", "Project Settings", "Smart Tempo")
        new = [w for w in self.windows() if w not in old and self.get(w, "AXRole") == "AXWindow"]
        emit("settings_windows", opened=[self.describe(w) for w in new])
        self.settings, = new
        try:
            self.trials("settings")
        finally:
            self.guard()
            self.ax.perform(self.get(self.settings, "AXCloseButton"), "AXPress")
            time.sleep(.5)
            require(self.settings not in self.windows(), "settings still open")
            self.settings = None

    def audio(self):
        region, = [e for e in self.regions(self.tracks) if self.get(e, "AXDescription") == "v030-tone2"]
        self.lane = self.get(self.get(region, "AXParent"), "AXDescription")
        require(self.lane and "audio region" in self.get(region, "AXHelp").lower(), self.region_details([region]))
        self.select([self.audio_indices()[0]])
        attempt("inspector_before_modes", self.expand)
        attempt("region_before_modes", lambda: emit("region_before_modes",
                inspector=[self.describe(e) for e, _ in self.inspector()]))
        attempt("tempo_list", self.open_list)
        foreground_tracks(self, self.tracks)
        attempt("bar", lambda: self.trials("bar"))
        attempt("settings", self.page)
        require(self.settings is None, "settings not closed")
        foreground_tracks(self, self.tracks)
        attempt("bar_after_close", lambda: self.menu("bar", dump=True))
        self.expand()
        attempt("single_audio", lambda: self.menu("flex", dump=True))
        if self.audio_indices()[1] is None:
            attempt("duplicate", self.duplicate)
        self.select([self.audio_indices()[0]])
        self.expand()
        self.trials("flex")

    def midi(self):
        i, = [i for i, e in enumerate(self.regions(self.tracks))
              if self.L.matches(self.get(e, "AXHelp"), "regionKindMidi")]
        self.select([i])
        self.expand()
        rows = [dict(self.describe(e), depth=d) for e, d in self.inspector()]
        emit("midi", inspector=rows, candidates=control(rows, "flex"))

    def run_copy(self, fixture, name, fn):
        require(not self.read_logic_running() or self.read_document_count() == 0, "open documents")
        self.copy = self.out / (name + ".logicx")
        self.pinned_document = str(self.copy)
        shutil.copytree(fixture, self.copy)
        try:
            subprocess.run(["open", "-b", self.L.LOGIC_BUNDLE, str(self.copy)], check=True, timeout=30)
            self.bring(self.L.LOGIC_BUNDLE)
            self.ready()
            self.root = self.app()
            self.tracks = self.window()
            locale = self.locale()
            version = self.osa("get version")
            emit(name, locale=locale, version=version, regions=self.read_regions())
            require(locale == "en-US" and self.read_document_count() == 1 and owned(self, self.tracks),
                    "need sole English fixture")
            foreground_tracks(self, self.tracks)
            fn()
        finally:
            signal.alarm(45)
            try:
                if self.read_logic_running() and self.read_document_count():
                    require(self.osa("get path of every document").rstrip("/") == str(self.copy), "lost ownership")
                    self.osa(f'close (every document whose path is {json.dumps(str(self.copy))}) saving no')
                    time.sleep(2)
                    require(self.read_document_count() == 0, "copy still open")
                emit("closed", project=name, saving=False)
                shutil.rmtree(self.copy)
            finally:
                signal.alarm(0)


def audio_fixture():
    default = Path.home() / ".hermes/cache/logic-cto/train-e-live/fixture/FlexPitch.logicx"
    return Path(os.environ.get("FLEX_305_FIXTURE", default)).resolve()


def main(measure=Measure):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--binary", type=Path)
    parser.add_argument("--out", required=True, type=Path)
    args = parser.parse_args()
    audio = audio_fixture()
    out = args.out.resolve()
    require(all(p not in (out, *out.parents) for p in (audio, FIXTURE.resolve())), "output inside fixture")
    out.mkdir(parents=True, exist_ok=True)
    require(not any(out.iterdir()), "use empty output directory")
    it = measure(args.binary, out, False)

    def stop(*_):
        raise TimeoutError("measurement deadline")

    signal.signal(signal.SIGALRM, stop)
    try:
        for fixture, name, fn, limit in [(audio, "Modes304", it.audio, 400), (FIXTURE, "Midi304", it.midi, 90)]:
            signal.alarm(limit)
            try:
                if fixture == audio:
                    audio_source(audio)
                it.run_copy(fixture, name, fn)
            except Exception as exc:
                emit(name, error=repr(exc), line=traceback.extract_tb(exc.__traceback__)[-1].lineno)
            finally:
                signal.alarm(0)
    finally:
        it.record.close()


if __name__ == "__main__":
    main()
