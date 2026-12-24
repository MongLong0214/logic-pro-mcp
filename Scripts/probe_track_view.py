"""Read-only Logic AX probe. No focus changes, actions, AXHelp or writes."""
from livekit.logic_live_ax import AX, logic_pid, matches

pid = logic_pid()
if not pid:
    raise SystemExit("Logic is not running")
ax = AX()
app = ax.f["AXUIElementCreateApplication"](pid)
windows = ax.value(app, "AXWindows")
if not windows:
    raise SystemExit("No AX windows. Check Accessibility access.")


def walk(node, path, window, detail=False):
    role = ax.value(node, "AXRole")
    desc = str(ax.value(node, "AXDescription") or "")
    path += "/" + str(role)
    rail = matches(desc, "trackHeadersDescription")
    bar = matches(desc, "controlBarGroupLabel")
    detail = detail or rail or bar
    if detail or role in ("AXSplitGroup", "AXScrollArea", "AXScrollBar", "AXCheckBox",
                          "AXPopUpButton", "AXRow") or "가리" in desc or "Hide" in desc:
        print(path, repr(desc), "frame", ax.frame(node), "window", ax.value(node, "AXWindow") == window,
              *(f"{key}={ax.value(node, key)!s}" for key in
                ("AXTitle", "AXValue", "AXEnabled", "AXIdentifier", "AXOrientation")))
    if role in ("AXTable", "AXOutline", "AXTextField", "AXTextArea") or path.count("/") >= 20:
        return
    for i, child in enumerate(ax.children(node)):
        walk(child, path + f"[{i}]", window, detail)


for i, window in enumerate(windows):
    close = ax.value(window, "AXCloseButton")
    print("window", i, "edited", ax.value(close, "AXEdited") if close else None)
    walk(window, str(i), window)
