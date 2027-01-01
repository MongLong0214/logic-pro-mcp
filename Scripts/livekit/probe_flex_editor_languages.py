#!/usr/bin/env python3
"""project.offline_read recognises an open Flex Pitch editor in the language Logic runs in (#1028).

Run with Logic running and no documents. The same region is read before the editor is open ("saved"), with it
("editor_bound"), and once more by --control, an older binary, on the same open editor. Nothing is written to the
fixture; the copy is closed without saving.
"""
import argparse
from pathlib import Path
import shutil
import signal
import sys
import tempfile
import time

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import language_pairs  # noqa: E402
from probe_305 import audio_source, foreground_tracks, require  # noqa: E402
from recipe_runner import Live  # noqa: E402
import struct  # noqa: E402

FIXTURE = Path.home() / ".hermes/cache/logic-cto/train-e-live/fixture/FlexPitch.logicx"
REGION = "v030-tone2"
OPEN = "Open Audio Track Editor"


def within(seconds, ready):
    end = time.monotonic() + seconds
    while True:
        value = ready()
        if value or time.monotonic() > end:
            return value
        time.sleep(.2)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--binary", required=True)
    parser.add_argument("--control", help="a binary from before the repair")
    parser.add_argument("--out", type=Path, required=True)
    args = parser.parse_args()
    out = args.out.resolve()
    out.mkdir(parents=True, exist_ok=True)
    work = Path(tempfile.mkdtemp(dir=out))
    project = work / "Flex.logicx"
    it, results = Live(args.binary, out, False), []
    get = it.get

    def timeout(*_):
        raise TimeoutError("probe deadline")

    def check(name, ok, detail):
        results.append(bool(ok))
        print("PASS" if ok else "FAIL", name, detail, flush=True)

    def read():
        reply, failed = it.call("project.offline_read", dict(path=str(project)))
        require(not failed, f"offline_read {str(reply)[:240]}")
        region, = [r for r in reply["project"]["regions"] if r.get("flex_notes")]
        return region.get("flex_analysis_status"), region.get("flex_editor_unread")

    def end_server():
        it.server.stdin.close()
        it.server.wait(20)

    import Quartz
    signal.signal(signal.SIGALRM, timeout)
    signal.alarm(240)
    try:
        require(it.osa("get count of documents") == "0", "a document is open")
        shutil.copytree(FIXTURE, project)
        locale = it.locale()
        opens = {OPEN} if locale == "en-US" else {
            shown for shown, attribute, _ in language_pairs.census_pairs(language_pairs.REPO)[(language_pairs.fold(OPEN), locale)]
            if attribute == "AXTitle"}
        data, head, _ = audio_source(project)
        row = struct.unpack_from("<H", data, head + 20)[0] - 1
        it.start()
        reply, failed = it.call("project.open", dict(path=str(project), confirmed=True))
        require(not failed, f"open {str(reply)[:240]}")
        it.pinned_document = str(project)
        it.ready(30)
        arrange = it.window()

        def others():
            return [w for w in get(it.app(), "AXWindows") or [] if w != arrange and get(w, "AXRole") == "AXWindow"]

        def command():
            return next((e for e, _ in it.ax.walk(get(it.app(), "AXMenuBar"), 3)
                         if get(e, "AXTitle") in opens and get(e, "AXEnabled")), None)

        # Logic draws the editor of the last save late; the menu command is off while one exists (#305).
        require(within(10, lambda: others() or command()), "neither an editor nor its menu command")
        for window in others():
            require(it.ax.perform(get(window, "AXCloseButton"), "AXPress") == 0, "editor close failed")
        require(within(10, lambda: not others()), "a second window stays open")

        foreground_tracks(it, arrange)
        header = it.headers(arrange)[row]
        rail = get(header, "AXParent")
        reply, failed = it.call("tracks.select", dict(index=row))
        if failed:
            # Seen in this fixture in every language; not what this probe is about. Click the name as a user does.
            print("SEEN select refused", reply.get("error"), "rail:",
                  [(get(e, "AXRole"), get(e, "AXSelected"), get(e, "AXDescription")) for e in it.ax.children(rail)], flush=True)
            # select shows a hidden Mixer for its reading: what is left of the track list then?
            with it.mixer_for_read():
                lists = [(get(e, "AXRole"), get(e, "AXDescription"), get(e, "AXIdentifier"), it.ax.frame(e),
                          len(it.ax.children(e))) for e, _ in it.ax.walk(arrange, 12)
                         if get(e, "AXRole") == "AXList" or it.L.matches(get(e, "AXDescription"), "trackHeadersDescription")]
                print("SEEN with the Mixer shown: window", it.ax.frame(arrange), "lists", lists, flush=True)
            foreground_tracks(it, arrange)
            name, = [e for e in it.ax.children(header) if get(e, "AXRole") == "AXTextField"]
            x, y, width, height = it.ax.frame(name)
            for kind in (Quartz.kCGEventLeftMouseDown, Quartz.kCGEventLeftMouseUp):
                Quartz.CGEventPost(Quartz.kCGHIDEventTap,
                                   Quartz.CGEventCreateMouseEvent(None, kind, (x + width / 2, y + height / 2), Quartz.kCGMouseButtonLeft))
        require(within(3, lambda: list(get(rail, "AXSelectedChildren") or []) == [header]), "track not selected alone")
        region, = [e for e, _ in it.ax.walk(arrange, 16) if get(e, "AXRole") == "AXLayoutItem" and get(e, "AXDescription") == REGION]
        if not get(region, "AXSelected"):
            it.ax.set(region, "AXSelected", True)
        require(within(3, lambda: get(region, "AXSelected")), "region not selected")
        print("SEEN", locale, repr(get(header, "AXDescription")), repr((get(region, "AXHelp") or "")[:90]), flush=True)
        status, why = read()
        check("closed_editor_is_not_bound", status == "saved", f"{status}: {why}")

        item = within(10, command)
        require(item, f"editor menu unavailable {sorted(opens)}")
        it.ax.perform(item, "AXPress")
        require(within(10, others), "no editor window")
        editor, = others()

        def flex():
            return [str(get(e, "AXValue")) for e, _ in it.ax.walk(editor, 12)
                    if get(e, "AXRole") == "AXPopUpButton" and "Flex" in str(get(e, "AXValue"))]

        within(8, flex)
        it.ax.perform(editor, "AXRaise")
        it.ax.set(editor, "AXMain", True)
        require(within(4, lambda: get(it.app(), "AXMainWindow") == editor), "editor did not become main")
        print("SEEN", locale, "mode", flex(), "button", [str(get(e, "AXHelp")) for e, _ in it.ax.walk(editor, 12)
              if get(e, "AXRole") == "AXCheckBox" and "Flex" in str(get(e, "AXHelp"))], flush=True)
        status, why = read()
        check("open_editor_is_bound", status == "editor_bound", f"{status}: {why}")
        if args.control:
            end_server()
            it.binary = args.control
            it.start()
            status, why = read()
            check("older_binary_did_not_bind", status == "saved", f"{status}: {why}")
    except Exception as exc:
        check("run", False, f"{type(exc).__name__}: {exc}")
    finally:
        signal.alarm(60)
        if it.server:
            if it.osa("get count of documents") == "1" and it.osa("get path of every document") == str(project):
                it.call("project.close", dict(path=str(project), saving="no", confirmed=True))
            end_server()
        it.record.close()
        if it.osa("get count of documents") == "0":
            shutil.rmtree(work)
        else:
            check("cleanup", False, f"a document is still open, kept {work}")
        signal.alarm(0)
    print(f"RESULT {sum(results)}/{len(results)}")
    return int(not results or not all(results))


if __name__ == "__main__":
    raise SystemExit(main())
