#!/usr/bin/env python3
from __future__ import annotations

import os
import subprocess
import time
from ctypes import CDLL, POINTER, Structure, byref, c_bool, c_double, c_int64, c_size_t, c_uint16, c_uint32, c_uint64, c_void_p
from collections.abc import Callable
from typing import Final, Literal, NoReturn, Optional, TypedDict, Union

from logic_variants import (
    activate_logic,
    logic_process_osa,
    logic_process_osa_action,
    logic_process_osa_action_with_runner,
    logic_process_osa_with_runner,
)
from logic_ui_jxa import bounce_owner_document_source, bounce_project_snapshot_source, parse_jxa_json_result, run_jxa, save_panel_snapshot_source


RunJxa = Callable[..., subprocess.CompletedProcess[str]]
RunOsa = Callable[[str, float], str]


OSA_TIMEOUT_SEC: Final = 8.0
# Logic's own labels, in every language Logic ships, generated from AXLocalePolicy by
# `Scripts/locale_labels.py --write` and installed beside this file. They were six hand-typed
# tables here -- English and Korean, two of ten -- in a file `Scripts/install.sh` INSTALLS, so the
# bounce flow worked in two languages and no locale guard scanned it (#919).
from logic_ui_labels import (  # noqa: F401  (re-exported under the names this module used)
    BOUNCE_CONFIRM_BUTTONS,
    BOUNCE_DIALOG_KEYWORDS,
    BOUNCE_PROJECT_OR_SECTION,
    BOUNCE_SETTINGS_MARKERS,
    FILE_MENU_BAR_ITEM,
    SAVE_PANEL_CANCEL_BUTTONS,
    SAVE_PANEL_CONFIRM_BUTTONS,
)

# SAVE_PANEL_NAME_LABELS IS GONE, and that is the fix rather than an omission.
#
# It held the macOS save panel's field label -- `save as:` and two Korean spellings. AppKit owns
# that string, not Logic, so it is absent from all 24 corpora by construction and no LabelSet can
# carry it: the canon axis covers Logic's bundle and this panel is not Logic's.
#
# It sat in an AND with three other signals, so a two-language term capped the whole predicate at
# two languages. What actually identifies the panel is the BOUNCE button -- a save panel with a
# button named Bounce is this one -- and that is now seven languages. Dropping the label makes the
# identification work in every language those three signals do; keeping it made them all pointless
# outside English and Korean.
KCG_HID_EVENT_TAP: Final = 0
KCG_EVENT_LEFT_MOUSE_DOWN: Final = 1
KCG_EVENT_LEFT_MOUSE_UP: Final = 2
KCG_EVENT_KEYBOARD_DOWN: Final = True
KCG_EVENT_KEYBOARD_UP: Final = False
KCG_MOUSE_BUTTON_LEFT: Final = 0
KCG_MOUSE_EVENT_CLICK_STATE: Final = 1
KCG_EVENT_FLAG_MASK_SHIFT: Final = 0x00020000
KCG_EVENT_FLAG_MASK_CONTROL: Final = 0x00040000
KCG_EVENT_FLAG_MASK_ALTERNATE: Final = 0x00080000
KCG_EVENT_FLAG_MASK_COMMAND: Final = 0x00100000
MODIFIER_FLAGS: Final[dict[str, int]] = {
    "cmd": KCG_EVENT_FLAG_MASK_COMMAND,
    "command": KCG_EVENT_FLAG_MASK_COMMAND,
    "shift": KCG_EVENT_FLAG_MASK_SHIFT,
    "alt": KCG_EVENT_FLAG_MASK_ALTERNATE,
    "option": KCG_EVENT_FLAG_MASK_ALTERNATE,
    "ctrl": KCG_EVENT_FLAG_MASK_CONTROL,
    "control": KCG_EVENT_FLAG_MASK_CONTROL,
}
KEY_CODES: Final[dict[str, int]] = {
    "a": 0x00,
    "delete": 0x33,
    "return": 0x24,
    "enter": 0x24,
    "escape": 0x35,
    "esc": 0x35,
    "space": 0x31,
    "tab": 0x30,
}


class SavePanelSnapshotOk(TypedDict):
    status: Literal["ok"]
    button_names: list[str]
    text_field_names: list[str]
    text_field_count: int
    static_texts: list[str]


class SavePanelSnapshotMissingFrontWindow(TypedDict):
    status: Literal["missing_front_window"]


class SavePanelSnapshotErrorBase(TypedDict):
    status: Literal["error"]


class SavePanelSnapshotError(SavePanelSnapshotErrorBase, total=False):
    reason: str
    stderr: str
    stdout: str


SavePanelSnapshot = Union[
    SavePanelSnapshotOk,
    SavePanelSnapshotMissingFrontWindow,
    SavePanelSnapshotError,
]


class BounceFocusDiagnostics(TypedDict):
    frontmost_app: Optional[str]
    logic_front_window: Optional[str]
    logic_front_sheet: Optional[str]
    logic_window_names: list[str]
    save_panel_snapshot: SavePanelSnapshot


class CGPoint(Structure):
    _fields_ = [("x", c_double), ("y", c_double)]


class NativeCGEventDriver:
    def __init__(self) -> None:
        app_services = CDLL("/System/Library/Frameworks/ApplicationServices.framework/ApplicationServices")
        core_foundation = CDLL("/System/Library/Frameworks/CoreFoundation.framework/CoreFoundation")

        self._mouse_event = app_services.CGEventCreateMouseEvent
        self._mouse_event.argtypes = [c_void_p, c_uint32, CGPoint, c_uint32]
        self._mouse_event.restype = c_void_p

        self._keyboard_event = app_services.CGEventCreateKeyboardEvent
        self._keyboard_event.argtypes = [c_void_p, c_uint16, c_bool]
        self._keyboard_event.restype = c_void_p

        self._keyboard_unicode = app_services.CGEventKeyboardSetUnicodeString
        self._keyboard_unicode.argtypes = [c_void_p, c_size_t, POINTER(c_uint16)]
        self._keyboard_unicode.restype = None

        self._set_integer = app_services.CGEventSetIntegerValueField
        self._set_integer.argtypes = [c_void_p, c_uint32, c_int64]
        self._set_integer.restype = None

        self._set_flags = app_services.CGEventSetFlags
        self._set_flags.argtypes = [c_void_p, c_uint64]
        self._set_flags.restype = None

        self._post = app_services.CGEventPost
        self._post.argtypes = [c_uint32, c_void_p]
        self._post.restype = None

        self._release = core_foundation.CFRelease
        self._release.argtypes = [c_void_p]
        self._release.restype = None

        self._held_flags = 0

    def click(self, x: int, y: int) -> bool:
        point = CGPoint(float(x), float(y))
        return self._post_mouse(KCG_EVENT_LEFT_MOUSE_DOWN, point) and self._post_mouse(KCG_EVENT_LEFT_MOUSE_UP, point)

    def key_down(self, key: str) -> bool:
        flag = MODIFIER_FLAGS.get(key.lower())
        if flag is None:
            return self._post_key_name(key, key_down=True)
        self._held_flags |= flag
        return True

    def key_up(self, key: str) -> bool:
        flag = MODIFIER_FLAGS.get(key.lower())
        if flag is None:
            return self._post_key_name(key, key_down=False)
        self._held_flags &= ~flag
        return True

    def key_press(self, key: str) -> bool:
        return self._post_key_name(key, key_down=True) and self._post_key_name(key, key_down=False)

    def reset_modifiers(self) -> None:
        self._held_flags = 0

    def type_text(self, text: str) -> bool:
        for character in text:
            if self._held_flags:
                key_code = KEY_CODES.get(character.lower())
                if key_code is None:
                    return False
                if not self._post_key_code(key_code, key_down=True) or not self._post_key_code(key_code, key_down=False):
                    return False
                continue
            if not self._post_unicode_character(character):
                return False
        return True

    def _post_mouse(self, event_type: int, point: CGPoint) -> bool:
        event = self._mouse_event(None, event_type, point, KCG_MOUSE_BUTTON_LEFT)
        if not event:
            return False
        try:
            self._set_integer(event, KCG_MOUSE_EVENT_CLICK_STATE, 1)
            self._post(KCG_HID_EVENT_TAP, event)
            return True
        finally:
            self._release(event)

    def _post_key_name(self, key: str, *, key_down: bool) -> bool:
        key_code = KEY_CODES.get(key.lower())
        if key_code is None:
            return False
        return self._post_key_code(key_code, key_down=key_down)

    def _post_key_code(self, key_code: int, *, key_down: bool) -> bool:
        event = self._keyboard_event(None, c_uint16(key_code), key_down)
        if not event:
            return False
        try:
            self._set_flags(event, c_uint64(self._held_flags))
            self._post(KCG_HID_EVENT_TAP, event)
            return True
        finally:
            self._release(event)

    def _post_unicode_character(self, character: str) -> bool:
        encoded = character.encode("utf-16-le")
        units = (c_uint16 * (len(encoded) // 2)).from_buffer_copy(encoded)
        down = self._keyboard_event(None, 0, KCG_EVENT_KEYBOARD_DOWN)
        up = self._keyboard_event(None, 0, KCG_EVENT_KEYBOARD_UP)
        if not down or not up:
            if down:
                self._release(down)
            if up:
                self._release(up)
            return False
        try:
            self._keyboard_unicode(down, len(units), units)
            self._keyboard_unicode(up, len(units), units)
            self._post(KCG_HID_EVENT_TAP, down)
            self._post(KCG_HID_EVENT_TAP, up)
            return True
        finally:
            self._release(down)
            self._release(up)


_NATIVE_DRIVER: NativeCGEventDriver | None = None


def _native_driver() -> NativeCGEventDriver:
    global _NATIVE_DRIVER
    if _NATIVE_DRIVER is None:
        _NATIVE_DRIVER = NativeCGEventDriver()
    return _NATIVE_DRIVER


def send_ui_events(*commands: str, driver: NativeCGEventDriver | None = None) -> bool:
    event_driver = driver if driver is not None else _native_driver()
    try:
        for command in commands:
            prefix, separator, payload = command.partition(":")
            if separator != ":":
                return False
            if prefix == "c":
                try:
                    x_raw, y_raw = payload.split(",", 1)
                    if not event_driver.click(int(x_raw), int(y_raw)):
                        return False
                except ValueError:
                    return False
            elif prefix == "kd":
                if not event_driver.key_down(payload):
                    return False
            elif prefix == "ku":
                if not event_driver.key_up(payload):
                    return False
            elif prefix == "kp":
                if not event_driver.key_press(payload):
                    return False
            elif prefix == "t":
                if not event_driver.type_text(payload):
                    return False
            else:
                return False
        return True
    finally:
        event_driver.reset_modifiers()


def osa(script: str, timeout: float = OSA_TIMEOUT_SEC) -> str:
    try:
        result = subprocess.run(
            ["/usr/bin/osascript", "-e", script],
            capture_output=True,
            text=True,
            timeout=timeout,
        )
    except (FileNotFoundError, subprocess.TimeoutExpired):
        return ""
    return result.stdout.strip()


def _process_body(
    body: str,
    *,
    run_osa: RunOsa = osa,
    timeout_sec: float = OSA_TIMEOUT_SEC,
    action: bool = False,
) -> str:
    if action:
        if run_osa is osa:
            logic_process_osa_action(body, timeout_sec=timeout_sec)
            return ""
        return logic_process_osa_action_with_runner(body, run_osa, timeout_sec=timeout_sec)
    if run_osa is osa:
        return logic_process_osa(body, timeout_sec=timeout_sec)
    return logic_process_osa_with_runner(body, run_osa, timeout_sec=timeout_sec)


def _logic_front_container_name(container: str, run_osa: RunOsa = osa) -> str:
    return _process_body(
        f"""try
    return name of {container}
on error
    return ""
end try""",
        run_osa=run_osa,
    )


def logic_front_window_name(run_osa: RunOsa = osa) -> str: return _logic_front_container_name("front window", run_osa)


def logic_front_sheet_name(run_osa: RunOsa = osa) -> str: return _logic_front_container_name("sheet 1 of front window", run_osa)


def bounce_dialog_present(run_osa: RunOsa = osa) -> bool:
    hay = " ".join(
        name.lower()
        for name in (logic_front_window_name(run_osa), logic_front_sheet_name(run_osa))
        if name
    )
    return any(keyword in hay for keyword in BOUNCE_DIALOG_KEYWORDS)


def bounce_project_identity(run_jxa_fn: RunJxa = run_jxa) -> Optional[tuple[int, str]]:
    """Positive saved-project observation; dialogs, sheets and failed reads stay unknown."""
    try:
        result = run_jxa_fn(bounce_project_snapshot_source())
    except (OSError, subprocess.TimeoutExpired):
        return None
    if result.returncode != 0:
        return None
    snapshot = parse_jxa_json_result(result)
    pid = snapshot.get("process_id")
    document = snapshot.get("document")
    if (snapshot.get("status") != "ok" or snapshot.get("role") != "AXWindow"
            or snapshot.get("subrole") != "AXStandardWindow"
            or type(snapshot.get("sheet_count")) is not int or snapshot["sheet_count"] != 0
            or type(pid) is not int or pid <= 0
            or not isinstance(document, str) or not document.startswith("file:///")):
        return None
    return pid, document


def bounce_owner_identity(run_jxa_fn: RunJxa = run_jxa) -> Optional[tuple[int, str]]:
    """(pid, document) of the project that owns the open Bounce UI, or None when it cannot be read."""
    try:
        result = run_jxa_fn(bounce_owner_document_source())
    except (OSError, subprocess.TimeoutExpired):
        return None
    if result.returncode != 0:
        return None
    snapshot = parse_jxa_json_result(result)
    pid, document = snapshot.get("process_id"), snapshot.get("document")
    if (snapshot.get("status") != "ok" or type(pid) is not int or pid <= 0
            or not isinstance(document, str) or not document.startswith("file:///")):
        return None
    return pid, document


def _string_items(values) -> list[str]:
    if isinstance(values, list):
        return [value.strip() for value in values if isinstance(value, str) and value.strip()]
    return []


def _unreachable_status(status: str) -> NoReturn: raise AssertionError(f"unexpected snapshot status: {status}")


def _coerce_save_panel_snapshot(raw_snapshot) -> SavePanelSnapshot:
    if not isinstance(raw_snapshot, dict):
        return {"status": "error", "reason": "invalid_snapshot_payload"}

    status = raw_snapshot.get("status")
    if status == "ok":
        text_field_count = raw_snapshot.get("text_field_count")
        return {
            "status": "ok",
            "button_names": _string_items(raw_snapshot.get("button_names")),
            "text_field_names": _string_items(raw_snapshot.get("text_field_names")),
            "text_field_count": text_field_count if isinstance(text_field_count, int) else 0,
            "static_texts": _string_items(raw_snapshot.get("static_texts")),
        }
    if status == "missing_front_window":
        return {"status": "missing_front_window"}
    if status == "error":
        snapshot: SavePanelSnapshotError = {"status": "error"}
        reason = raw_snapshot.get("reason")
        stderr = raw_snapshot.get("stderr")
        stdout = raw_snapshot.get("stdout")
        if isinstance(reason, str) and reason:
            snapshot["reason"] = reason
        if isinstance(stderr, str) and stderr:
            snapshot["stderr"] = stderr
        if isinstance(stdout, str) and stdout:
            snapshot["stdout"] = stdout
        return snapshot
    return {"status": "error", "reason": "invalid_snapshot_payload"}


def save_panel_snapshot(run_jxa_fn: RunJxa = run_jxa) -> SavePanelSnapshot:
    try:
        result = run_jxa_fn(save_panel_snapshot_source())
    except (FileNotFoundError, subprocess.TimeoutExpired) as error:
        return {"status": "error", "reason": "jxa_probe_failed", "stderr": str(error)}
    return _coerce_save_panel_snapshot(parse_jxa_json_result(result))


def _normalized_strings(values: list[str]) -> list[str]:
    """AX readings, lowercased, to be compared against the generated tables.

    `logic_ui_labels` emits its values already folded, so every comparison in this file is
    folded-against-folded and no call site has to remember to lower one side. One did and one did
    not before the tables were generated, which is the shape of inconsistency that works until the
    day a label has a capital in one language and not another.
    """
    return [value.lower() for value in values]


def save_panel_present(run_jxa_fn: RunJxa = run_jxa) -> bool:
    snapshot = save_panel_snapshot(run_jxa_fn=run_jxa_fn)
    status = snapshot["status"]
    if status == "ok":
        button_names, text_field_names, static_texts, has_text_field = _snapshot_parts(snapshot)
        has_confirm = any(label in button_names for label in SAVE_PANEL_CONFIRM_BUTTONS)
        has_cancel = any(label in button_names for label in SAVE_PANEL_CANCEL_BUTTONS)
        del text_field_names, static_texts
        return has_text_field and has_confirm and has_cancel
    if status == "error" or status == "missing_front_window":
        return False
    return _unreachable_status(status)


def _snapshot_parts(snapshot: SavePanelSnapshotOk) -> tuple[list[str], list[str], list[str], bool]:
    button_names = _normalized_strings(snapshot["button_names"])
    text_field_names = _normalized_strings(snapshot["text_field_names"])
    static_texts = _normalized_strings(snapshot["static_texts"])
    return button_names, text_field_names, static_texts, bool(text_field_names) or snapshot["text_field_count"] > 0


def bounce_settings_present(run_jxa_fn: RunJxa = run_jxa) -> bool:
    snapshot = save_panel_snapshot(run_jxa_fn=run_jxa_fn)
    status = snapshot["status"]
    if status == "ok":
        button_names, _, static_texts, has_text_field = _snapshot_parts(snapshot)
        has_confirm = any(label in button_names for label in BOUNCE_CONFIRM_BUTTONS)
        has_cancel = any(label in button_names for label in SAVE_PANEL_CANCEL_BUTTONS)
        has_marker = any(any(marker in text for marker in BOUNCE_SETTINGS_MARKERS) for text in static_texts)
        return not has_text_field and has_confirm and has_cancel and has_marker
    if status == "error" or status == "missing_front_window":
        return False
    return _unreachable_status(status)


def wait_for_bounce_dialog(run_osa: RunOsa = osa, sleep_fn: Callable[[float], None] = time.sleep) -> bool:
    for _ in range(10):
        if bounce_dialog_present(run_osa):
            return True
        sleep_fn(0.5)
    return False


def _applescript_list(values: tuple) -> str:
    """An AppleScript list literal from a label table.

    The quotes are the only thing that needs escaping: these are Logic's own labels, generated from
    AXLocalePolicy, and none of them contains a backslash. A label that did would need more than
    this, and `check-shipped-python-has-no-ui-literals.py` is what would put it here.
    """
    return "{" + ", ".join('"' + v.replace('"', '\\"') + '"' for v in values) + "}"


def open_bounce_dialog_via_menu(run_osa: RunOsa = osa) -> bool:
    # The two English-and-Korean fallback chains this used to carry are one loop over three
    # generated tables. It clicked `메뉴 바 항목 "파일"` and fell back to `"File"`, so the menu was
    # reachable in two languages and the other eight got the `on error` path twice and gave up.
    script = (
        "set frontmost to true\n"
        f"repeat with barName in {_applescript_list(FILE_MENU_BAR_ITEM)}\n"
        f"    repeat with bounceName in {_applescript_list(BOUNCE_DIALOG_KEYWORDS)}\n"
        f"        repeat with targetName in {_applescript_list(BOUNCE_PROJECT_OR_SECTION)}\n"
        "            try\n"
        "                click menu item (targetName as text) of menu 1 of menu item "
        "(bounceName as text) of menu 1 of menu bar item (barName as text) of menu bar 1\n"
        "                return \"ok\"\n"
        "            end try\n"
        "        end repeat\n"
        "    end repeat\n"
        "end repeat\n"
        "return \"\""
    )
    result = _process_body(
        script,
        run_osa=run_osa,
    )
    return result == "ok"


def bounce_focus_diagnostics(
    run_osa: RunOsa = osa,
    run_jxa_fn: RunJxa = run_jxa,
) -> BounceFocusDiagnostics:
    logic_window_names = _process_body(
        """try
    set AppleScript's text item delimiters to linefeed
    return name of windows as text
on error
    return ""
end try""",
        run_osa=run_osa,
    )
    frontmost_app = run_osa(
        '''
        tell application "System Events"
            try
                return name of first application process whose frontmost is true
            on error
                return ""
            end try
        end tell
        ''',
        OSA_TIMEOUT_SEC,
    ).strip()
    return {
        "frontmost_app": frontmost_app or None,
        "logic_front_window": logic_front_window_name(run_osa) or None,
        "logic_front_sheet": logic_front_sheet_name(run_osa) or None,
        "logic_window_names": [name for name in logic_window_names.splitlines() if name.strip()],
        "save_panel_snapshot": save_panel_snapshot(run_jxa_fn=run_jxa_fn),
    }


def open_bounce_dialog(
    run_osa: RunOsa = osa,
    sleep_fn: Callable[[float], None] = time.sleep,
    *,
    activate_fn: Callable[[], bool] = activate_logic,
) -> tuple[bool, list[str]]:
    strategies = ["key_command"]
    activate_fn()
    sleep_fn(0.8)
    _process_body("key code 11 using {command down}", run_osa=run_osa, action=True)
    if wait_for_bounce_dialog(run_osa=run_osa, sleep_fn=sleep_fn):
        return True, strategies
    strategies.append("file_menu")
    if open_bounce_dialog_via_menu(run_osa) and wait_for_bounce_dialog(run_osa=run_osa, sleep_fn=sleep_fn):
        return True, strategies
    return False, strategies


def click_bounce_settings_confirm(
    labels: tuple[str, ...] = BOUNCE_CONFIRM_BUTTONS,
    run_osa: RunOsa = osa,
    run_jxa_fn: RunJxa = run_jxa,
    sleep_fn: Callable[[float], None] = time.sleep,
) -> bool:
    # #1695: right after the last popup choice the settings sheet can read as absent for a moment
    # (en-US, first two calls). Poll for a bounded 3 s before calling the button missing.
    for attempt in range(12):
        if bounce_settings_present(run_jxa_fn=run_jxa_fn):
            break
        if attempt == 11:
            return False
        sleep_fn(0.25)
    for container in ("sheet 1 of front window", "front window"):
        for label in labels:
            if not bounce_settings_present(run_jxa_fn=run_jxa_fn):
                return False
            result = _process_body(
                f"""try
    click button "{label}" of {container}
    return "ok"
on error
    return ""
end try""",
                run_osa=run_osa,
            )
            if result == "ok":
                return True
    return False


# --------------------------------------------------------------------------------------------------
# #1695: the PCM contract. Every control is found by a generated label table or an AX identifier,
# never by a coordinate; every setting is read back after it is made.
# --------------------------------------------------------------------------------------------------
from logic_ui_labels import (  # noqa: E402
    BOUNCE_ADD_TO_PROJECT,
    BOUNCE_BIT_DEPTH_POPUP,
    BOUNCE_FILE_TYPE_AIFF,
    BOUNCE_FILE_TYPE_CAF,
    BOUNCE_FILE_TYPE_POPUP,
    BOUNCE_FILE_TYPE_WAV,
    BOUNCE_PCM_DESTINATION,
    BOUNCE_SAMPLE_RATE_POPUP,
)
import re  # noqa: E402

#: Logic's cycle toggle in the control bar. An AX identifier, the same in every language.
CYCLE_BUTTON_IDENTIFIER: Final = "controlBar/cycleButton"
FILE_TYPE_ITEMS: Final[dict[str, tuple[str, ...]]] = {
    "wav": BOUNCE_FILE_TYPE_WAV, "aiff": BOUNCE_FILE_TYPE_AIFF, "caf": BOUNCE_FILE_TYPE_CAF,
}
_SETTINGS_GROUP: Final = "group 1 of front window"


def match_file_type_item(items: list[str], file_type: str) -> Optional[str]:
    wanted = FILE_TYPE_ITEMS.get(file_type, ())
    hits = [item for item in items if item.strip().lower() in wanted]
    return hits[0] if len(hits) == 1 else None


def bit_depth_of_item(item: str) -> Optional[str]:
    """The leading digits of a bit-depth item, in any language; Logic offers 32 bit only as float."""
    m = re.match(r"\s*(\d+)", item)
    if not m:
        return None
    bits = int(m.group(1))
    return f"{bits}f" if bits == 2 ** 5 else str(bits)


def sample_rate_of_item(item: str) -> Optional[int]:
    """The leading number of a sample-rate item in kHz (either decimal mark), as Hz."""
    m = re.match(r"\s*(\d+(?:[.,]\d+)?)", item)
    if not m:
        return None
    return int(round(float(m.group(1).replace(",", ".")) * 1000))


def match_bit_depth_item(items: list[str], bit_depth: str) -> Optional[str]:
    hits = [item for item in items if bit_depth_of_item(item) == bit_depth]
    return hits[0] if len(hits) == 1 else None


def match_sample_rate_item(items: list[str], sample_rate: int) -> Optional[str]:
    hits = [item for item in items if sample_rate_of_item(item) == sample_rate]
    return hits[0] if len(hits) == 1 else None


def _as_quote(value: str) -> str:
    return '"' + value.replace("\\", "\\\\").replace('"', '\\"') + '"'


def _popup_index(labels: tuple[str, ...], run_osa: RunOsa = osa) -> int:
    raw = _process_body(
        "try\n"
        "    set i to 0\n"
        f"    repeat with pb in pop up buttons of {_SETTINGS_GROUP}\n"
        "        set i to i + 1\n"
        "        set n to \"\"\n"
        "        try\n            set n to name of pb as text\n        end try\n"
        f"        if {_applescript_list(labels)} contains n then return i as text\n"
        "    end repeat\n"
        "end try\n"
        "return \"0\"", run_osa=run_osa)
    return int(raw) if raw.isdigit() else 0


def _popup_ref(labels: tuple[str, ...], run_osa: RunOsa = osa) -> str:
    # The popup's AX name is its label (`파일 유형:`); its description is the generic role text.
    # Index 0 is refused by AppleScript at use, so an unresolved popup reads as nothing.
    index = _popup_index(labels, run_osa)
    return f"pop up button {index} of {_SETTINGS_GROUP}" if index > 0 else "missing value"


def popup_value(labels: tuple[str, ...], run_osa: RunOsa = osa) -> str:
    return _process_body(f"try\n    return value of {_popup_ref(labels, run_osa)}\non error\n    return \"\"\nend try",
                         run_osa=run_osa)


def popup_items(labels: tuple[str, ...], run_osa: RunOsa = osa,
                sleep_fn: Callable[[float], None] = time.sleep) -> list[str]:
    """Open the popup, read its item names, close it with Escape (which chooses nothing)."""
    _process_body(f"try\n    perform action \"AXPress\" of {_popup_ref(labels, run_osa)}\nend try", run_osa=run_osa)
    sleep_fn(0.6)
    raw = _process_body(
        "try\n    set AppleScript's text item delimiters to linefeed\n"
        f"    return (name of menu items of menu 1 of {_popup_ref(labels, run_osa)}) as text\n"
        "on error\n    return \"\"\nend try", run_osa=run_osa)
    _process_body("key code 53", run_osa=run_osa, action=True)
    sleep_fn(0.4)
    return [line for line in raw.splitlines() if line.strip() and line.strip() != "missing value"]


def choose_popup_item(labels: tuple[str, ...], item: str, run_osa: RunOsa = osa,
                      sleep_fn: Callable[[float], None] = time.sleep) -> bool:
    if popup_value(labels, run_osa) == item:
        return True
    _process_body(f"try\n    perform action \"AXPress\" of {_popup_ref(labels, run_osa)}\nend try", run_osa=run_osa)
    sleep_fn(0.6)
    _process_body(f"try\n    click menu item {_as_quote(item)} of menu 1 of {_popup_ref(labels, run_osa)}\nend try",
                  run_osa=run_osa)
    sleep_fn(0.6)
    return popup_value(labels, run_osa) == item


def set_checkbox_by_label(labels: tuple[str, ...], container: str, want: bool, run_osa: RunOsa = osa) -> str:
    """Set the one checkbox in `container` whose name or description is a label; return its read-back
    value ("1"/"0") or what went wrong."""
    body = (
        "set hits to {}\n"
        f"repeat with cb in checkboxes of {container}\n"
        "    set n to \"\"\n"
        "    set d to \"\"\n"
        "    try\n        set n to name of cb as text\n    end try\n"
        "    try\n        set d to description of cb as text\n    end try\n"
        f"    if ({_applescript_list(labels)} contains n) or ({_applescript_list(labels)} contains d) then "
        "set end of hits to contents of cb\n"
        "end repeat\n"
        "if (count of hits) is not 1 then return \"count:\" & (count of hits)\n"
        "set cb to item 1 of hits\n"
        f"if (value of cb as integer) is not {1 if want else 0} then click cb\n"
        "delay 0.3\n"
        "return (value of cb as integer) as text"
    )
    return _process_body(f"try\n{body}\non error e\n    return \"error:\" & e\nend try", run_osa=run_osa)


def set_only_pcm_destination(run_osa: RunOsa = osa) -> bool:
    """Turn the Uncompressed destination row on and every other destination row off."""
    body = (
        "set out to \"\"\n"
        "set hits to 0\n"
        "repeat with r in rows of table 1 of scroll area 1 of front window\n"
        "    set cb to checkbox 1 of UI element 1 of r\n"
        f"    set isPcm to (description of cb is in {_applescript_list(BOUNCE_PCM_DESTINATION)})\n"
        "    if isPcm then set hits to hits + 1\n"
        "    set wantValue to 0\n"
        "    if isPcm then set wantValue to 1\n"
        "    if (value of cb as integer) is not wantValue then click cb\n"
        "    delay 0.2\n"
        "    if (value of cb as integer) is not wantValue then return \"unset\"\n"
        "end repeat\n"
        "if hits is not 1 then return \"pcm_rows:\" & hits\n"
        "return \"ok\""
    )
    return _process_body(f"try\n{body}\non error e\n    return \"error:\" & e\nend try", run_osa=run_osa) == "ok"


def configure_pcm_settings(file_type: str, bit_depth: str, sample_rate: int, run_osa: RunOsa = osa,
                           sleep_fn: Callable[[float], None] = time.sleep) -> tuple[bool, dict]:
    """Set destination, file type, bit depth and sample rate on the open Bounce dialog.

    Returns (ok, report). The report carries what each popup offered and what it reads after the
    choice, so a refusal says which control did not take the value.
    """
    report: dict = {}
    if not set_only_pcm_destination(run_osa):
        report["failed"] = "pcm_destination"
        return False, report
    sleep_fn(0.5)
    report["add_to_project"] = set_checkbox_by_label(BOUNCE_ADD_TO_PROJECT, _SETTINGS_GROUP, False, run_osa)
    if report["add_to_project"] != "0":
        report["failed"] = "add_to_project"
        return False, report
    steps = (
        ("file_type", BOUNCE_FILE_TYPE_POPUP, lambda items: match_file_type_item(items, file_type)),
        ("bit_depth", BOUNCE_BIT_DEPTH_POPUP, lambda items: match_bit_depth_item(items, bit_depth)),
        ("sample_rate", BOUNCE_SAMPLE_RATE_POPUP, lambda items: match_sample_rate_item(items, sample_rate)),
    )
    for name, labels, match in steps:
        items = popup_items(labels, run_osa, sleep_fn)
        report[f"{name}_items"] = items
        item = match(items)
        if item is None:
            report["failed"] = f"{name}_not_offered"
            return False, report
        if not choose_popup_item(labels, item, run_osa, sleep_fn):
            report["failed"] = f"{name}_not_set"
            report[f"{name}_value"] = popup_value(labels, run_osa)
            return False, report
        report[f"{name}_value"] = item
    return True, report


def cycle_state(run_osa: RunOsa = osa) -> Optional[bool]:
    raw = _process_body(_cycle_body("return"), run_osa=run_osa)
    return {"1": True, "0": False}.get(raw)


def set_cycle(enabled: bool, run_osa: RunOsa = osa) -> Optional[bool]:
    """Set Logic's cycle toggle (found by AX identifier); returns the state read back."""
    _process_body(_cycle_body(f"if (value of c as integer) is not {1 if enabled else 0} then click c\n"
                              "delay 0.4\nreturn"), run_osa=run_osa)
    return cycle_state(run_osa)


def _cycle_body(action: str) -> str:
    return (
        "try\n"
        "    repeat with g in groups of toolbar 1 of (first window whose subrole is \"AXStandardWindow\")\n"
        "        repeat with c in checkboxes of g\n"
        f"            if value of attribute \"AXIdentifier\" of c is {_as_quote(CYCLE_BUTTON_IDENTIFIER)} then\n"
        f"                {action} (value of c as integer) as text\n"
        "            end if\n"
        "        end repeat\n"
        "    end repeat\n"
        "end try\n"
        "return \"\""
    )


def _wait(predicate: Callable[[], bool], seconds: float, sleep_fn: Callable[[float], None] = time.sleep) -> bool:
    end = time.monotonic() + seconds
    while time.monotonic() < end:
        if predicate():
            return True
        sleep_fn(0.25)
    return predicate()


#: macOS save-panel AX identifiers, measured on Logic 13.0 (7801) / macOS 26, ko-KR 2026-12-08. They are
#: AppKit's and the same in every language, so no label table is involved.
SAVE_PANEL_NAME_FIELD_ID: Final = "saveAsNameTextField"
SAVE_PANEL_OK_BUTTON_ID: Final = "OKButton"
SAVE_PANEL_WHERE_POPUP_ID: Final = "where popup"
GOTO_SHEET_ID: Final = "GoToWindow"
GOTO_PATH_FIELD_ID: Final = "PathTextField"
_PANEL: Final = "splitter group 1 of front window"


_PLURAL: Final = {"text field": "text fields", "button": "buttons", "pop up button": "pop up buttons",
                   "sheet": "sheets"}


def _by_id(kind: str, identifier: str, container: str = _PANEL, run_osa: RunOsa = osa) -> str:
    """`<kind> N of <container>` for the element whose AXIdentifier is `identifier` (N=0 when none)."""
    raw = _process_body(
        "try\n"
        "    set i to 0\n"
        f"    repeat with e in {_PLURAL[kind]} of {container}\n"
        "        set i to i + 1\n"
        "        try\n"
        f"            if (value of attribute \"AXIdentifier\" of e) is {_as_quote(identifier)} then return i as text\n"
        "        end try\n"
        "    end repeat\n"
        "end try\n"
        "return \"0\"", run_osa=run_osa)
    index = int(raw) if raw.isdigit() else 0
    return f"{kind} {index} of {container}" if index > 0 else "missing value"


def _goto_sheet(run_osa: RunOsa = osa) -> str:
    return _by_id("sheet", GOTO_SHEET_ID, "front window", run_osa)


def _read(ref: str, run_osa: RunOsa) -> str:
    return _process_body(f"try\n    return value of {ref}\non error\n    return \"\"\nend try", run_osa=run_osa)


def _exists(ref: str, run_osa: RunOsa) -> bool:
    return _process_body(f"try\n    return exists {ref}\non error\n    return false\nend try", run_osa=run_osa) == "true"


def where_names_folder(where: str, folder: str) -> bool:
    """A positive, non-empty Where reading equal to the (unique, request-owned) folder's name."""
    base = os.path.basename(folder.rstrip("/"))
    return bool(where) and bool(base) and where == base


def name_field_holds(value: str, name: str) -> bool:
    """The literal stem, or the stem plus the expected extension; a dotted stem is never split."""
    return value in (os.path.splitext(name)[0], name)


def set_save_panel_destination(folder: str, name: str, run_osa: RunOsa = osa,
                               sleep_fn: Callable[[float], None] = time.sleep) -> tuple[bool, dict]:
    """Point the bounce save panel at `folder` through its Go To Folder sheet and name the file.

    No click lands on a coordinate: the folder goes through the sheet macOS opens for Cmd-Shift-G,
    the name through `saveAsNameTextField`, and both are read back (the Where popup must then name
    the folder).
    """
    stem = os.path.splitext(name)[0]
    report: dict = {}
    _process_body("key code 5 using {command down, shift down}", run_osa=run_osa, action=True)
    if not _wait(lambda: _exists(_goto_sheet(run_osa), run_osa), 4.0, sleep_fn):
        report["failed"] = "goto_sheet_did_not_appear"
        return False, report
    field = _by_id("text field", GOTO_PATH_FIELD_ID, _goto_sheet(run_osa), run_osa)
    folder_text = folder.rstrip("/") + "/"
    _process_body(f"try\n    set value of {field} to {_as_quote(folder_text)}\nend try", run_osa=run_osa)
    sleep_fn(0.4)
    report["goto_value"] = _read(field, run_osa)
    if report["goto_value"] != folder_text:
        _process_body("key code 53", run_osa=run_osa, action=True)
        report["failed"] = "goto_value_not_set"
        return False, report
    _process_body("key code 36", run_osa=run_osa, action=True)
    if not _wait(lambda: not _exists(_goto_sheet(run_osa), run_osa), 4.0, sleep_fn):
        report["failed"] = "goto_sheet_did_not_close"
        return False, report
    sleep_fn(0.5)
    report["where"] = _read(_by_id("pop up button", SAVE_PANEL_WHERE_POPUP_ID, _PANEL, run_osa), run_osa)
    # `folder` is the request-owned staging folder with a unique name, so a positive, non-empty match of
    # the Where popup identifies it; an unread or unrelated folder never matches.
    if not where_names_folder(report["where"], folder):
        report["failed"] = "destination_not_selected"
        return False, report
    name_field = _by_id("text field", SAVE_PANEL_NAME_FIELD_ID, _PANEL, run_osa)
    _process_body(f"try\n    set value of {name_field} to {_as_quote(stem)}\nend try", run_osa=run_osa)
    sleep_fn(0.4)
    report["name_value"] = _read(name_field, run_osa)
    # The literal stem, or the stem with the expected extension; never a split of a dotted name.
    if not name_field_holds(report["name_value"], name):
        report["failed"] = "name_not_set"
        return False, report
    return True, report


def click_save_panel_confirm(run_osa: RunOsa = osa) -> bool:
    result = _process_body(
        f"try\n    click {_by_id('button', SAVE_PANEL_OK_BUTTON_ID, _PANEL, run_osa)}\n    return \"ok\"\non error\n    return \"\"\nend try",
        run_osa=run_osa)
    return result == "ok"


def cancel_open_bounce_ui(seconds: float = 15.0, sleep_fn: Callable[[float], None] = time.sleep) -> bool:
    """Escape out of whatever bounce UI is open -- settings, save panel or the render's progress --
    until the project window is unobstructed again."""
    end = time.monotonic() + seconds
    while time.monotonic() < end:
        if bounce_project_identity() is not None:
            return True
        _process_body("key code 53", action=True)
        sleep_fn(0.6)
    return bounce_project_identity() is not None
