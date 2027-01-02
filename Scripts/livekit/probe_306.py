#!/usr/bin/env python3
"""#306. Start under the Logic lock with no documents open. Uses only an R11 copy."""
import argparse
import ctypes
import hashlib
import os
import plistlib
import shutil
import signal
import subprocess
import time
from dataclasses import dataclass
from pathlib import Path

from probe_299 import failure, start_surface
from recipe_runner import FIXTURE, Live

POINTS = ("build", "insert", "wrong-fingerprint", "manifest", "forward",
          "reverse", "repeat", "restored", "missing-page", "duplicates", "batch-undo", "cleanup")
BUILD = "sha256:3b892e9f7376b81564bff6ec2360a20a9911303a3e318727586f6071d870fe15"
LABELS = ["Sync", "Predelay", "-", "-", "Feedback", "Low Cut", "High Cut", "Mix",
          "MixLock", "Mode", "Diffusion", "Size", "Decay", "Density", "Modulation",
          "Damp", "Reverb", "Freeze"]
# The Mono->Stereo insert on Logic 13.0 (7801) exposes MixLock last.
TRAILING_LOCK = LABELS[:8] + LABELS[9:] + ["MixLock"]


def require(ok, detail):
    if not ok:
        raise RuntimeError(str(detail))


def missing_page_refused(reply):
    # #306 requires a refusal before any write. Logic can fail the table
    # census itself in Editor view. Other identity failures prove nothing here.
    return (reply.get("state") == "C" and reply.get("write_attempted") is False and
            (reply.get("error") == "plugin_view_not_confirmed" or
             (reply.get("error") == "window_identity_unresolved"
              and reply.get("plugin_window_read_failure") == "-25204"
              and reply.get("what_was_observed") == "the table census was unreadable"
              and reply.get("opener_action_attempted") is False)))


def wait(read, seconds=8):
    end = time.monotonic() + seconds
    while time.monotonic() < end:
        value = read()
        if value:
            return value
        time.sleep(.15)
    raise RuntimeError("timed out waiting for " + read.__name__)


def close_copy(it):
    # Guard and close the one path in the same Apple event script. Never
    # resolve "front document" a second time as the target of close.
    import json
    script = f"""
    tell application "Logic Pro"
        if (count of documents) is not 1 then error "ownership lost"
        set expectedPath to {json.dumps(str(it.copy), ensure_ascii=False)}
        set ownedDocs to (every document whose path is expectedPath)
        if (count of ownedDocs) is not 1 then error "copy unavailable"
        if (count of documents) is not 1 then error "ownership changed"
        close (first document whose path is expectedPath) saving no
    end tell
    """
    require(it.osa("get count of documents") == "1" and
            it.osa("get path of front document") == str(it.copy), "unrelated or unsaved document")
    subprocess.run(["osascript", "-e", script], check=True, timeout=20, capture_output=True)
    wait(lambda: it.osa("get count of documents") == "0")


def registered_version(it, codes=("aufx", "Ni$Q", "-NI-")):
    # Query the registry without creating a second Audio Unit instance.
    audio = ctypes.CDLL("/System/Library/Frameworks/AudioToolbox.framework/AudioToolbox")
    word = ctypes.c_uint32
    desc = (word * 5)(*[int.from_bytes(code.encode("ascii"), "big") for code in codes], 0, 0)
    find = audio.AudioComponentFindNext
    find.restype = ctypes.c_void_p
    find.argtypes = [ctypes.c_void_p, ctypes.POINTER(word)]
    component = find(None, desc)
    second = find(component, desc) if component else None
    count = audio.AudioComponentCount
    count.argtypes = [ctypes.POINTER(word)]
    count.restype = word
    readings = []
    for entry in (component, second):
        if entry:
            version = word()
            status = audio.AudioComponentGetVersion(ctypes.c_void_p(entry), ctypes.byref(version))
            readings.append(dict(osstatus=status, version=version.value if status == 0 else None))
    it.note(au_query=list(codes), exact_count=count(desc),
            registry_count=count((word * 5)()), first_two=readings,
            repeated_handle=bool(second and second == component))
    return readings[0]["version"] if len(readings) == 1 else None


BUNDLE = Path("/Library/Audio/Plug-Ins/Components/Raum.component")


@dataclass(frozen=True)
class Unit:
    maker: str
    bundle: Path
    version: str
    codes: tuple
    component: int
    digest: str
    signature: str
    label: str
    index: int
    key: str
    unit: str
    scale: int
    offset: int
    start: float
    first: float
    second: float

    def value(self, raw):
        return (raw - self.offset) / self.scale

    def display(self, raw):
        value = self.value(raw)
        if self.unit == "dB":
            return f"{value:+.2f}" if abs(value) < 10 else f"{value:+.1f}"
        return f"{value:.1f}" + (" %" if self.key == "mix" else "")


UNITS = {
    "Raum": Unit("Native Instruments", BUNDLE, "1.3.7", ("aufx", "Ni$Q", "-NI-"), 66311, BUILD,
                 "", "Mix", 7, "mix", "%", 100, 0, 50, 80, 50),
    "Vinyl": Unit("iZotope", BUNDLE.with_name("iZVinylAUHook.component"), "1.13.0.605", ("aufx", "Vnyl", "iZtp"), 68864,
                  "sha256:1b2e9fec5a7f57edc3bc0a7f1eb38ecf745429a30fc82ccfdb7d849ccb7443c6",
                  "559e160bbefd326ba3ee436b927944e022b97867e7ec17bc9c09f7d87cc46650",
                  "Input Gain", 1, "input_gain", "dB", 10, 300, 0, -17.5, 7.5),
    "Trash": Unit("iZotope", BUNDLE.with_name("iZTrashAUHook.component"), "1.3.0.1012", ("aufx", "Trsh", "iZtp"), 66304,
                  "sha256:7e29c0a0c15a834e9efc5d5b07047319e7fd25f70b51c8d3e0884a60b5c6675b",
                  "d54d6c9f045991035758c54e487ff3f5f8bb91dac62c33e6b085052eadeaed26",
                  "Global Mix", 2, "global_mix", "%", 1, 0, 100, 25, 75),
}

REGISTRY_PROOF = "registered_au_and_installed_bundle_sha256"
MAPPED_PROOF = "mapped_file_and_installed_bundle_sha256"


def parse_lsof(text):
    """`lsof -Fni` (plus D): one (path, device, inode) per file record."""
    rows, cur = [], {}
    for line in text.splitlines():
        if not line:
            continue
        key, value = line[0], line[1:]
        if key == "f" and cur.get("n"):
            rows.append(cur)
            cur = {}
        if key in "nDi":
            cur[key] = value
    if cur.get("n"):
        rows.append(cur)
    return [(r["n"], int(r["D"], 16) if "D" in r else None, int(r["i"]) if "i" in r else None) for r in rows]


def unit_hosts(run=subprocess.run):
    """Apple's Audio Unit hosts: Logic 13.0.1 draws the Controls view itself and runs the unit in one of these."""
    rows = run(["/bin/ps", "-axo", "pid=,comm="], capture_output=True, text=True, timeout=10).stdout.splitlines()
    return [int(row.split(None, 1)[0]) for row in rows
            if row.split(None, 1)[1].startswith("/System/Library/") and "/AUHostingService" in row]


def mapped_in_bundle(pids, run=subprocess.run, bundle=BUNDLE):
    """What these processes map from the selected bundle, read with lsof and not with the product's reader."""
    out = run(["/usr/sbin/lsof", "-a", "-p", ",".join(map(str, pids)), "-d", "txt", "-FnDi"], capture_output=True,
              text=True, timeout=20, errors="replace").stdout
    return sorted({row for row in parse_lsof(out) if row[0].startswith(str(bundle) + "/Contents/MacOS/")})


def proof_agrees(claimed, registered, mapped, image, installed, version=66311):
    """The product's claimed proof must be one this probe sees too. image is the installed file's path, installed its stat."""
    if claimed == REGISTRY_PROOF:
        return registered == version
    if claimed == MAPPED_PROOF:
        return (registered is None and len(mapped) == 1 and mapped[0][0] == str(image)
                and mapped[0][2] == installed.st_ino
                and (mapped[0][1] is None or mapped[0][1] == installed.st_dev))
    return False


def log_auval(it, plugin, subtype):
    # Compare the live process registry with the system tool. Never grant
    # write permission from its output or instantiate a separate plug-in.
    try:
        result = subprocess.run(["/usr/bin/auval", "-a"], timeout=12, capture_output=True,
                                text=True, errors="replace")
        lines = result.stdout.splitlines()
        it.note(auval_exit=result.returncode, auval_lines=len(lines), auval_stderr=result.stderr[:500],
                entries=[s for s in lines if plugin.lower() in s.lower() or subtype in s])
    except (OSError, subprocess.TimeoutExpired) as exc:
        it.note(auval_unread=failure(exc, it))


def check_manifest(reply, sample, spec):
    raw, values, labels = sample
    rows = reply["row_observations"]
    field = spec.key + ("_db" if spec.unit == "dB" else "_percent")
    require(len(rows) == len(values) and reply.get(field) == spec.value(raw), reply)
    # The reply's fingerprint covers the labels as Logic shows them, in French with a space before the colon.
    shown_as_pinned = all(not (r["observed_label"] or "").rstrip(":").endswith((" ", "\xa0")) for r in rows)
    if spec.signature and shown_as_pinned:
        require(reply.get("ui_signature_fingerprint") == spec.signature, reply)
    for index, (row, controls) in enumerate(zip(rows, values)):
        observed = [c for c in controls if c[0] != "AXValueIndicator"]
        require(row["row_index"] == index and (row["observed_label"] or "").strip(" \xa0:：") == (labels[index] or "")
                and row["control_roles"] == sorted(c[0] for c in observed)
                and row["control_values"] == [c[1] for c in observed], (index, row, controls))
        raw_value = observed[0][1] if len(observed) == 1 else None
        description = (observed[0][2] or "").strip() or None if len(observed) == 1 else None
        require(row["observed_raw_value"] == raw_value and row["value_description"] == description,
                (index, row, controls))


def measure(it, passed, reasons, *, maker="Native Instruments", plugin="Raum", inspect=None, check_windows=None, remove=None):
    def attempt(point, action):
        try:
            result = action()
            passed.add(point)
            return result
        except TimeoutError:
            raise
        except Exception as exc:
            reasons[point] = failure(exc, it)
            return None

    get, children, matches = it.get, it.ax.children, it.L.matches

    def role(e):
        return get(e, "AXRole")

    def below(e, kind, depth=10):
        return [x for x, _ in it.ax.walk(e, depth) if role(x) == kind]

    def describe(e):
        return {key: get(e, key) for key in ("AXRole", "AXDescription", "AXTitle", "AXValue", "AXHelp", "AXEnabled")}

    def press(e):
        control = describe(e)
        status = it.ax.perform(e, "AXPress")
        it.note(press=status, control=control)
        time.sleep(.35)

    def owned():
        require(it.read_document_count() == 1 and
                Path(it.osa("get path of front document")).resolve() == it.copy, "copy lost")
        it.window()

    def title(item):
        # French Logic writes "Audio Units " with a space behind it.
        return (get(item, "AXTitle") or "").replace("\xa0", " ").strip()

    def choose(owner, path, expected=None):
        insert = expected is not None
        # Traditional Chinese Logic has no Audio Units entry. Its menu ends in one `音訊單元：<maker>` entry per maker
        # (#993, record 2026-09-26-zh-TW-plugin-menu-lists-audio-units-per-manufacturer).
        by_maker = [prefix + path[1][0] for prefix in it.L.label("pluginMenuAudioUnitsManufacturerItem")[1]] if insert else []

        def leads(menu):
            return any(title(c) in path[0] + by_maker for c in children(menu))
        # Logic services AX but can block Apple events while tracking a popup.
        # Check sole document ownership before opening, then use only AX until closed.
        owned()
        project = it.window()
        press(owner)
        menus = [m for m in children(owner) if role(m) == "AXMenu"
                 and leads(m)]
        application_menu = not menus and insert
        if application_menu:
            roots = below(it.app(), "AXMenu", 8)
            menus = [m for m in roots if leads(m)]
            if not menus:
                it.note(menu_titles=[[get(c, "AXTitle") for c in children(m)] for m in roots])
        it.note(menu_path=path, menu_count=len(menus), owner=describe(owner))
        if len(menus) != 1:
            # An open menu would hold every later Apple event, the closing of the copy too.
            for m in [m for m in children(owner) + children(it.app()) if role(m) == "AXMenu"]:
                it.ax.perform(m, "AXCancel")
        require(len(menus) == 1, ("menu count", len(menus), path))
        root, = menus
        menu = root
        if insert and not any(title(c) in path[0] for c in children(root)):
            path = [by_maker] + path[2:]
        it.note(popup_frame=it.ax.frame(root), application_menu=application_menu)

        def still_open():
            # The format submenu can be present but never visible. Track the
            # original popup in the same tree from which it was acquired.
            return root in (below(it.app(), "AXMenu", 8) if application_menu else children(owner))

        try:
            for i, names in enumerate(path):
                items = children(menu)
                titles = [title(c) for c in items]
                if insert and i + 1 == len(path):
                    # R11 track 0 is mono. Use only a format offered by this unit.
                    it.note(unit_formats=[describe(c) for c in items])
                    names = next((group for group in names if any(t in group for t in titles)), [])
                    require(names, ("no supported format", titles))
                it.note(wanted=names, available=titles)
                hits = [c for c in items if role(c) == "AXMenuItem" and title(c) in names]
                require(len(hits) == 1, ("expected one menu item", names, "observed", titles))
                item, = hits
                if i + 1 == len(path):
                    require(get(item, "AXEnabled") == 1, ("menu leaf disabled", describe(item)))
                    if insert:
                        require(not any(role(c) == "AXMenu" for c in children(item)), "format is not a leaf")
                        it.note(before_pick=it.window_evidence(), format_leaf=describe(item))
                        require(it.window() == project and get(it.app(), "AXMainWindow") == project
                                and selected() and target_strip() == strip and owner in children(strip)
                                and it.strip(strip)["inserts"] == expected, "menu owner or inserts changed")
                        picked = it.ax.perform(item, "AXPick")
                        it.note(pick=picked, path=path)
                        require(picked == 0, ("AXPick", picked))
                        time.sleep(.4)
                    else:
                        press(item)
                else:
                    menu, = [c for c in children(item) if role(c) == "AXMenu"]
        finally:
            remained = still_open()
            if remained:
                if not insert:
                    it.note(before_view_cancel=describe(owner), tables=len(below(window, "AXTable")))
                frame = it.ax.frame(root)
                status = it.ax.perform(root, "AXCancel")
                it.note(cancel_root=status, popup_frame=frame)
                wait(lambda: not still_open(), 2)
            it.note(popup_closed=True, insert_menu=insert, cancelled=remained)
        # Logic can apply the view change while retaining the popup. Only
        # view() can confirm that result after closure. Never retry the press.
        if insert:
            require(not remained, ("popup remained after selection", titles))
        # A modal unit window can block Apple events. Census it first.
        if check_windows:
            editor()
        owned()

    owned()
    it.note(project=it.window_evidence())
    header = it.headers()[0]
    name = it.read_tracks()[0]

    def target_strip():
        # Live.window() matches the pinned AXDocument and unique control bar.
        tracks = it.read_tracks()
        require(it.headers()[:1] == [header] and name and tracks[:1] == [name] and tracks.count(name) == 1, tracks)
        area, = it.project_mixers(it.window())
        element, = [e for label, e in it.named_strips(area) if label == name]
        require(it.strip(element)["name"] == name, "strip changed")
        return element

    area, = it.project_mixers(it.window())
    candidate = target_strip()
    original = it.strip(candidate)["inserts"]
    require(all(s[0] and s[0] != plugin for s in original), original)

    def selected():
        return (it.read_tracks_selected() == [0] and list(it.project_mixers(it.window())) == [area]
                and list(get(area, "AXSelectedChildren") or []) == [target_strip()])

    # LB-190. Mixer buttons report AXEnabled=false even when actionable.
    # Establish the selected header/strip pair before opening its insert menu.
    if not selected():
        status = it.ax.set(area, "AXSelectedChildren", [candidate])
        it.note(select_strip=status)
        require(status == 0, ("cannot select Mixer strip", status))
        wait(selected)
    strip = target_strip()
    it.note(selected_project=it.window_evidence())

    def insert_unit(expected):
        owned()
        require(selected() and target_strip() == strip and it.strip(strip)["inserts"] == expected, "insert chain changed")
        parts = children(strip)
        it.note(before_insert=expected, strip_children=[describe(c) for c in parts])
        buttons = []
        for c in parts:
            if role(c) != "AXButton":
                continue
            text = " ".join(str(get(c, k) or "") for k in ("AXDescription", "AXTitle", "AXHelp"))
            if matches(text, "audioPluginSlotLabel") and not matches(text, "sendOrIOControlLabel"):
                buttons.append((it.ax.frame(c), c))
        frames = [frame for frame, _ in buttons]
        it.note(empty_fx_frames=frames)
        require(buttons and all(f and f[2] > 0 and f[3] > 0 for f in frames), ("empty FX frames", frames))
        # Match the product's screen ordering and exclude clipped append stubs.
        rows = sorted(((f[1], c) for f, c in buttons if f[3] >= 12), key=lambda row: row[0])
        require(rows and all(b[0] - a[0] >= 1 for a, b in zip(rows, rows[1:])),
                ("no unambiguous full-size Audio FX slot", frames))
        formats = [it.L.label(k)[1] for k in ("pluginFormatStereo", "pluginFormatMonoToStereo", "pluginFormatMono")]
        choose(rows[0][1], [it.L.label("pluginMenuAudioUnits")[1], [maker], [plugin],
                            formats], expected=expected)
        it.note(after_insert=it.strip(strip), windows=[describe(w) for w in get(it.app(), "AXWindows") or []])

    prior_windows = list(get(it.app(), "AXWindows") or [])

    def editor():
        windows = [w for w in get(it.app(), "AXWindows") or [] if get(w, "AXTitle") == name and
                   any(role(c) == "AXStaticText" and get(c, "AXValue") == plugin for c in children(w))]
        require(len(windows) <= 1, "duplicate editor")
        if check_windows:
            check_windows(prior_windows + windows)
        return windows[0] if windows else None

    def shows(label):
        # The Mixer shortens a long name in its slot ("Ozone 12 Eq").
        return label == plugin or bool(inspect and label and len(label) >= 10 and plugin.startswith(label))

    insert_unit(original)
    if inspect and not editor():
        time.sleep(1)
        if not editor():
            owned()
            require(selected() and target_strip() == strip, "slot changed")
            button, = [b for group in children(strip) if role(group) == "AXGroup"
                       and shows(get(group, "AXDescription")) for b in children(group)
                       if role(b) == "AXButton" and matches(get(b, "AXDescription"), "pluginSlotOpenControl")]
            if not editor():
                press(button)
    window = wait(editor, 25)
    slots = it.strip(strip)["inserts"]
    require(len(slots) == len(original)+1, slots)
    # Capture a shortened Mixer label only after picking the exact menu
    # leaf and seeing the full editor title on this single new insert.
    slot, = [i for i, (label, _) in enumerate(slots) if slots[:i]+slots[i+1:] == original
             and shows(label)]
    slot_name = slots[slot][0]
    passed.add("insert")

    def view(controls):
        def switches():
            return [e for e in children(window) if role(e) == "AXMenuButton"
                    and matches(get(e, "AXDescription"), "pluginWindowViewSwitcher")]

        if inspect:
            switch, = switches()
            showing = matches(get(switch, "AXTitle"), "pluginWindowControlsViewMenuItem")
        else:
            showing = bool(below(window, "AXTable"))
        if showing != controls:
            switch, = switches()
            choose(switch, [it.L.label("pluginWindowControlsViewMenuItem")[1] if controls else
                            [plugin] + it.L.label("pluginWindowEditorViewMenuItem")[1]])

        observed = {}

        def view_confirmed():
            same_editor = editor() == window
            titles = [get(e, "AXTitle") for e in switches()]
            tables = len(below(window, "AXTable"))
            observed.update(requested_controls=controls, same_editor=same_editor, view_titles=titles, tables=tables)
            if not same_editor or tables != int(controls) or len(titles) != 1:
                return False
            if controls:
                return matches(titles[0], "pluginWindowControlsViewMenuItem")
            return titles[0] == plugin or matches(titles[0], "pluginWindowEditorViewMenuItem")

        try:
            wait(view_confirmed)
        except RuntimeError as exc:
            raise RuntimeError(f"{exc}: {observed}") from exc
        finally:
            it.note(**observed)

    if inspect:
        def checked_table():
            require(editor() == window, "editor changed")
            owned()
            require(selected() and target_strip() == strip
                    and it.strip(strip)["inserts"] == slots, "candidate changed")
            table, = below(window, "AXTable")
            return table

        view(True)
        try:
            inspect(checked_table, slot_name)
        finally:
            checked_table()
            press(get(window, "AXCloseButton"))
            wait(lambda: editor() is None)
            owned()
            require(selected() and target_strip() == strip and it.strip(strip)["inserts"] == slots, "slot changed")
            remove(it, slot_name)
            wait(lambda: it.strip(target_strip())["inserts"] == original)
        return

    spec = UNITS[plugin]
    owner_pid = []

    def log_owners(table=None, row=None):
        # Diagnostics only. A Logic-owned table cannot attest an AU service image.
        try:
            import objc
            from Foundation import NSBundle
            if "AXUIElementGetPid" not in it.ax.f:
                objc.loadBundleFunctions(NSBundle.bundleWithPath_(it.L.HISERVICES), it.ax.f,
                                         [("AXUIElementGetPid", b"i@o^i")])
            pid = it.ax.f["AXUIElementGetPid"]
            if table is None:
                it.note(native_editor_pid=pid(window, None), native_elements=[
                    dict(depth=depth, role=role(c), identifier=get(c, "AXIdentifier"), pid=pid(c, None))
                    for c, depth in it.ax.walk(window, 8)])
                return
            mix_pids = [pid(c, None) for c in below(row, "AXSlider")]
            it.note(editor_pid=pid(window, None), table_pid=pid(table, None), mix_pids=mix_pids)
            owners = {pid(table, None), *mix_pids}
            owner_pid[:] = list(owners) if len(owners) == 1 else []
        except TimeoutError:
            raise
        except Exception as exc:
            it.note(pid_unread=failure(exc, it))

    def sample():
        owned()
        require(editor() == window and it.strip(strip)["inserts"] == slots, "insert or editor drift")
        table, = below(window, "AXTable")
        direct = [r for r in children(table) if role(r) == "AXRow"]
        listed = get(table, "AXRows")
        rows = direct if listed is None else list(listed)
        it.note(ax_rows=len(rows), direct_rows=len(direct), same_order=rows == direct)
        values, labels = [], []
        for row in rows:
            texts = below(row, "AXStaticText")
            label = get(texts[0], "AXValue") if len(texts) == 1 else None
            labels.append(str(label).strip(" \xa0:：") if label is not None else None)
            if labels[-1] == spec.label:
                log_owners(table, row)
            controls = [(role(c), get(c, "AXValue"), get(c, "AXValueDescription"))
                        for c, _ in it.ax.walk(row, 8)
                        if role(c) in ("AXSlider", "AXValueIndicator", "AXCheckBox", "AXPopUpButton", "AXRadioButton")]
            it.note(row=labels[-1], raw_label=label, controls=controls)
            if not spec.signature or labels[-1] == spec.label:
                require(controls and all(c[1] is not None for c in controls), (labels[-1], controls))
            values.append(controls)
        it.note(labels=labels, values=values)
        require(labels[spec.index] == spec.label and labels.count(spec.label) == 1, labels)
        if not spec.signature:
            require(labels in (LABELS, TRAILING_LOCK), labels)
            for i, controls in enumerate(values):
                roles = sorted(c[0] for c in controls if c[0] != "AXValueIndicator")
                expected = {"Sync": ["AXCheckBox"], "MixLock": ["AXCheckBox"],
                            "Freeze": ["AXPopUpButton"]}.get(labels[i], ["AXSlider"]*2)
                require(roles == expected, (i, controls))
        mix = values[spec.index]
        require(sorted(c[0] for c in mix) == ["AXSlider", "AXSlider", "AXValueIndicator"], mix)
        display, = [c[2] for c in mix if c[2]]
        raw, = {float(c[1]) for c in mix}
        require(display == spec.display(raw), mix)
        return raw, values, labels

    initial_view = bool(below(window, "AXTable"))
    if not initial_view:
        log_owners()
    try:
        view(True)
        baseline = sample()
        it.call("system.refresh_cache")
        inventory, failed = it.call("plugins.get_inventory", {"track": 0})
        require(not failed, inventory)
        row, = [s for s in inventory["plugins"] if s.get("name") == plugin]
        ref = row.get("plugin_insert_ref")
        require(row.get("read_status") == "ok" and row.get("occupied") is True
                and isinstance(ref, str) and ref.startswith("ins_"), row)
        target = dict(target_ref=ref, plugin=plugin)

        def wrong_fingerprint():
            reply, _ = it.call("plugins.get_host_parameter_manifest", dict(
                target, expected_build_fingerprint="sha256:" + "0"*64))
            require(sample() == baseline and reply.get("error") == "readback_unavailable"
                    and reply.get("write_attempted") is False and not reply.get(spec.key + "_parameter_ref"), reply)

        attempt("wrong-fingerprint", wrong_fingerprint)

        def manifest():
            reply, failed = it.call("plugins.get_host_parameter_manifest", dict(target, expected_build_fingerprint=spec.digest))
            require(not failed and reply.get("state") == "A" and sample() == baseline, reply)
            check_manifest(reply, baseline, spec)
            registered = registered_version(it, spec.codes)
            reported = reply.get("registered_component_version")
            claimed = reply.get("build_fingerprint_source")
            it.note(registered_version=registered, reported_version=reported, product_proof=claimed)
            if registered != spec.component or reported != spec.component:
                log_auval(it, plugin, spec.codes[1])
            if reply.get(spec.key + "_parameter_ref"):
                require(reported == registered, ("AU registration mismatch", registered, reported))
                contents = spec.bundle / "Contents"
                image = contents / "MacOS" / plistlib.loads((contents / "Info.plist").read_bytes())["CFBundleExecutable"]
                hosts = unit_hosts()
                mapped = mapped_in_bundle([pid for _, pid in owner_pid] + hosts, bundle=spec.bundle) if owner_pid else []
                it.note(owner_pid=owner_pid[0][1] if owner_pid else None, unit_hosts=hosts, mapped_in_bundle=mapped)
                require(proof_agrees(claimed, registered, mapped, image.resolve(), image.stat(), spec.component),
                        ("product proof not seen by the probe", claimed, registered, mapped))
            else:
                for point in ("forward", "reverse", "repeat", "restored", "batch-undo"):
                    reasons[point] = reply.get(spec.key + "_write_refusal", "no instance-qualified write reference")
            return reply.get(spec.key + "_parameter_ref")

        parameter = attempt("manifest", manifest)
        key = parameter or spec.key + "@unqualified"

        def write(value):
            owned()
            require(target_strip() == strip and it.strip(strip)["inserts"] == slots and editor() == window,
                    "target changed")
            return it.call("plugins.set_param_verified", dict(target, param=key, unit=spec.unit, value=value,
                           project_expected_path=str(it.copy), mode="duplicate_applyback"))[0]

        def at(value):
            observed = sample()
            i = spec.index
            require(observed[2] == baseline[2] and spec.value(observed[0]) == value
                    and observed[1][:i]+observed[1][i+1:] == baseline[1][:i]+baseline[1][i+1:], observed)
            if value == spec.start:
                require(observed == baseline, observed)

        def scalar(prior, value):
            at(prior)
            reply = write(value)
            at(value)
            require(reply.get("state") == "A" and reply.get("write_attempted") is True, reply)

        def batch_undo():
            at(spec.start)
            batch = dict(target_ref=ref, idempotency_key=plugin.lower()+"306")
            applied, _ = it.call("plugins.apply_parameters_verified", dict(batch, confirmed=True,
                                 changes=[dict(param=parameter, unit=spec.unit, value=spec.first, expected_before=spec.start)]))
            at(spec.first)
            undone, _ = it.call("plugins.undo_parameters_verified", batch)
            at(spec.start)
            require(applied.get("state") == undone.get("state") == "A", (applied, undone))

        if not parameter and "manifest" in reasons:
            for point in ("forward", "reverse", "repeat", "restored", "batch-undo"):
                reasons[point] = "manifest prerequisite failed " + reasons["manifest"]
        if parameter and spec.value(baseline[0]) == spec.start:
            for point, prior, value in [("forward", spec.start, spec.first), ("reverse", spec.first, spec.second),
                                        ("repeat", spec.second, spec.first), ("restored", spec.first, spec.start)]:
                attempt(point, lambda: scalar(prior, value))
            attempt("batch-undo", batch_undo)
        elif parameter:
            for point in ("forward", "reverse", "repeat", "restored", "batch-undo"):
                reasons[point] = f"expected {spec.start} {spec.unit}, observed {spec.value(baseline[0])}"

        def missing_page():
            for trial in range(2):
                before = sample()
                view(False)
                try:
                    reply = write(spec.first if spec.value(before[0]) == spec.start else spec.start)
                    absent = editor() == window and not below(window, "AXTable")
                finally:
                    view(True)
                unchanged = sample() == before
                it.note(missing_page_trial=trial + 1, absent=absent, unchanged=unchanged, error=reply.get("error"))
                require(absent and unchanged and missing_page_refused(reply), reply)
                if reply.get("error") == "plugin_view_not_confirmed":
                    break

        attempt("missing-page", missing_page)

        def duplicates():
            nonlocal window, slots

            def close_editor():
                owned()
                require(editor() == window, "editor changed")
                press(get(window, "AXCloseButton"))
                wait(lambda: editor() is None)

            close_editor()
            insert_unit(slots)
            window = wait(editor, 25)
            slots = it.strip(strip)["inserts"]
            require([s for s in slots if s[0] != plugin] == original and len(slots) == len(original)+2, slots)
            close_editor()
            buttons = [b for group in children(strip) if role(group) == "AXGroup" and get(group, "AXDescription") == plugin
                       for b in children(group) if role(b) == "AXButton" and matches(get(b, "AXDescription"), "pluginSlotOpenControl")]
            require(len(buttons) == 2 and buttons[0] != buttons[1], "two physical open buttons required")

            def open_sample(button):
                nonlocal window
                owned()
                require(editor() is None, "unexpected editor")
                press(button)
                window = wait(editor)
                view(True)
                return sample()

            first = open_sample(buttons[0])
            close_editor()
            second = open_sample(buttons[1])
            require(first == second == baseline, "duplicate defaults differ")
            reply = write(spec.first)
            require(sample() == second, "second insert changed")
            close_editor()
            require(open_sample(buttons[0]) == first and reply.get("error") == "window_identity_unresolved"
                    and reply.get("write_attempted") is False and "uniquely identify" in reply.get("what_was_observed", ""), reply)

        attempt("duplicates", duplicates)
    finally:
        owned()
        if editor() == window:
            view(initial_view)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--binary", required=True)
    parser.add_argument("--out", required=True, type=Path)
    parser.add_argument("--plugin", choices=UNITS, default="Raum")
    args = parser.parse_args()
    spec = UNITS[args.plugin]
    out = args.out.resolve()
    reasons = {}
    passed, errors = set(), []
    it, opened = None, False

    def timeout(*_):
        raise TimeoutError("probe deadline")

    signal.signal(signal.SIGALRM, timeout)
    signal.alarm(510)
    try:
        out.mkdir(parents=True, exist_ok=False)
        contents = spec.bundle / "Contents"
        info = plistlib.loads((contents / "Info.plist").read_bytes())
        digest = "sha256:" + hashlib.sha256((contents / "MacOS" / info["CFBundleExecutable"]).read_bytes()).hexdigest()
        unit, = info["AudioComponents"]
        require((unit["type"], unit["subtype"], unit["manufacturer"]) == spec.codes
                and info["CFBundleVersion"] == spec.version and unit["version"] == spec.component
                and digest == spec.digest, (info["CFBundleVersion"], digest))
        passed.add("build")
        it = Live(args.binary, out, False)
        require(it.osa("get count of documents") == "0", "start with Logic running and no open documents")
        it.copy = out / (args.plugin + "306.logicx")
        shutil.copytree(FIXTURE, it.copy)
        opened = True
        subprocess.run(["open", "-b", it.L.LOGIC_BUNDLE, str(it.copy)], check=True, timeout=30)
        it.bring(it.L.LOGIC_BUNDLE)
        it.pinned_document = str(it.copy)
        it.ready()
        it.note(locale=it.locale(), version=info["CFBundleVersion"], digest=digest)
        # Batches and their undo go through the OSC surface, also for a unit whose rows are written in Controls.
        os.environ["LOGIC_MCP_OSC_SURFACE"] = "1"
        start_surface(it)
        with it.mixer_for_read():
            try:
                measure(it, passed, reasons, maker=spec.maker, plugin=args.plugin)
            except Exception as exc:
                errors.append(failure(exc, it))
                it.note(at_failure=it.window_evidence())
    except Exception as exc:
        errors.append(failure(exc, it))
    finally:
        if errors and all(p in passed or p in reasons for p in POINTS if p != "cleanup"):
            reasons["cleanup"] = " ".join(errors)
        signal.alarm(75)
        try:
            if it and it.server:
                it.server.stdin.close()
                try:
                    it.server.wait(8)
                except subprocess.TimeoutExpired:
                    it.server.kill()
                    it.server.wait(3)
        except Exception as exc:
            reasons["cleanup"] = failure(exc, it)
        try:
            if opened:
                close_copy(it)
                shutil.rmtree(it.copy)
                if "cleanup" not in reasons:
                    passed.add("cleanup")
        except Exception as exc:
            reasons["cleanup"] = failure(exc, it)
        signal.alarm(0)
        if it:
            it.record.close()
    for point in POINTS:
        reason = reasons.get(point, " ".join(errors) or "no instance-qualified write reference")
        print("PASS " + point if point in passed else f"FAIL {point} {reason}")
    print(f"RESULT {len(passed)}/{len(POINTS)}")
    return int(len(passed) != len(POINTS))


if __name__ == "__main__":
    raise SystemExit(main())
