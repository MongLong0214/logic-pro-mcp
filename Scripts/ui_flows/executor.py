"""The one executor contract: drive any registry flow through a Backend and report what happened.

    result = run(registry, "track.set_mute", {"track": 3, "value": 1}, backend)

Contract (the Swift product implements the same steps; docs/ui-flows.md):
  1. Preconditions. Windows are AXWindows minus help tags; frontmost comes from the app, never from
     the window list, so zero windows is a state and not an error.
  2. Read back first. A control already at the expected value is `already`; nothing is sent.
  3. Paths in registry order. Each acts ONCE, then reads back. Before the next path acts the value is
     read again, so a late effect is never answered with a second toggle.
  4. Before any AX or click interaction the control is made fully visible inside every enclosing
     scroll area, its window and the screen: AXScrollToVisible, else the scroll bars on both axes,
     re-resolving after each move. Fitting the window to the screen is tried only after scrolling
     fails. A control that cannot be shown is `not_visible` with the frames logged; nothing is sent.
  5. The click fallback additionally requires the system-wide hit test at the click point to return
     Logic and this control. Otherwise `occluded`, and no event is posted.
"""
from __future__ import annotations

import time
from dataclasses import asdict, dataclass, field
from typing import Any, Callable

from .backend import Backend, Element, Rect
from .registry import Registry, normalize

CHANNEL_KINDS = ("osc", "mcu", "midi_key_command", "key_command", "core_midi", "applescript", "scripter")
#: Kinds that post keystrokes: they go to whichever app has focus.
NEEDS_FOCUS = ("key_command",)
WINDOW_ROLES = ("AXWindow",)
SCROLL_BARS = (("AXHorizontalScrollBar", 0), ("AXVerticalScrollBar", 1))
TEXT_ATTRIBUTES = ("AXTitle", "AXDescription")


class Unresolved(Exception):
    """A find that did not land on exactly one element. `reason` is not_found or ambiguous."""

    def __init__(self, reason: str, detail: str):
        super().__init__(f"{reason}: {detail}")
        self.reason = reason
        self.detail = detail


@dataclass
class Attempt:
    kind: str
    #: ok, no_effect, unavailable, unsupported, needs_frontmost, not_found, ambiguous, not_visible,
    #: not_settable, action_missing, refused, occluded, sent_unverified
    status: str
    observed: Any = None
    detail: str = ""


@dataclass
class Result:
    flow: str
    #: ok, already, sent_unverified, unknown_flow, precondition_failed, not_found, ambiguous,
    #: not_visible, occluded, failed
    outcome: str
    path: int | None = None
    detail: str = ""
    observed: Any = None
    attempts: list[Attempt] = field(default_factory=list)
    frames: dict[str, Any] = field(default_factory=dict)

    @property
    def ok(self) -> bool:
        return self.outcome in ("ok", "already")

    def to_dict(self) -> dict:
        return asdict(self)


# --- find ---

def text_matches(text: Any, variants: list[str]) -> bool:
    if not isinstance(text, str):
        return False
    folded = normalize(text)
    if folded in variants:
        return True
    # A recorded snapshot keeps `<labels it recognised> | <shape>` instead of the text.
    head, bar, _ = folded.partition(" | len:")
    return bool(bar) and any(variant in head for variant in variants)


def real_windows(backend: Backend) -> list[Element]:
    """A help tag is a tooltip that AXWindows lists; it is not a window."""
    return [w for w in backend.windows() if backend.attr(w, "AXRole") in WINDOW_ROLES]


def _descendants(backend: Backend, root: Element, depth: int):
    if depth < 1:
        return
    for child in backend.children(root):
        yield child
        yield from _descendants(backend, child, depth - 1)


def _step_matches(registry: Registry, backend: Backend, element: Element, step: dict, params: dict) -> bool:
    if step.get("role") and backend.attr(element, "AXRole") != step["role"]:
        return False
    if step.get("identifier") and backend.attr(element, "AXIdentifier") != step["identifier"]:
        return False
    if step.get("subrole") and backend.attr(element, "AXSubrole") != step["subrole"]:
        return False
    texts = [backend.attr(element, name) for name in TEXT_ATTRIBUTES]
    if step.get("label") and not any(text_matches(t, registry.variants(step["label"])) for t in texts):
        return False
    if step.get("name") and step["name"]["param"] in params:
        wanted = [normalize(str(params[step["name"]["param"]]))]
        if not any(text_matches(t, wanted) for t in texts):
            return False
    return True


def _apply_steps(registry: Registry, backend: Backend, roots: list[Element], steps: list[dict],
                 params: dict, where: str) -> list[Element]:
    for step in steps:
        if step.get("attribute") and not step.get("role"):
            roots = [e for e in (backend.attr(r, step["attribute"]) for r in roots) if e is not None]
        else:
            found: list[Element] = []
            for root in roots:
                found += [e for e in _descendants(backend, root, step.get("depth", 12))
                          if _step_matches(registry, backend, e, step, params)]
            index = step.get("index")
            if isinstance(index, dict):
                index = params.get(index["param"])
            if index is not None:
                found = found[index:index + 1] if 0 <= index < len(found) else []
            roots = found
        if not roots:
            raise Unresolved("not_found", f"{where}: nothing matches {step}")
    return roots


def scope_roots(registry: Registry, backend: Backend, scope_id: str, params: dict) -> list[Element]:
    scope = registry.scopes[scope_id]
    match = scope["window"]
    if match is None:
        bar = backend.menu_bar()
        if bar is None:
            raise Unresolved("not_found", "no menu bar")
        return [bar]
    windows = []
    for window in real_windows(backend):
        if match.get("main") and not backend.attr(window, "AXMain"):
            continue
        if match.get("identifier") and backend.attr(window, "AXIdentifier") != match["identifier"]:
            continue
        if match.get("subrole") and backend.attr(window, "AXSubrole") != match["subrole"]:
            continue
        if match.get("title_label") and not any(
                text_matches(backend.attr(window, name), registry.variants(match["title_label"]))
                for name in TEXT_ATTRIBUTES):
            continue
        windows.append(window)
    if not windows:
        raise Unresolved("not_found", f"scope {scope_id}: no such window")
    if len(windows) > 1:
        raise Unresolved("ambiguous", f"scope {scope_id}: {len(windows)} windows match")
    return _apply_steps(registry, backend, windows, scope["steps"], params, f"scope {scope_id}")


def resolve_all(registry: Registry, backend: Backend, find: dict, params: dict) -> list[Element]:
    roots = scope_roots(registry, backend, find["scope"], params)
    for depth, key in enumerate(find.get("menu", [])):
        if depth:
            roots = _apply_steps(registry, backend, roots, [{"role": "AXMenu", "depth": 1}], params, "menu")
        role = "AXMenuItem" if depth else "AXMenuBarItem"
        roots = [e for root in roots for e in backend.children(root)
                 if backend.attr(e, "AXRole") == role
                 and text_matches(backend.attr(e, "AXTitle"), registry.variants(key))]
        if not roots:
            raise Unresolved("not_found", f"menu item {key}")
    return _apply_steps(registry, backend, roots, find.get("steps", []), params, find["scope"])


def resolve(registry: Registry, backend: Backend, find: dict, params: dict) -> Element:
    found = resolve_all(registry, backend, find, params)
    if len(found) != 1:
        raise Unresolved("ambiguous", f"{len(found)} elements match in {find['scope']}")
    return found[0]


# --- visibility ---

def _scroll_areas(backend: Backend, element: Element) -> list[Element]:
    """Enclosing scroll areas, innermost first."""
    out, node = [], backend.parent(element)
    while node is not None:
        if backend.attr(node, "AXRole") == "AXScrollArea":
            out.append(node)
        node = backend.parent(node)
    return out


def _window_of(backend: Backend, element: Element) -> Element:
    node = element
    while backend.parent(node) is not None:
        node = backend.parent(node)
    return node


def clip_rect(backend: Backend, element: Element) -> Rect | None:
    """The part of the screen through which this element can be seen and hit."""
    window = backend.frame(_window_of(backend, element))
    if window is None:
        return None
    clip = window.intersect(backend.screen_visible_frame())
    for area in _scroll_areas(backend, element):
        frame = backend.frame(area)
        if frame is not None:
            clip = clip.intersect(frame)
    return clip


def is_visible(backend: Backend, element: Element) -> bool:
    frame, clip = backend.frame(element), clip_rect(backend, element)
    return frame is not None and clip is not None and frame.w > 0 and frame.h > 0 and clip.contains(frame)


def _overshoot(frame: Rect, view: Rect, axis: int) -> float:
    low, high = (frame.x, frame.right) if axis == 0 else (frame.y, frame.bottom)
    vlow, vhigh = (view.x, view.right) if axis == 0 else (view.y, view.bottom)
    if high - low > vhigh - vlow:
        return float("nan")
    if high > vhigh:
        return high - vhigh
    if low < vlow:
        return low - vlow
    return 0.0


def _scroll_into(backend: Backend, again: Callable[[], Element], area_index: int, axis: int, bar_name: str) -> None:
    """Drive one scroll bar until the element sits inside that scroll area on this axis."""
    slope: float | None = None
    for _ in range(8):
        element = again()
        areas = _scroll_areas(backend, element)
        if area_index >= len(areas):
            return
        area = areas[area_index]
        frame, view = backend.frame(element), backend.frame(area)
        if frame is None or view is None:
            return
        over = _overshoot(frame, view, axis)
        if over == 0 or over != over:
            return
        bar = backend.attr(area, bar_name)
        if bar is None:
            return
        if not backend.settable(bar, "AXValue"):
            # A bar that only steps: one increment per look, until the control is in or stops moving.
            action = "AXIncrement" if over > 0 else "AXDecrement"
            if action not in backend.actions(bar) or not backend.perform(bar, action):
                return
            for _ in range(400):
                now = backend.frame(again())
                if now is None or now == frame or _overshoot(now, view, axis) * over <= 0:
                    return
                frame = now
                backend.perform(bar, action)
            return
        value = float(backend.attr(bar, "AXValue") or 0.0)
        position = frame.x if axis == 0 else frame.y
        if slope is None:
            # The bar's range is a fraction of an unknown content size: probe once to learn the scale.
            probe = min(1.0, max(0.0, value + (0.1 if over > 0 else -0.1)))
            if probe == value or not backend.set_attr(bar, "AXValue", probe):
                return
            moved = backend.frame(again())
            if moved is None:
                return
            delta = (moved.x if axis == 0 else moved.y) - position
            if delta == 0:
                return
            slope = delta / (probe - value)
            continue
        target = min(1.0, max(0.0, value - over / slope))
        if target == value or not backend.set_attr(bar, "AXValue", target):
            return


def _scroll_pass(backend: Backend, again: Callable[[], Element]) -> bool:
    element = again()
    if is_visible(backend, element):
        return True
    node: Element | None = element
    while node is not None and backend.attr(node, "AXRole") != "AXScrollArea":
        if "AXScrollToVisible" in backend.actions(node):
            backend.perform(node, "AXScrollToVisible")
            if is_visible(backend, again()):
                return True
            break
        node = backend.parent(node)
    for area_index in range(len(_scroll_areas(backend, again()))):
        for bar_name, axis in SCROLL_BARS:
            _scroll_into(backend, again, area_index, axis, bar_name)
    return is_visible(backend, again())


def ensure_visible(backend: Backend, again: Callable[[], Element], *, fit_window: bool = True) -> dict | None:
    """Make the control fully visible. Returns None when it is, else the frames that explain why not."""
    if _scroll_pass(backend, again):
        return None
    if fit_window:
        # An optimisation after scrolling failed, never the fix: a larger window can only help.
        window = _window_of(backend, again())
        screen = backend.screen_visible_frame()
        if backend.settable(window, "AXPosition") and backend.settable(window, "AXSize"):
            backend.set_attr(window, "AXPosition", (screen.x, screen.y))
            backend.set_attr(window, "AXSize", (screen.w, screen.h))
            if _scroll_pass(backend, again):
                return None
    element = again()

    def box(rect: Rect | None):
        return rect.as_list() if rect else None

    return {
        "control": box(backend.frame(element)),
        "clip": box(clip_rect(backend, element)),
        "window": box(backend.frame(_window_of(backend, element))),
        "scroll_areas": [box(backend.frame(a)) for a in _scroll_areas(backend, element)],
        "screen": box(backend.screen_visible_frame()),
    }


# --- readback ---

def _same(observed: Any, expected: Any) -> bool:
    if isinstance(observed, str) and isinstance(expected, str):
        return normalize(observed) == normalize(expected)
    try:
        return float(observed) == float(expected)
    except (TypeError, ValueError):
        return observed == expected


class _Run:
    def __init__(self, registry: Registry, flow_id: str, params: dict, backend: Backend,
                 sleep: Callable[[float], None], settle: int):
        self.registry, self.flow_id, self.params, self.backend = registry, flow_id, params, backend
        self.flow = registry.flows[flow_id]
        self.sleep, self.settle = sleep, settle
        self.result = Result(flow_id, "failed")

    def control(self) -> Element:
        return resolve(self.registry, self.backend, self.flow["find"], self.params)

    def observe(self) -> Any:
        readback = self.flow["readback"]
        if "scope_present" in readback:
            try:
                scope_roots(self.registry, self.backend, readback["scope_present"]["scope"], self.params)
                return True
            except Unresolved:
                return False
        element = resolve(self.registry, self.backend, readback.get("find") or self.flow["find"], self.params)
        return self.backend.attr(element, readback["attribute"])

    def satisfied(self, observed: Any) -> bool:
        readback = self.flow["readback"]
        if "scope_present" in readback:
            return observed == readback["scope_present"]["present"]
        expect = readback["expect"]
        if isinstance(expect, dict):
            if "param" in expect:
                return _same(observed, self.params[expect["param"]])
            return text_matches(observed, self.registry.variants(expect["label"]))
        return _same(observed, expect)

    def confirm(self) -> tuple[bool, Any]:
        observed = None
        for attempt in range(self.settle):
            if attempt:
                self.sleep(0.15)
            try:
                observed = self.observe()
            except Unresolved:
                continue
            if self.satisfied(observed):
                return True, observed
        return False, observed

    def wanted_value(self, path: dict) -> Any:
        value = path.get("value", (self.flow["readback"] or {}).get("expect"))
        if isinstance(value, dict) and "param" in value:
            return self.params[value["param"]]
        return value

    def wanted_texts(self, path: dict) -> list[str]:
        value = path.get("value", (self.flow["readback"] or {}).get("expect"))
        if isinstance(value, dict) and "label" in value:
            return self.registry.variants(value["label"])
        return [normalize(str(self.wanted_value(path)))]

    def visible_control(self, kind: str, fit: bool) -> Element | Attempt:
        try:
            element = self.control()
        except Unresolved as error:
            return Attempt(kind, error.reason, detail=error.detail)
        if self.registry.scopes[self.flow["find"]["scope"]]["window"] is None:
            return element  # menu bar items are not laid out in a window
        frames = ensure_visible(self.backend, self.control, fit_window=fit)
        if frames is not None:
            self.result.frames = frames
            return Attempt(kind, "not_visible", detail=str(frames))
        return self.control()

    def act(self, path: dict) -> Attempt:
        kind, backend = path["kind"], self.backend
        if kind == "ax_handler":
            return Attempt(kind, "unsupported", detail="Swift handler not decomposed into registry paths")
        if kind in CHANNEL_KINDS:
            if kind in NEEDS_FOCUS and backend.frontmost_pid() != backend.logic_pid:
                return Attempt(kind, "needs_frontmost")
            sent = backend.send(kind, path.get("detail", {}), self.params)
            if sent is None:
                return Attempt(kind, "unavailable")
            return Attempt(kind, "sent" if sent else "refused")
        element = self.visible_control(kind, fit=True)
        if isinstance(element, Attempt):
            return element
        if kind == "ax_set_value":
            attribute = path.get("attribute", "AXValue")
            if not backend.settable(element, attribute):
                return Attempt(kind, "not_settable", detail=attribute)
            done = backend.set_attr(element, attribute, self.wanted_value(path))
            return Attempt(kind, "sent" if done else "refused")
        action = path.get("action", "AXPress")
        if action not in backend.actions(element):
            return Attempt(kind, "action_missing", detail=action)
        if not backend.perform(element, action):
            return Attempt(kind, "refused", detail=action)
        if path.get("choose"):
            wanted = self.wanted_texts(path)
            items = [e for e in _descendants(backend, element, 2)
                     if backend.attr(e, "AXRole") == "AXMenuItem" and text_matches(backend.attr(e, "AXTitle"), wanted)]
            if len(items) != 1 or not backend.perform(items[0], "AXPress"):
                return Attempt(kind, "refused", detail=f"{len(items)} menu items named {wanted[0]}")
        return Attempt(kind, "sent")

    def click(self) -> Attempt:
        fallback, backend = self.flow["fallback"], self.backend
        element = self.visible_control("click", fit=fallback["window_fit"] == "if_scroll_fails")
        if isinstance(element, Attempt):
            return element
        x, y = backend.frame(element).center
        pid, hit = backend.hit_test(x, y)
        node = hit
        while node is not None and node is not element:
            node = backend.parent(node)
        if pid != backend.logic_pid or node is None:
            return Attempt("click", "occluded", detail=f"point ({x}, {y}) belongs to pid {pid}")
        backend.click(x, y)
        return Attempt("click", "sent")

    def finish(self, outcome: str, **fields) -> Result:
        self.result.outcome = outcome
        for name, value in fields.items():
            setattr(self.result, name, value)
        return self.result

    def run(self, only_path: int | None) -> Result:
        flow, backend = self.flow, self.backend
        required = flow["preconditions"]
        if required["frontmost"] and backend.frontmost_pid() != backend.logic_pid:
            return self.finish("precondition_failed", detail="frontmost")
        if required["document_open"] and not any(backend.attr(w, "AXDocument") for w in real_windows(backend)):
            return self.finish("precondition_failed", detail="document_open")
        verifiable = flow["readback"] is not None
        dismisses = verifiable and not flow["readback"].get("scope_present", {}).get("present", True)
        if verifiable and not dismisses:  # a scope that is absent before a dismissal means no control, not done
            try:
                before = self.observe()
                if self.satisfied(before):
                    return self.finish("already", observed=before)
            except Unresolved:
                pass  # each path reports why it could not reach the control
        steps = [(index, path) for index, path in enumerate(flow["paths"]) if only_path in (None, index)]
        if flow["fallback"] and only_path in (None, len(flow["paths"])):
            steps.append((len(flow["paths"]), None))
        last_sent: int | None = None
        for index, path in steps:
            if last_sent is not None:
                good, observed = self.confirm()
                if good:  # the earlier path took effect late; acting again would undo it
                    return self.finish("ok", path=last_sent, observed=observed, detail="late effect")
            attempt = self.click() if path is None else self.act(path)
            self.result.attempts.append(attempt)
            if attempt.status != "sent":
                continue
            if not verifiable:
                attempt.status = "sent_unverified"
                return self.finish("sent_unverified", path=index)
            good, observed = self.confirm()
            attempt.observed = observed
            attempt.status = "ok" if good else "no_effect"
            last_sent = index
            if good:
                return self.finish("ok", path=index, observed=observed)
        statuses = [a.status for a in self.result.attempts]
        for reason in ("not_visible", "occluded", "ambiguous", "not_found"):
            if reason in statuses and "no_effect" not in statuses:
                return self.finish(reason, detail=next(a.detail for a in self.result.attempts if a.status == reason))
        return self.finish("failed", detail=", ".join(f"{a.kind}:{a.status}" for a in self.result.attempts))


def run(registry: Registry, flow_id: str, params: dict, backend: Backend, *,
        only_path: int | None = None, sleep: Callable[[float], None] = time.sleep, settle: int = 6) -> Result:
    """Drive one flow. `only_path` restricts it to one path index (len(paths) is the click fallback)."""
    if flow_id not in registry.flows:
        return Result(flow_id, "unknown_flow")
    return _Run(registry, flow_id, params, backend, sleep, settle).run(only_path)
