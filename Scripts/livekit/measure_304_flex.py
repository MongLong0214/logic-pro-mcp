#!/usr/bin/env python3
"""#304 Flex & Follow discovery. Same lock, English fixtures and arguments as measure_304_modes."""
import re
import time

from measure_304_modes import Measure, attempt, emit, flex, label, main, require


class Flex(Measure):
    def inspector(self):
        # On the scrolling inspector the Track title is a sibling of
        # Region. Its General disclosure must never be borrowed.
        nodes = super().inspector()
        for i, (element, _) in enumerate(nodes):
            if (self.get(element, "AXRole") == "AXButton" and
                    str(self.get(element, "AXDescription")).startswith("Track, ")):
                return nodes[:i]
        return nodes

    def section(self, name):
        nodes = self.inspector()
        buttons = [e for e, _ in nodes if self.get(e, "AXRole") == "AXButton"
                   and self.get(e, "AXDescription") == name]
        if len(buttons) != 1:
            emit("headings", name=name, rows=[self.describe(e) for e, _ in nodes])
        button, = buttons
        if name == "Region":
            return button, any(self.get(e, "AXRole") == "AXButton" and
                               self.get(e, "AXDescription") == "General" for e, _ in nodes)
        siblings = list(self.ax.children(self.get(button, "AXParent")))
        following = [e for e in siblings[siblings.index(button)+1:]
                     if self.get(e, "AXRole") != "AXStaticText"]
        grouped = bool(following and self.get(following[0], "AXRole") == "AXGroup")
        state = self.get(button, "AXValue")
        # A row can also be a direct control instead of an AXGroup.
        return button, state == "Expanded" if state in ("Expanded", "Collapsed") else grouped

    def toggle(self, name, expand):
        self.guard()
        if name == "Inspector":
            button = self.pane("inspector", self.tracks)
            opened = self.inside(9, "AXGroup", "mixerInspectorContext") is not None
        else:
            button, opened = self.section(name)
        if opened == expand:
            return
        if expand:
            self.borrowed.append(name)
        status = self.ax.perform(button, "AXPress")
        for _ in range(20):
            time.sleep(.1)
            now = (self.inside(9, "AXGroup", "mixerInspectorContext") is not None
                   if name == "Inspector" else self.section(name)[1])
            if now == expand:
                break
        emit("disclosure", name=name, requested=expand, opened=now, status=status)
        require(now == expand, ("disclosure", name))

    def expand(self):
        for name in ("Inspector", "Region", "General"):
            self.toggle(name, True)

    def run_copy(self, fixture, name, fn):
        def run():
            self.borrowed = []
            try:
                fn()
            finally:
                for section in reversed(self.borrowed):
                    attempt("restore_" + section, lambda: self.toggle(section, False))
        super().run_copy(fixture, name, run)

    def audio(self):
        region, = [e for e in self.regions(self.tracks) if self.get(e, "AXDescription") == "v030-tone2"]
        self.lane = self.get(self.get(region, "AXParent"), "AXDescription")
        require(self.lane and "audio region" in self.get(region, "AXHelp").lower(), "audio target")
        self.select([self.audio_indices()[0]])
        self.expand()
        emit("single", inspector=[self.describe(e) for e, _ in self.inspector()])
        if self.audio_indices()[1] is None:
            attempt("duplicate", self.duplicate)
        self.select([self.audio_indices()[0]])
        self.expand()
        if self.audio_indices()[1] is None:
            emit("mixed", error="second audio region unavailable")
        else:
            self.select([self.audio_indices()[1]])
            attempt("peer_before", lambda: emit("peer_before", value=self.menu("flex")[0]))
            self.select([self.audio_indices()[0]])
        self.trials("flex")

    def mixed(self, changed):
        super().mixed(changed)
        attempt("mixed_menu", lambda: self.menu("flex", dump=True))
        return True

    def midi(self):
        super().midi()
        attempt("midi_menu", lambda: self.menu("flex", dump=True))

    def observe(self, surface, choice, start):
        # Record observations, including the duration of the AXPress call itself.
        def ms():
            return round((time.monotonic() - start) * 1000)
        emit("press_returned", choice=choice, elapsed_ms=ms())
        quiet = None
        first_value = None
        seen_progress = seen_dialog = False
        while True:
            dialogs = self.dialogs()
            seen_dialog |= bool(dialogs)
            dialog_rows = [[self.describe(e) for e, _ in self.ax.walk(w, 6)] for w in dialogs]
            emit("dialogs", choice=choice, elapsed_ms=ms(), windows=dialog_rows)
            rows = [self.describe(e) for e, _ in self.inspector()] if not dialogs else []
            if first_value is None and any(flex(r) and choice in label(r) for r in rows):
                first_value = ms()
            controls = [r for r in rows if "flex" in label(r).lower()]
            for w in self.windows():
                for e, _ in self.ax.walk(w, 12):
                    role = self.get(e, "AXRole")
                    if role in ("AXProgressIndicator", "AXWindow") or (
                            role == "AXStaticText" and re.search(r"analy[sz]|detecting", str(self.get(e, "AXValue")), re.I)):
                        rows.append(self.describe(e))
            progress = [r for r in rows if r["AXRole"] == "AXProgressIndicator"
                        or re.search(r"analy[sz]|detecting", label(r), re.I)]
            seen_progress |= bool(progress)
            emit("sample", choice=choice, elapsed_ms=ms(), progress=progress, flex=controls)
            for w in dialogs:
                if w not in self.dialogs():
                    continue
                self.guard()
                if not any(self.get(e, "AXRole") == "AXProgressIndicator" for e, _ in self.ax.walk(w, 6)):
                    self.dismiss(w)
            if dialogs or progress:
                quiet = None
            elif quiet is None:
                quiet = ms()
            elif ms() - quiet >= 1500:
                break
            if ms() >= 15000:
                break
            time.sleep(.1)
        emit("observation_end", choice=choice, elapsed_ms=ms(), quiet_since_ms=quiet,
             first_choice_text_ms=first_value, progress_observed=seen_progress, dialog_observed=seen_dialog)
        require(not self.dialogs(), "dialog remains")


if __name__ == "__main__":
    main(Flex)
