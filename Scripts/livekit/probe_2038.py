#!/usr/bin/env python3
"""#2038. Run once in ko-KR and once in fr-FR under the Logic lock, no documents open."""
import argparse
import shutil
import signal
import subprocess
import time
from pathlib import Path

from probe_291 import graph_layout, owned, settled
from probe_306 import close_copy, require, wait
from recipe_runner import FIXTURE, Live

AUX = "Recipe return"
RENAMED = "Print 2038"
POINTS = [f"{kind}-{step}" for kind in ("output", "aux", "renamed")
          for step in ("inventory", "set", "read", "restore")] + ["stale", "selection", "view", "cleanup"]


class Deadline(BaseException):
    pass


def strip(it, name):
    row, = [e for n, e in it.named_strips(it.mixer_area()) if n == name]
    return row


def reference(it, name, inspect=False):
    owned(it)
    if inspect:
        reply, refused = it.call("project.inspect_session", {"allow_ui_navigation": True})
        require(not refused, reply)
        rows = reply["strips"]["rows"]
    else:
        rows = it.resource("logic://mixer")["strips"]
    ref, = [r["mixer_strip_ref"] for r in rows if r.get("name") == name]
    require(ref.startswith("mix_"), ref)
    return ref


def threshold(it, name):
    """Read the editor directly. An unselected insert can swallow its first press (LB-190)."""
    owned(it)
    windows = lambda: list(it.get(it.app(), "AXWindows") or [])
    editors = lambda: [w for w in windows() if it.get(w, "AXTitle") == name and not it.get(w, "AXDocument")]
    prior = windows()
    editor = None
    try:
        for _ in range(2):
            if editors():
                break
            button, = [b for g in it.ax.children(strip(it, name)) if it.get(g, "AXDescription") == "Compressor"
                       for b in it.ax.children(g) if it.L.matches(it.get(b, "AXDescription"), "pluginSlotOpenControl")]
            it.ax.perform(button, "AXPress")
            end = time.monotonic() + 1.5
            while not editors() and time.monotonic() < end:
                time.sleep(.1)
        editor, = editors()

        def reading():
            sliders = [e for e, _ in it.ax.walk(editor, 12) if it.get(e, "AXRole") == "AXSlider"
                       and it.get(e, "AXDescription") == "Threshold"]
            if len(sliders) == 1 and it.get(sliders[0], "AXValue") is not None:
                return [float(it.get(sliders[0], "AXValue"))]

        value, = wait(reading, 5)
        require(0 <= value <= 100, value)
        it.note(native_threshold=value, strip=name)
        return value
    finally:
        if editor is not None and editor not in prior and editor in windows():
            it.ax.perform(it.get(editor, "AXCloseButton"), "AXPress")
            wait(lambda: editor not in windows(), 4)


def rename(it, old):
    owned(it)
    row = strip(it, old)

    def field():
        item, = [e for e in it.ax.children(row) if it.get(e, "AXRole") == "AXTextField"
                 and it.L.matches(it.get(e, "AXDescription"), "mixerStripNameField")]
        return item

    # LB-167. Acquire the plate from outside the Mixer, then use its own focused editor.
    it.ax.set(it.content_area(it.window()), "AXFocused", True)
    time.sleep(.5)
    it.ax.set(field(), "AXFocused", True)
    editor = wait(lambda: field() if it.get(it.app(), "AXFocusedUIElement") == field() else None, 3)
    require(it.get(editor, "AXValue") == old and it.get(editor, "AXWindow") == it.window(), "name editor changed")
    require(it.ax.set(editor, "AXValue", RENAMED) == 0, "name setter refused")
    it.ax.perform(editor, "AXConfirm")
    wait(lambda: it.read_strip_names().count(RENAMED) == 1 and old not in it.read_strip_names()
         and it.get(it.app(), "AXFocusedUIElement") != editor)


def measure(it, results):
    changes = {"selection": [], "view": []}

    def snapshot():
        rows = graph_layout(it)
        return (it.read_tracks_selected(), [selected for _, _, selected in rows]), (
            it.read_mixer_visible(), it.ax.frame(it.mixer_area()), [(n, frame) for n, frame, _ in rows])

    def call(op, params):
        owned(it)
        before = settled(snapshot)
        try:
            return it.call("plugins." + op, params)
        finally:
            try:
                after = settled(snapshot)
                for key, a, b in zip(changes, before, after):
                    if a != b:
                        changes[key].append((op, a, b))
            except Exception as exc:
                for key in changes:
                    changes[key].append((op, str(exc)))
                raise

    def write(ref, value):
        return call("set_param_verified", dict(target_ref=ref, insert=0, plugin="Compressor",
                    param="threshold", unit="percent", value=value, mode="duplicate_applyback",
                    project_expected_path=str(it.copy)))

    def point(key, action):
        try:
            action()
            results[key] = None
        except Exception as exc:
            results[key] = repr(exc)

    def exercise(name, kind):
        def inventory():
            ref = reference(it, name, inspect=kind == "aux")
            reply, refused = call("get_inventory", dict(target_ref=ref))
            native = it.strip(strip(it, name))["inserts"]
            found = [(p["insert"], p["name"]) for p in reply.get("plugins", []) if p["occupied"]]
            require(not refused and reply.get("state") == "A" and reply.get("complete") is True
                    and reply.get("mixer_strip_name") == name and reply.get("target_ref") == ref
                    and found == [(0, "Compressor")] and [p[0] for p in native] == ["Compressor"], (reply, native))

        point(kind + "-inventory", inventory)
        before = threshold(it, name)
        desired = 42 if before != 42 else 57

        def move(value):
            reply, refused = write(reference(it, name), value)
            seen = threshold(it, name)
            require(not refused and reply.get("state") == "A" and seen == value, (reply, seen))

        def read():
            reply, refused = call("get_param_verified", dict(target_ref=reference(it, name), insert=0, param="threshold"))
            seen = threshold(it, name)
            require(not refused and reply.get("state") == "A" and reply.get("observed_raw") == seen == desired,
                    (reply, seen))

        try:
            point(kind + "-set", lambda: move(desired))
            point(kind + "-read", read)
        finally:
            point(kind + "-restore", lambda: move(before))

    def prepare(name):
        current = it.strip(strip(it, name))["inserts"]
        require(not current, current)
        reply, refused = it.call("mixer.insert_plugin", dict(target_ref=reference(it, name), slot=0,
                                                            plugin_name="Compressor", confirmed=True))
        require(not refused and [p[0] for p in it.strip(strip(it, name))["inserts"]] == ["Compressor"], reply)

    def run(kind, action):
        try:
            action()
        except Exception as exc:
            for key in POINTS:
                if key.startswith(kind + "-") or (kind == "renamed" and key == "stale"):
                    results.setdefault(key, repr(exc))

    # The unmodified R11 has four tracks followed by Stereo Out and Master.
    names = it.read_strip_names()
    require(len(names) == 6 and names[4] and names.count(names[4]) == 1, names)
    output = names[4]
    run("output", lambda: (prepare(output), exercise(output, "output")))

    def aux():
        reply, refused = it.recipe_call("mixer.ensure_aux_bus_verified", dict(track=0, via="send", name=AUX))
        require(not refused and it.strip(strip(it, AUX))["input"], reply)
        prepare(AUX)
        exercise(AUX, "aux")

    def renamed():
        old = reference(it, output)
        rename(it, output)

        def stale():
            before = threshold(it, RENAMED)
            reply, _ = write(old, 57 if before != 57 else 42)
            after = threshold(it, RENAMED)
            require(reply.get("error") == "stale_target_reference" and reply.get("write_attempted") is False
                    and before == after, (reply, before, after))

        point("stale", stale)
        exercise(RENAMED, "renamed")

    run("aux", aux)
    run("renamed", renamed)
    for key, failures in changes.items():
        results[key] = repr(failures) if failures else None
        if not any(results.get(kind + "-set", "missing") is None for kind in ("output", "aux")):
            results[key] = "no successful write"


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--binary", type=Path, required=True)
    parser.add_argument("--out", type=Path, required=True)
    parser.add_argument("--locale", choices=["ko-KR", "fr-FR"])
    args = parser.parse_args()
    it, results, error = None, {}, "precondition failed"

    def expire(*_):
        raise Deadline("time limit")

    signal.signal(signal.SIGALRM, expire)
    signal.alarm(510)
    try:
        out = args.out.resolve()
        out.mkdir(parents=True, exist_ok=False)
        it = Live(str(args.binary.resolve()), out, False)
        require(it.osa("get count of documents") == "0", "start with no documents open")
        it.copy = out / "Mixer2038.logicx"
        shutil.copytree(FIXTURE, it.copy)
        subprocess.run(["open", "-b", it.L.LOGIC_BUNDLE, str(it.copy)], check=True, timeout=30)
        it.bring(it.L.LOGIC_BUNDLE)
        it.pinned_document = str(it.copy)
        it.ready()
        locale = it.locale()
        require(locale in ("ko-KR", "fr-FR") and args.locale in (None, locale), locale)
        it.note(locale=locale)
        it.start()
        visible = it.read_mixer_visible()
        with it.mixer_for_read():
            measure(it, results)
        require(it.read_mixer_visible() == visible, "Mixer visibility changed")
    except (Deadline, Exception) as exc:
        error = repr(exc)
        results["view"] = error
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
            require(it and it.copy, "no owned copy")
            close_copy(it)
            results["cleanup"] = None
        except (Deadline, Exception) as exc:
            results["cleanup"] = repr(exc)
        signal.alarm(0)
    for key in POINTS:
        reason = results.get(key, error)
        print(f"PASS {key}" if reason is None else f"FAIL {key} {' '.join(reason.split())[:500]}")
    passed = sum(results.get(k, error) is None for k in POINTS)
    print(f"RESULT {passed}/{len(POINTS)}")
    return int(passed != len(POINTS))


if __name__ == "__main__":
    raise SystemExit(main())
