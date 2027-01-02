#!/usr/bin/env python3
"""#304: what the Region inspector of Logic 13 has in place of Flex & Follow: the Flex checkbox, and what the "More" of the General section holds. Same lock, fixtures and arguments as measure_304_modes."""
import time

from measure_304_flex import Flex
from measure_304_modes import attempt, emit, main, require


class Region(Flex):
    def rows(self):
        return [(e, self.describe(e)) for e, _ in self.inspector()]

    def more(self):
        """The first "More" behind the General heading and before the next section."""
        names = [(e, self.get(e, "AXRole"), self.get(e, "AXDescription")) for e, _ in self.inspector()]
        start = next(i for i, (_, role, name) in enumerate(names) if role == "AXButton" and name == "General")
        end = next(i for i, (_, role, name) in enumerate(names) if role == "AXButton" and name == "Quantize")
        found = [e for e, role, name in names[start:end] if role == "AXButton" and name == "More"]
        require(len(found) == 1, ("More", len(found)))
        return found[0]

    def open_more(self, wanted):
        button = self.more()
        if (self.get(button, "AXValue") == "Expanded") != wanted:
            self.guard()
            emit("more", wanted=wanted, status=self.ax.perform(button, "AXPress"))
            time.sleep(.8)

    def entries(self, stage):
        """Every pop-up of the section with its menu; each is opened and cancelled."""
        before = [self.describe(e) for e, _ in self.inspector()]
        emit("rows", stage=stage, inspector=before)
        for e, row in self.rows():
            text = str(row.get("AXDescription") or row.get("AXTitle") or "")
            if row["AXRole"] not in ("AXButton", "AXPopUpButton", "AXMenuButton") or "tempo" not in (text + str(row.get("AXValue"))).lower():
                continue
            self.guard()
            menu = self.popup(e)
            emit("entries", stage=stage, control=row, items=[self.describe(c) for c in self.ax.children(menu)])
            self.ax.perform(menu, "AXCancel")
            time.sleep(.4)

    def flex_box(self):
        found = [e for e, _ in self.inspector() if self.get(e, "AXRole") == "AXCheckBox" and self.get(e, "AXDescription") == "Flex"]
        require(len(found) == 1, ("Flex", len(found)))
        return found[0]

    def audio(self):
        region, = [e for e in self.regions(self.tracks) if self.get(e, "AXDescription") == "v030-tone2"]
        self.lane = self.get(self.get(region, "AXParent"), "AXDescription")
        for index in (0, 1):
            self.select([self.audio_indices()[index]])
            self.expand()
            attempt("open_more", lambda: self.open_more(True))
            attempt("entries", lambda: self.entries(f"audio{index}"))
        self.select([self.audio_indices()[0]])
        for turn in range(2):
            box = self.flex_box()
            value = self.get(box, "AXValue")
            self.guard()
            start = time.monotonic()
            status = self.ax.perform(box, "AXPress")
            self.observe("flex", "Flex", start)
            emit("flex_box", turn=turn, before=value, status=status, after=self.get(self.flex_box(), "AXValue"))
            attempt("entries", lambda: self.entries(f"flex-{turn}"))
        self.select([self.audio_indices()[0], self.audio_indices()[1]])
        emit("two_selected", flex=self.get(self.flex_box(), "AXValue"))
        attempt("open_more_back", lambda: self.open_more(False))

    def midi(self):
        self.select([0])
        self.expand()
        attempt("open_more", lambda: self.open_more(True))
        attempt("entries", lambda: self.entries("midi"))
        attempt("open_more_back", lambda: self.open_more(False))


if __name__ == "__main__":
    main(Region)
