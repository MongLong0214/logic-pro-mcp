#!/usr/bin/env python3
"""#306. Start under the Logic lock with no documents open. Uses only an R11 copy."""
import argparse
import hashlib
import plistlib
import shutil
import signal
import subprocess
import time
from pathlib import Path

from recipe_runner import FIXTURE, Live

POINTS = ("build", "insert", "manifest", "changed-build", "forward", "no-op",
          "reverse", "repeat", "restored", "missing-page", "duplicates", "batch-undo", "cleanup")
BUILD = "sha256:3b892e9f7376b81564bff6ec2360a20a9911303a3e318727586f6071d870fe15"
LABELS = ["Sync", "Predelay", "-", "-", "Feedback", "Low Cut", "High Cut", "Mix",
          "MixLock", "Mode", "Diffusion", "Size", "Decay", "Density", "Modulation",
          "Damp", "Reverb", "Freeze"]


def require(ok, detail):
    if not ok:
        raise RuntimeError(str(detail))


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


def check_manifest(reply, sample):
    raw, values = sample
    rows = reply["row_observations"]
    require(len(rows) == len(values) == len(LABELS) and reply.get("mix_percent") == raw/100, reply)
    for index, (row, controls) in enumerate(zip(rows, values)):
        observed = [c for c in controls if c[0] != "AXValueIndicator"]
        require(row["row_index"] == index and str(row["observed_label"]).rstrip(":") == LABELS[index]
                and row["control_roles"] == sorted(c[0] for c in observed)
                and row["control_values"] == [c[1] for c in observed], (index, row, controls))
        raw_value = observed[0][1] if len(observed) == 1 else None
        description = (observed[0][2] or "").strip() or None if len(observed) == 1 else None
        require(row["observed_raw_value"] == raw_value and row["value_description"] == description,
                (index, row, controls))


def measure(it, passed):
    get, children, matches = it.get, it.ax.children, it.L.matches

    def role(e):
        return get(e, "AXRole")

    def below(e, kind, depth=10):
        return [x for x, _ in it.ax.walk(e, depth) if role(x) == kind]

    def press(e):
        it.ax.perform(e, "AXPress")
        time.sleep(.35)

    def owned():
        require(it.read_document_count() == 1 and
                Path(it.osa("get path of front document")).resolve() == it.copy, "copy lost")
        it.window()

    def choose(owner, path, insert=False):
        press(owner)
        menus = [m for m in children(owner) if role(m) == "AXMenu"
                 and any(get(c, "AXTitle") in path[0] for c in children(m))]
        if not menus and insert:
            menus = [m for m in below(it.app(), "AXMenu", 8)
                     if any(get(c, "AXTitle") in path[0] for c in children(m))]
        menu, = menus
        try:
            for i, names in enumerate(path):
                item, = [c for c in children(menu) if role(c) == "AXMenuItem" and get(c, "AXTitle") in names]
                if i + 1 == len(path):
                    require(get(item, "AXEnabled") == 1, "menu leaf disabled")
                    if insert:
                        it.ax.perform(item, "AXPick")
                        time.sleep(.4)
                    else:
                        press(item)
                else:
                    menu, = [c for c in children(item) if role(c) == "AXMenu"]
        except Exception:
            it.ax.perform(menu, "AXCancel")
            raise

    owned()
    name = it.read_tracks()[0]
    require(name and it.read_tracks().count(name) == 1, "track not unique")
    strip, = [s for s in children(it.mixer_area()) if role(s) == "AXLayoutItem" and it.strip(s)["name"] == name]
    original = it.strip(strip)["inserts"]
    require(sorted(x[0] for x in original) == ["Channel EQ", "Compressor"], original)
    def insert_raum():
        owned()
        buttons = [c for c in children(strip) if role(c) == "AXButton" and
                   any(matches(get(c, key), "audioPluginSlotLabel") for key in ("AXDescription", "AXHelp"))]
        require(buttons, "no empty Audio FX slot")
        choose(buttons[0], [it.L.label("pluginMenuAudioUnits")[1], ["Native Instruments"], ["Raum"],
                            it.L.label("pluginFormatStereo")[1]], insert=True)

    insert_raum()

    def editor():
        windows = [w for w in get(it.app(), "AXWindows") or [] if get(w, "AXTitle") == name and
                   any(role(c) == "AXStaticText" and get(c, "AXValue") == "Raum" for c in children(w))]
        require(len(windows) <= 1, "duplicate editor")
        return windows[0] if windows else None

    window = wait(editor, 25)
    slots = it.strip(strip)["inserts"]
    require([s for s in slots if s[0] != "Raum"] == original and len(slots) == len(original)+1, slots)
    passed.add("insert")

    def view(controls):
        if bool(below(window, "AXTable")) != controls:
            switch, = [e for e in children(window) if role(e) == "AXMenuButton"
                       and matches(get(e, "AXDescription"), "pluginWindowViewSwitcher")]
            choose(switch, [it.L.label("pluginWindowControlsViewMenuItem")[1] if controls else
                            ["Raum"] + it.L.label("pluginWindowEditorViewMenuItem")[1]])
        wait(lambda: editor() == window and len(below(window, "AXTable")) == int(controls))

    def sample():
        owned()
        require(editor() == window and it.strip(strip)["inserts"] == slots, "insert or editor drift")
        table, = below(window, "AXTable")
        rows = get(table, "AXRows") or [r for r in children(table) if role(r) == "AXRow"]
        values, labels = [], []
        for row in rows:
            text, = below(row, "AXStaticText")
            labels.append(str(get(text, "AXValue")).strip().rstrip(":"))
            controls = [(role(c), get(c, "AXValue"), get(c, "AXValueDescription"))
                        for c, _ in it.ax.walk(row, 8)
                        if role(c) in ("AXSlider", "AXValueIndicator", "AXCheckBox", "AXPopUpButton")]
            require(controls and all(c[1] is not None for c in controls), labels[-1])
            values.append(controls)
        it.note(labels=labels, values=values)
        require(labels == LABELS, labels)
        for i, controls in enumerate(values):
            roles = sorted(c[0] for c in controls if c[0] != "AXValueIndicator")
            expected = ["AXCheckBox"] if i in (0, 8) else ["AXPopUpButton"] if i == 17 else ["AXSlider"]*2
            require(roles == expected, (i, controls))
        mix = values[7]
        require(sorted(c[0] for c in mix) == ["AXSlider", "AXSlider", "AXValueIndicator"], mix)
        display, = [c[2] for c in mix if c[2]]
        raw, = {float(c[1]) for c in mix}
        require(display == f"{raw/100:.1f} %", mix)
        return raw, values

    initial_view = bool(below(window, "AXTable"))
    try:
        view(True)
        baseline = sample()
        require(baseline[0] == 5000, baseline[0])
        it.call("system.refresh_cache")
        inventory, failed = it.call("plugins.get_inventory", {"track": 0})
        require(not failed, inventory)
        ref, = [s["plugin_insert_ref"] for s in inventory["plugins"] if s.get("name") == "Raum"]
        target = dict(target_ref=ref, plugin="Raum")
        reply, failed = it.call("plugins.get_host_parameter_manifest", dict(target, expected_build_fingerprint=BUILD))
        require(not failed and reply.get("state") == "A" and sample() == baseline, reply)
        check_manifest(reply, baseline)
        passed.add("manifest")
        parameter = reply.get("mix_parameter_ref")

        def write(value, key):
            owned()
            return it.call("plugins.set_param_verified", dict(target, param=key, unit="%", value=value,
                           project_expected_path=str(it.copy), mode="duplicate_applyback"))[0]

        # No second installed image or independent setter counter on this host.
        # Keep both points unproven even if argument rejection and final values look right.
        if parameter:
            for point, value in [("forward", 80), ("no-op", 80), ("reverse", 50), ("repeat", 80), ("restored", 50)]:
                reply = write(value, parameter)
                observed = sample()
                require(observed[0] == value*100 and observed[1][:7]+observed[1][8:] == baseline[1][:7]+baseline[1][8:]
                        and reply.get("state") == "A" and reply.get("write_attempted") is (point != "no-op"),
                        (observed, reply))
                if point != "no-op":
                    passed.add(point)
            batch = dict(target_ref=ref, idempotency_key="raum306")
            applied, _ = it.call("plugins.apply_parameters_verified", dict(batch, confirmed=True,
                                 changes=[dict(param=parameter, unit="%", value=80, expected_before=50)]))
            require(sample()[0] == 8000 and applied.get("state") == "A", applied)
            undone, _ = it.call("plugins.undo_parameters_verified", batch)
            require(sample() == baseline and undone.get("state") == "A", undone)
            passed.add("batch-undo")
        key = parameter or "mix@unqualified"
        view(False)
        reply = write(80, key)
        absent = editor() == window and not below(window, "AXTable")
        view(True)
        require(absent and sample() == baseline and reply.get("error") == "plugin_view_not_confirmed"
                and reply.get("write_attempted") is False, reply)
        passed.add("missing-page")

        def close_editor():
            owned()
            require(editor() == window, "editor changed")
            press(get(window, "AXCloseButton"))
            wait(lambda: editor() is None)

        close_editor()
        insert_raum()
        window = wait(editor, 25)
        slots = it.strip(strip)["inserts"]
        require([s for s in slots if s[0] != "Raum"] == original and len(slots) == len(original)+2, slots)
        close_editor()
        buttons = [b for group in children(strip) if role(group) == "AXGroup" and get(group, "AXDescription") == "Raum"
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
        reply = write(80, key)
        require(sample() == second, "second insert changed")
        close_editor()
        require(open_sample(buttons[0]) == first and reply.get("error") == "window_identity_unresolved"
                and reply.get("write_attempted") is False and "uniquely identify" in reply.get("what_was_observed", ""), reply)
        passed.add("duplicates")
    finally:
        owned()
        if editor() == window:
            view(initial_view)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--binary", required=True)
    parser.add_argument("--out", required=True, type=Path)
    args = parser.parse_args()
    out = args.out.resolve()
    passed, errors = set(), []
    it, opened = None, False

    def timeout(*_):
        raise TimeoutError("probe deadline")

    signal.signal(signal.SIGALRM, timeout)
    signal.alarm(510)
    try:
        out.mkdir(parents=True, exist_ok=False)
        contents = Path("/Library/Audio/Plug-Ins/Components/Raum.component/Contents")
        info = plistlib.loads((contents / "Info.plist").read_bytes())
        digest = "sha256:" + hashlib.sha256((contents / "MacOS/Raum").read_bytes()).hexdigest()
        require(info["CFBundleVersion"] == "1.3.7" and info["AudioComponents"][0]["version"] == 66311
                and digest == BUILD, (info["CFBundleVersion"], digest))
        passed.add("build")
        it = Live(args.binary, out, False)
        require(it.osa("get count of documents") == "0", "start with Logic running and no open documents")
        it.copy = out / "Raum306.logicx"
        shutil.copytree(FIXTURE, it.copy)
        opened = True
        subprocess.run(["open", "-b", it.L.LOGIC_BUNDLE, str(it.copy)], check=True, timeout=30)
        it.bring(it.L.LOGIC_BUNDLE)
        it.pinned_document = str(it.copy)
        it.ready()
        it.note(locale=it.locale(), version=info["CFBundleVersion"], digest=digest)
        it.start()
        with it.mixer_for_read():
            measure(it, passed)
    except Exception as exc:
        errors.append(repr(exc))
    finally:
        signal.alarm(75)
        try:
            if it and it.server:
                it.server.stdin.close()
                try:
                    it.server.wait(8)
                except subprocess.TimeoutExpired:
                    it.server.kill()
                    it.server.wait(3)
            if opened:
                close_copy(it)
                shutil.rmtree(it.copy)
                passed.add("cleanup")
        except Exception as exc:
            errors.append(repr(exc))
        signal.alarm(0)
        if it:
            it.record.close()
    reasons = {"changed-build": "unproven, no different hosted image tested",
               "no-op": "unproven, no independent setter count"}
    for point in POINTS:
        reason = reasons.get(point, " ".join(errors)[:320] or "no instance-qualified write reference")
        print("PASS " + point if point in passed else f"FAIL {point} {reason}")
    print(f"RESULT {len(passed)}/{len(POINTS)}")
    return int(len(passed) != len(POINTS))


if __name__ == "__main__":
    raise SystemExit(main())
