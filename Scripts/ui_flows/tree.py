"""An in-memory AX tree that implements Backend: test fixtures, recorded snapshots, dry runs.

It models the behaviours the 2026-12-18 live failures were made of: a press on a control outside
the visible area does nothing, a click goes to whatever is topmost at the point, scroll areas clip
their content, and a tooltip appears in AXWindows as an AXHelpTag.
"""
from __future__ import annotations

from dataclasses import dataclass, field
from typing import Any, Callable

from .backend import Rect

FINDER_PID = 1


@dataclass(eq=False)
class Node:
    role: str
    title: str | None = None
    description: str | None = None
    identifier: str | None = None
    value: Any = None
    subrole: str | None = None
    help: str | None = None
    #: Position relative to the parent's origin (its content origin, for a scroll area).
    x: float = 0
    y: float = 0
    w: float = 0
    h: float = 0
    children: list["Node"] = field(default_factory=list)
    actions: list[str] = field(default_factory=list)
    settable: set[str] = field(default_factory=set)
    attrs: dict[str, Any] = field(default_factory=dict)
    #: AXScrollArea only: content size and current offset. Margins keep the area glued to the window.
    content: tuple[float, float] | None = None
    scroll: list[float] = field(default_factory=lambda: [0.0, 0.0])
    fill: tuple[float, float, float, float] | None = None
    on_press: Callable[["Node"], None] | None = None
    parent: "Node | None" = None

    def __post_init__(self):
        for child in self.children:
            child.parent = self

    def add(self, child: "Node") -> "Node":
        child.parent = self
        self.children.append(child)
        return child

    def walk(self):
        yield self
        for child in self.children:
            yield from child.walk()


def toggle(node: Node) -> None:
    node.value = 0 if node.value else 1


def scroll_area(children: list[Node], *, content: tuple[float, float], bars: str = "vh",
                stepping: bool = False, **kw) -> Node:
    """A scroll area with scroll bars on the named axes (`v`, `h`): settable, or stepping only."""
    area = Node("AXScrollArea", children=children, content=content, **kw)
    for axis, name in (("v", "AXVerticalScrollBar"), ("h", "AXHorizontalScrollBar")):
        if axis in bars:
            bar = Node("AXScrollBar", value=0.0, attrs={"axis": axis, "bar": True},
                       settable=set() if stepping else {"AXValue"},
                       actions=["AXIncrement", "AXDecrement"] if stepping else [])
            bar.parent = area
            area.attrs[name] = bar
    return area


class TreeBackend:
    logic_pid = 4242

    def __init__(self, windows: list[Node], *, menu_bar: Node | None = None,
                 screen: Rect = Rect(0, 25, 1728, 1054), frontmost: int | None = 4242):
        self._windows = windows
        self._menu_bar = menu_bar
        self.screen = screen
        self.frontmost = frontmost
        #: Other apps' windows above Logic: (rect, pid).
        self.occluders: list[tuple[Rect, int]] = []
        self.channels: dict[str, Callable[[dict, dict], bool]] = {}
        #: Every mutation the executor attempted, in order. Tests count these.
        self.log: list[tuple] = []

    # --- geometry ---

    def _size(self, node: Node) -> tuple[float, float]:
        if node.fill and node.parent is not None:
            pw, ph = self._size(node.parent)
            left, top, right, bottom = node.fill
            return (max(0.0, pw - left - right), max(0.0, ph - top - bottom))
        return (node.w, node.h)

    def _origin(self, node: Node) -> tuple[float, float]:
        if node.attrs.get("bar"):
            return self._origin(node.parent)
        x, y = (node.fill[0], node.fill[1]) if node.fill else (node.x, node.y)
        parent = node.parent
        if parent is None:
            return (x, y)
        px, py = self._origin(parent)
        if parent.role == "AXScrollArea":
            px, py = px - parent.scroll[0], py - parent.scroll[1]
        return (px + x, py + y)

    def frame(self, element: Node) -> Rect | None:
        w, h = self._size(element)
        if w == 0 and h == 0:
            return None
        return Rect(*self._origin(element), w, h)

    def _window(self, node: Node) -> Node:
        while node.parent is not None:
            node = node.parent
        return node

    def clip(self, node: Node) -> Rect:
        """What of the screen this node's content can show through."""
        clip = self.screen.intersect(self.frame(self._window(node)) or self.screen)
        ancestor = node.parent
        while ancestor is not None:
            if ancestor.role == "AXScrollArea":
                clip = clip.intersect(self.frame(ancestor))
            ancestor = ancestor.parent
        return clip

    def visible(self, node: Node) -> bool:
        frame = self.frame(node)
        return frame is not None and self.clip(node).contains(frame)

    def _max_scroll(self, area: Node) -> tuple[float, float]:
        w, h = self._size(area)
        return (max(0.0, area.content[0] - w), max(0.0, area.content[1] - h))

    def _sync_bars(self, area: Node) -> None:
        limits = self._max_scroll(area)
        for index, name in ((1, "AXVerticalScrollBar"), (0, "AXHorizontalScrollBar")):
            bar = area.attrs.get(name)
            if bar is not None:
                bar.value = area.scroll[index] / limits[index] if limits[index] else 0.0

    # --- Backend ---

    def frontmost_pid(self):
        return self.frontmost

    def windows(self):
        return list(self._windows)

    def menu_bar(self):
        return self._menu_bar

    def children(self, element: Node):
        return list(element.children)

    def parent(self, element: Node):
        return element.parent

    def attr(self, element: Node, name: str):
        fixed = {"AXRole": element.role, "AXSubrole": element.subrole, "AXTitle": element.title,
                 "AXDescription": element.description, "AXIdentifier": element.identifier,
                 "AXValue": element.value, "AXHelp": element.help}
        return fixed[name] if name in fixed else element.attrs.get(name)

    def settable(self, element: Node, name: str):
        return name in element.settable

    def set_attr(self, element: Node, name: str, value):
        self.log.append(("set", element.role, name, value))
        if name not in element.settable:
            return False
        if name in ("AXPosition", "AXSize"):
            if name == "AXPosition":
                element.x, element.y = value
            else:
                element.w, element.h = value
            for node in element.walk():
                if node.role == "AXScrollArea":
                    limits = self._max_scroll(node)
                    node.scroll = [min(node.scroll[0], limits[0]), min(node.scroll[1], limits[1])]
                    self._sync_bars(node)
            return True
        if element.attrs.get("bar"):
            area = element.parent
            index = 1 if element.attrs["axis"] == "v" else 0
            element.value = min(1.0, max(0.0, float(value)))
            area.scroll[index] = element.value * self._max_scroll(area)[index]
            return True
        if name == "AXValue":
            element.value = value
        else:
            element.attrs[name] = value
        return True

    def actions(self, element: Node):
        return list(element.actions)

    def perform(self, element: Node, action: str):
        self.log.append(("perform", element.role, action))
        if action not in element.actions:
            return False
        if action == "AXScrollToVisible":
            self._reveal(element)
            return True
        if element.attrs.get("bar"):
            area, index = element.parent, 1 if element.attrs["axis"] == "v" else 0
            step = 40 if action == "AXIncrement" else -40
            area.scroll[index] = min(self._max_scroll(area)[index], max(0.0, area.scroll[index] + step))
            self._sync_bars(area)
            return True
        # Logic accepts the call and does nothing when the control is outside the visible area.
        if element.parent is not None and self._window(element).role != "AXMenuBar" and not self.visible(element):
            return True
        if action == "AXPress" and element.on_press and not element.attrs.get("ignores_press"):
            element.on_press(element)
        return True

    def _reveal(self, node: Node) -> None:
        ancestor = node.parent
        while ancestor is not None:
            if ancestor.role == "AXScrollArea":
                frame, view = self.frame(node), self.frame(ancestor)
                limits = self._max_scroll(ancestor)
                for index, (low, high, vlow, vhigh) in enumerate(
                        ((frame.x, frame.right, view.x, view.right), (frame.y, frame.bottom, view.y, view.bottom))):
                    shift = high - vhigh if high > vhigh else (low - vlow if low < vlow else 0)
                    ancestor.scroll[index] = min(limits[index], max(0.0, ancestor.scroll[index] + shift))
                self._sync_bars(ancestor)
            ancestor = ancestor.parent

    def hit_test(self, x: float, y: float):
        for rect, pid in self.occluders:
            if rect.contains_point(x, y):
                return (pid, None)
        for window in self._windows:
            frame = self.frame(window)
            if frame is None or not frame.contains_point(x, y):
                continue
            hit = window
            for node in window.walk():
                node_frame = self.frame(node)
                if (node is not window and not node.attrs.get("bar") and node_frame is not None
                        and node_frame.contains_point(x, y) and self.clip(node).contains_point(x, y)):
                    hit = node
            return (self.logic_pid, hit)
        return (FINDER_PID, None)

    def click(self, x: float, y: float):
        self.log.append(("click", x, y))
        pid, hit = self.hit_test(x, y)
        if pid == self.logic_pid and hit is not None and hit.on_press:
            hit.on_press(hit)

    def screen_visible_frame(self):
        return self.screen

    def send(self, kind: str, detail: dict, params: dict):
        if kind not in self.channels:
            return None
        self.log.append(("send", kind))
        return self.channels[kind](detail, params)


def from_snapshot(document: dict) -> Node:
    """A recorded AXSnapshot.Document (Tests/Fixtures/AX) as a tree. Snapshots carry no geometry."""

    def build(raw: dict) -> Node:
        return Node(raw["role"], description=raw.get("description"), help=raw.get("help"),
                    identifier=raw.get("identifier"), subrole=raw.get("subrole"),
                    attrs={"valueRange": raw.get("valueRange")},
                    children=[build(child) for child in raw.get("children", [])])

    return build(document["root"])
