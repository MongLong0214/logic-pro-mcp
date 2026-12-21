"""The reference executor against a fake AX tree: every 2026-12-18 failure mode, at every window size."""
from __future__ import annotations

import json
import unittest

from Scripts.ui_flows import registry as registry_module
from Scripts.ui_flows.backend import Rect
from Scripts.ui_flows.executor import is_visible, real_windows, resolve, run
from Scripts.ui_flows.tree import FINDER_PID, Node, TreeBackend, scroll_area, toggle



def ax_first(registry):
    """track.set_mute with its AX rung first. These tests drive the executor through a fixed rung
    order; the routing table's order is RoutingTable.swift's to change and route_errors' to check."""
    paths = registry.flows["track.set_mute"]["paths"]
    paths.sort(key=lambda p: p["kind"] not in registry_module.AX_KINDS)
    return registry


REGISTRY = ax_first(registry_module.load())
SCREEN = Rect(0, 25, 1728, 1054)
SIZES = {"800x600": (800, 600), "1024x774": (1024, 774), "full screen": (SCREEN.w, SCREEN.h)}
ROW, CONTENT = 64, (2400, 60 * 64)
NO_SLEEP = lambda seconds: None  # noqa: E731


def raw(key: str) -> str:
    """A label as Logic spells it, read from the registry so no test hard-codes one."""
    if key in REGISTRY.pending:
        return next(iter(REGISTRY.pending[key]["variants"].values()))[0]
    return REGISTRY._labels[key]["variants"][0]


def set_one(node: Node) -> None:
    node.value = 1


def header_rows(count: int = 60, scroll_to_visible: bool = False) -> Node:
    rows = []
    for index in range(count):
        rows.append(Node("AXLayoutItem", y=index * ROW, w=CONTENT[0], h=ROW,
                         actions=["AXScrollToVisible"] if scroll_to_visible else [], children=[
            Node("AXRadioButton", description=raw("trackFocusRadio"), value=0, x=10, y=22, w=20, h=20,
                 actions=["AXPress"], on_press=set_one),
            Node("AXCheckBox", description=raw("trackMuteButton"), value=0, x=40, y=22, w=20, h=20,
                 actions=["AXPress"], on_press=toggle),
            Node("AXCheckBox", description=raw("trackSoloButton"), value=0, x=CONTENT[0] - 60, y=22, w=20, h=20,
                 actions=["AXPress"], on_press=toggle),
        ]))
    return Node("AXGroup", description=raw("trackHeadersDescription"), w=CONTENT[0], h=count * ROW, children=rows)


def project(size=(1024, 774), *, body: Node | None = None, resizable: bool = True) -> Node:
    """A project window whose track area starts 92 px below its top edge."""
    body = body or scroll_area([header_rows()], content=CONTENT, fill=(0, 92, 0, 0))
    return Node("AXWindow", subrole="AXStandardWindow", x=SCREEN.x, y=SCREEN.y, w=size[0], h=size[1],
                attrs={"AXMain": True, "AXDocument": "file:///tmp/a.logicx"},
                settable={"AXPosition", "AXSize"} if resizable else set(), children=[body])


def control(window: Node, track: int, role: str, label: str) -> Node:
    group = next(n for n in window.walk() if n.description == raw("trackHeadersDescription"))
    return next(n for n in group.children[track].children if n.role == role and n.description == raw(label))


def did(backend: TreeBackend, kind: str) -> list[tuple]:
    return [entry for entry in backend.log if entry[0] == kind]


def presses(backend: TreeBackend) -> list[tuple]:
    return [entry for entry in did(backend, "perform") if entry[2] == "AXPress"]


class Visibility(unittest.TestCase):
    """The core invariant: the control is fully visible before anything touches it, at any window size."""

    def test_press_lands_after_scrolling_a_row_44_px_below_a_1024x774_window(self):
        window = project((1024, 774))
        backend = TreeBackend([window], screen=SCREEN)
        radio = control(window, 11, "AXRadioButton", "trackFocusRadio")
        self.assertEqual(backend.frame(radio).y - backend.frame(window).bottom, 44)
        backend.perform(radio, "AXPress")
        self.assertEqual(radio.value, 0, "the fake must ignore a press outside the window, as Logic did")
        backend.log.clear()

        result = run(REGISTRY, "track.focus", {"track": 11}, backend, sleep=NO_SLEEP)

        self.assertEqual((result.outcome, result.path), ("ok", 0), result.to_dict())
        self.assertEqual(len(presses(backend)), 1)
        self.assertEqual(did(backend, "click"), [])
        self.assertEqual((window.w, window.h), (1024, 774), "scrolling fixed it; the window was not resized")

    def test_every_window_size_and_every_direction(self):
        cases = {
            "below": ("track.focus", {"track": 59}, (0, 0)),
            "above": ("track.focus", {"track": 0}, (0, 1)),
            "left": ("track.focus", {"track": 3}, (1, 0)),
            "right": ("track.set_solo", {"track": 3, "value": 1}, (0, 0)),
            "below and right": ("track.set_solo", {"track": 59, "value": 1}, (0, 0)),
            "above and left": ("track.focus", {"track": 0}, (1, 1)),
        }
        for size_name, size in SIZES.items():
            for direction, (flow, params, start) in cases.items():
                for bars in ("settable", "stepping", "AXScrollToVisible"):
                    with self.subTest(size=size_name, direction=direction, bars=bars):
                        area = scroll_area([header_rows(scroll_to_visible=bars == "AXScrollToVisible")],
                                           content=CONTENT, fill=(0, 92, 0, 0), stepping=bars == "stepping")
                        window = project(size, body=area)
                        backend = TreeBackend([window], screen=SCREEN)
                        limits = backend._max_scroll(area)
                        area.scroll = [start[0] * limits[0], start[1] * limits[1]]
                        backend._sync_bars(area)
                        target = resolve(REGISTRY, backend, REGISTRY.flows[flow]["find"], params)
                        self.assertFalse(is_visible(backend, target), "the case must start out of view")

                        result = run(REGISTRY, flow, params, backend, sleep=NO_SLEEP)

                        self.assertEqual(result.outcome, "ok", result.to_dict())
                        self.assertTrue(is_visible(backend, target))
                        self.assertEqual(target.value, 1)
                        self.assertEqual(len(presses(backend)), 1)
                        self.assertEqual((window.w, window.h), size)

    def test_nested_scroll_areas(self):
        for size_name, size in SIZES.items():
            for stepping in (False, True):
                with self.subTest(size=size_name, stepping=stepping):
                    inner = scroll_area([header_rows()], content=CONTENT, x=300, y=1500, w=500, h=300, stepping=stepping)
                    outer = scroll_area([inner], content=(3000, 4000), fill=(0, 92, 0, 0), stepping=stepping)
                    window = project(size, body=outer)
                    backend = TreeBackend([window], screen=SCREEN)
                    radio = control(window, 40, "AXRadioButton", "trackFocusRadio")

                    result = run(REGISTRY, "track.set_solo", {"track": 40, "value": 1}, backend, sleep=NO_SLEEP)

                    self.assertEqual(result.outcome, "ok", result.to_dict())
                    solo = control(window, 40, "AXCheckBox", "trackSoloButton")
                    self.assertTrue(is_visible(backend, solo))
                    self.assertTrue(backend.frame(inner).contains(backend.frame(solo)))
                    self.assertTrue(backend.frame(outer).contains(backend.frame(solo)))
                    self.assertEqual(radio.value, 0)

    def test_a_control_that_cannot_be_shown_is_not_visible_and_nothing_is_sent(self):
        area = scroll_area([header_rows()], content=CONTENT, fill=(0, 92, 0, 0), bars="")
        window = project((800, 600), body=area, resizable=False)
        backend = TreeBackend([window], screen=SCREEN)

        result = run(REGISTRY, "track.focus", {"track": 30}, backend, sleep=NO_SLEEP)

        self.assertEqual(result.outcome, "not_visible", result.to_dict())
        self.assertEqual(presses(backend) + did(backend, "click"), [], "never act blind")
        self.assertEqual(result.frames["window"], [0, 25, 800, 600])
        self.assertEqual(result.frames["control"], [10, 25 + 92 + 30 * ROW + 22, 20, 20])
        self.assertEqual(result.frames["clip"], [0, 117, 800, 508])
        self.assertEqual([a.status for a in result.attempts], ["not_visible", "not_visible"])

    def test_a_control_larger_than_its_viewport_is_not_visible(self):
        huge = Node("AXGroup", description=raw("trackHeadersDescription"), w=3000, h=3000, children=[
            Node("AXLayoutItem", w=3000, h=3000, children=[
                Node("AXRadioButton", description=raw("trackFocusRadio"), value=0, w=2000, h=40,
                     actions=["AXPress"], on_press=set_one)])])
        window = project((800, 600), body=scroll_area([huge], content=(3000, 3000), fill=(0, 92, 0, 0)), resizable=False)
        backend = TreeBackend([window], screen=SCREEN)
        result = run(REGISTRY, "track.focus", {"track": 0}, backend, sleep=NO_SLEEP)
        self.assertEqual(result.outcome, "not_visible")
        self.assertEqual(presses(backend), [])

    def test_fitting_the_window_is_tried_only_after_scrolling_cannot_help(self):
        # No scroll area at all: the only thing that can reveal the row is a larger window.
        body = Node("AXGroup", y=92, w=CONTENT[0], h=CONTENT[1], children=[header_rows(count=14)])
        window = project((1024, 774), body=body)
        backend = TreeBackend([window], screen=SCREEN)

        result = run(REGISTRY, "track.focus", {"track": 11}, backend, sleep=NO_SLEEP)

        self.assertEqual(result.outcome, "ok", result.to_dict())
        self.assertEqual((window.w, window.h), (SCREEN.w, SCREEN.h))
        order = [entry[0:3] for entry in backend.log]
        self.assertLess(order.index(("set", "AXWindow", "AXSize")), order.index(("perform", "AXRadioButton", "AXPress")))

    def test_a_window_hanging_off_the_screen_does_not_count_as_showing_its_control(self):
        window = project((1024, 774))
        window.y = SCREEN.bottom - 200
        backend = TreeBackend([window], screen=SCREEN)
        radio = control(window, 3, "AXRadioButton", "trackFocusRadio")
        self.assertGreater(backend.frame(radio).y, SCREEN.bottom)
        result = run(REGISTRY, "track.focus", {"track": 3}, backend, sleep=NO_SLEEP)
        self.assertEqual(result.outcome, "ok", result.to_dict())
        self.assertTrue(SCREEN.contains(backend.frame(radio)))


class ClickFallback(unittest.TestCase):
    def window(self):
        window = project((1024, 774))
        control(window, 11, "AXRadioButton", "trackFocusRadio").attrs["ignores_press"] = True
        return window

    def test_click_runs_after_a_press_with_no_effect_and_only_once(self):
        window = self.window()
        backend = TreeBackend([window], screen=SCREEN)
        result = run(REGISTRY, "track.focus", {"track": 11}, backend, sleep=NO_SLEEP)
        self.assertEqual((result.outcome, result.path), ("ok", 1), result.to_dict())
        self.assertEqual([a.status for a in result.attempts], ["no_effect", "ok"])
        radio = control(window, 11, "AXRadioButton", "trackFocusRadio")
        self.assertEqual(did(backend, "click"), [("click", *backend.frame(radio).center)])
        self.assertTrue(backend.frame(window).contains_point(*backend.frame(radio).center))

    def test_an_occluding_app_stops_the_click(self):
        backend = TreeBackend([self.window()], screen=SCREEN)
        backend.occluders.append((Rect(0, 25, 1728, 1054), 777))
        result = run(REGISTRY, "track.focus", {"track": 11}, backend, sleep=NO_SLEEP)
        self.assertEqual(result.outcome, "failed")
        self.assertEqual(result.attempts[-1].status, "occluded")
        self.assertIn("pid 777", result.attempts[-1].detail)
        self.assertEqual(did(backend, "click"), [])

    def test_a_point_owned_by_the_desktop_stops_the_click(self):
        class Desktop(TreeBackend):
            def hit_test(self, x, y):
                return (FINDER_PID, None)

        backend = Desktop([self.window()], screen=SCREEN)
        result = run(REGISTRY, "track.focus", {"track": 11}, backend, only_path=1, sleep=NO_SLEEP)
        self.assertEqual(result.outcome, "occluded", result.to_dict())
        self.assertEqual(did(backend, "click"), [])

    def test_another_logic_element_at_the_point_stops_the_click(self):
        window = self.window()
        window.add(Node("AXGroup", x=0, y=0, w=1024, h=774))  # a panel of Logic's own drawn over the rows
        backend = TreeBackend([window], screen=SCREEN)
        result = run(REGISTRY, "track.focus", {"track": 2}, backend, only_path=1, sleep=NO_SLEEP)
        self.assertEqual(result.outcome, "occluded", result.to_dict())
        self.assertEqual(did(backend, "click"), [])


class WindowsAndFocus(unittest.TestCase):
    def menu_bar(self, on_press) -> Node:
        leaf = Node("AXMenuItem", title=raw("settingsGeneralMenuItem"), actions=["AXPress"], on_press=on_press)
        return Node("AXMenuBar", children=[Node("AXMenuBarItem", title=raw("applicationMenuBarItem"), children=[
            Node("AXMenu", children=[Node("AXMenuItem", title=raw("settingsMenuItem"), children=[
                Node("AXMenu", children=[leaf])])])])])

    def settings(self) -> Node:
        popup = Node("AXPopUpButton", identifier="_NS:844", value="A", x=40, y=80, w=200, h=24, actions=["AXPress"])
        for title in ("A", raw("settingsKeepCurrentProjectOpen")):
            popup.add(Node("AXMenu")).add(Node("AXMenuItem", title=title, actions=["AXPress"], x=0, y=0, w=10, h=10,
                                               on_press=lambda item, p=popup: setattr(p, "value", item.title)))
        return Node("AXWindow", title=raw("settingsWindowTitle"), x=100, y=100, w=600, h=400, children=[popup])

    def test_a_tooltip_is_not_a_window(self):
        tip = Node("AXHelpTag", x=5, y=5, w=80, h=20, attrs={"AXMain": True})
        window = project((1728, 1054))
        backend = TreeBackend([tip, window], screen=SCREEN)
        self.assertEqual(real_windows(backend), [window])
        result = run(REGISTRY, "track.focus", {"track": 1}, backend, sleep=NO_SLEEP)
        self.assertEqual(result.outcome, "ok", result.to_dict())

    def test_zero_windows_is_a_state_not_a_crash(self):
        windows: list[Node] = []
        backend = TreeBackend(windows, screen=SCREEN)
        backend._windows = windows
        backend._menu_bar = self.menu_bar(lambda item: windows.append(self.settings()))

        needs_document = run(REGISTRY, "track.focus", {"track": 0}, backend, sleep=NO_SLEEP)
        self.assertEqual((needs_document.outcome, needs_document.detail), ("precondition_failed", "document_open"))

        opened = run(REGISTRY, "menu.settings.general", {}, backend, sleep=NO_SLEEP)
        self.assertEqual(opened.outcome, "ok", opened.to_dict())
        self.assertEqual(len(windows), 1)
        again = run(REGISTRY, "menu.settings.general", {}, backend, sleep=NO_SLEEP)
        self.assertEqual(again.outcome, "already", "an open Settings window is not opened twice")

    def test_frontmost_is_read_from_the_app_not_from_the_window_list(self):
        backend = TreeBackend([], screen=SCREEN, frontmost=FINDER_PID)
        backend._menu_bar = self.menu_bar(lambda item: None)
        result = run(REGISTRY, "menu.settings.general", {}, backend, sleep=NO_SLEEP)
        self.assertEqual((result.outcome, result.detail), ("precondition_failed", "frontmost"))
        self.assertEqual(backend.log, [])

    def test_two_matching_windows_are_ambiguous_and_a_missing_one_is_not_found(self):
        backend = TreeBackend([project(), project()], screen=SCREEN)
        self.assertEqual(run(REGISTRY, "track.focus", {"track": 0}, backend, sleep=NO_SLEEP).outcome, "ambiguous")
        backend = TreeBackend([project()], screen=SCREEN)
        self.assertEqual(run(REGISTRY, "bounce.confirm", {}, backend, sleep=NO_SLEEP).outcome, "not_found")
        self.assertEqual(run(REGISTRY, "track.focus", {"track": 99}, backend, sleep=NO_SLEEP).outcome, "not_found")
        self.assertEqual(run(REGISTRY, "no.such_flow", {}, backend).outcome, "unknown_flow")

    def test_popup_falls_from_an_unsettable_value_to_press_and_choose(self):
        backend = TreeBackend([self.settings()], screen=SCREEN)
        wanted = raw("settingsKeepCurrentProjectOpen")
        result = run(REGISTRY, "settings.set_startup_action", {"value": wanted}, backend, sleep=NO_SLEEP)
        self.assertEqual((result.outcome, result.path, result.observed), ("ok", 1, wanted), result.to_dict())
        self.assertEqual([a.status for a in result.attempts], ["not_settable", "ok"])


class OneActionPerPath(unittest.TestCase):
    def test_a_control_already_there_is_left_alone(self):
        window = project()
        control(window, 2, "AXCheckBox", "trackMuteButton").value = 1
        backend = TreeBackend([window], screen=SCREEN)
        result = run(REGISTRY, "track.set_mute", {"track": 2, "value": 1}, backend, sleep=NO_SLEEP)
        self.assertEqual((result.outcome, result.attempts), ("already", []))
        self.assertEqual(backend.log, [])

    def test_paths_run_in_registry_order_and_stop_at_the_first_that_reads_back(self):
        window = project()
        mute = control(window, 2, "AXCheckBox", "trackMuteButton")
        mute.attrs["ignores_press"] = True
        backend = TreeBackend([window], screen=SCREEN)
        backend.channels["mcu"] = lambda detail, params: toggle(mute) or True
        backend.channels["key_command"] = lambda detail, params: self.fail("a later path ran after success")
        result = run(REGISTRY, "track.set_mute", {"track": 2, "value": 1}, backend, sleep=NO_SLEEP)
        self.assertEqual([p["kind"] for p in REGISTRY.flows["track.set_mute"]["paths"]],
                         ["ax_action", "mcu", "key_command"])
        self.assertEqual((result.outcome, result.path), ("ok", 1), result.to_dict())
        self.assertEqual([(a.kind, a.status) for a in result.attempts], [("ax_action", "no_effect"), ("mcu", "ok")])
        self.assertEqual(len(presses(backend)), 1)

    def test_a_late_effect_is_not_answered_with_a_second_toggle(self):
        window = project()
        mute = control(window, 2, "AXCheckBox", "trackMuteButton")
        mute.on_press = lambda node: node.attrs.__setitem__("pending", 2)

        class Late(TreeBackend):
            def attr(self, element, name):
                if name == "AXValue" and element.attrs.get("pending"):
                    element.attrs["pending"] -= 1
                    if not element.attrs["pending"]:
                        element.value = 1
                return super().attr(element, name)

        backend = Late([window], screen=SCREEN)
        backend.channels["mcu"] = lambda detail, params: toggle(mute) or True
        result = run(REGISTRY, "track.set_mute", {"track": 2, "value": 1}, backend, sleep=NO_SLEEP, settle=1)
        self.assertEqual((result.outcome, result.path, result.detail), ("ok", 0, "late effect"), result.to_dict())
        self.assertEqual(did(backend, "send"), [])
        self.assertEqual(mute.value, 1)

    def test_no_path_working_is_failed_with_every_attempt_named(self):
        window = project()
        control(window, 2, "AXCheckBox", "trackMuteButton").on_press = None
        backend = TreeBackend([window], screen=SCREEN, frontmost=FINDER_PID)
        backend.channels["key_command"] = lambda detail, params: True
        result = run(REGISTRY, "track.set_mute", {"track": 2, "value": 1}, backend, sleep=NO_SLEEP)
        self.assertEqual(result.outcome, "failed")
        self.assertEqual([(a.kind, a.status) for a in result.attempts],
                         [("ax_action", "no_effect"), ("mcu", "unavailable"), ("key_command", "needs_frontmost"),
                          ("click", "no_effect")])
        self.assertEqual(did(backend, "send"), [], "a keystroke is not posted to another app")
        json.dumps(result.to_dict())

    def test_a_flow_without_readback_sends_once_and_says_it_is_unverified(self):
        backend = TreeBackend([project()], screen=SCREEN)
        backend.channels["key_command"] = lambda detail, params: True
        result = run(REGISTRY, "open_panel.commit_path", {}, backend, sleep=NO_SLEEP)
        self.assertEqual((result.outcome, result.path), ("sent_unverified", 0))
        self.assertEqual(did(backend, "send"), [("send", "key_command")])

    def test_a_swift_only_handler_is_reported_unsupported(self):
        result = run(REGISTRY, "transport.set_tempo", {}, TreeBackend([project()], screen=SCREEN), sleep=NO_SLEEP)
        self.assertEqual([a.status for a in result.attempts], ["unsupported"])


if __name__ == "__main__":
    unittest.main()
