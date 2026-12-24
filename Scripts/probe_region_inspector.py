"""Read-only Logic AX snapshot. No actions, focus changes or AXHelp."""
from livekit.logic_live_ax import AX, logic_pid

pid = logic_pid()
if not pid:
    raise SystemExit("Logic is not running")
ax = AX()
app = ax.f["AXUIElementCreateApplication"](pid)
window = ax.value(app, "AXMainWindow")
if not window:
    raise SystemExit("No main window. Check Accessibility access.")


def walk(node, path, depth):
    role = ax.value(node, "AXRole")
    if depth > 18 or role in ("AXMenu", "AXTextField", "AXLayoutItem", "AXBrowser"):
        return
    values = [ax.value(node, "AX" + key) for key in
              ("Title", "Description", "Identifier", "Value", "Expanded", "Disclosing", "Enabled")]
    if role in ("AXLayoutArea", "AXList", "AXOutline", "AXTable", "AXGrid"):
        selected = ax.value(node, "AXSelectedChildren")
        print(path, role, values[:3], "selected", None if selected is None else len(selected))
        if role in ("AXLayoutArea", "AXList", "AXGrid"):
            return
    frame = ax.frame(node)
    left = frame and origin and frame[0] < origin[0] + 280 and frame[1] < origin[1] + 420
    if left or role in ("AXDisclosureTriangle", "AXRow", "AXPopUpButton") or any(
            word in str(values) for word in ("리전", "Region", "트랙:", "Quantize", "퀀타이즈")):
        print(path, role, frame, values)
    for i, child in enumerate(ax.children(node)[:100]):
        walk(child, path + "/" + str(role) + "[" + str(i) + "]", depth + 1)


print("AXTitle, Description, Identifier, Value, Expanded, Disclosing, Enabled")
origin = ax.frame(window)
walk(window, "", 0)
