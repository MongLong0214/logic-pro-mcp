"""The surface an executor drives. A live AX bridge and the in-memory tree both implement it."""
from __future__ import annotations

from dataclasses import dataclass
from typing import Any, Protocol

Element = Any


@dataclass(frozen=True)
class Rect:
    x: float
    y: float
    w: float
    h: float

    @property
    def right(self) -> float:
        return self.x + self.w

    @property
    def bottom(self) -> float:
        return self.y + self.h

    @property
    def center(self) -> tuple[float, float]:
        return (self.x + self.w / 2, self.y + self.h / 2)

    def contains(self, other: "Rect") -> bool:
        return (self.x <= other.x and self.y <= other.y
                and other.right <= self.right and other.bottom <= self.bottom)

    def contains_point(self, x: float, y: float) -> bool:
        return self.x <= x < self.right and self.y <= y < self.bottom

    def intersect(self, other: "Rect") -> "Rect":
        x, y = max(self.x, other.x), max(self.y, other.y)
        return Rect(x, y, max(0.0, min(self.right, other.right) - x), max(0.0, min(self.bottom, other.bottom) - y))

    def as_list(self) -> list[float]:
        return [self.x, self.y, self.w, self.h]


class Backend(Protocol):
    """Coordinates are global, top-left origin, as AXPosition reports them."""

    logic_pid: int

    def frontmost_pid(self) -> int | None: ...
    def windows(self) -> list[Element]:
        """Logic's AXWindows exactly as reported, help tags included. None of them is filtered here."""
    def menu_bar(self) -> Element | None: ...
    def children(self, element: Element) -> list[Element]: ...
    def parent(self, element: Element) -> Element | None: ...
    def attr(self, element: Element, name: str) -> Any:
        """An attribute value, or None when absent. An element-valued attribute returns the element."""
    def frame(self, element: Element) -> Rect | None: ...
    def settable(self, element: Element, name: str) -> bool: ...
    def set_attr(self, element: Element, name: str, value: Any) -> bool: ...
    def actions(self, element: Element) -> list[str]: ...
    def perform(self, element: Element, action: str) -> bool: ...
    def hit_test(self, x: float, y: float) -> tuple[int | None, Element | None]:
        """System-wide: the pid owning the topmost thing at the point, and its element if it is Logic's."""
    def click(self, x: float, y: float) -> None: ...
    def screen_visible_frame(self) -> Rect: ...
    def send(self, kind: str, detail: dict, params: dict) -> bool | None:
        """Drive a non-AX path (osc, mcu, key command, ...). None: this backend has no such channel."""
