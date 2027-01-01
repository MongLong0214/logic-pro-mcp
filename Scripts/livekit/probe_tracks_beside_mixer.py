#!/usr/bin/env python3
"""Tracks while the Mixer leaves no room for the track list (#2075, LB-259).

Run with Logic running and no documents. The fixture was saved with a Mixer that takes the whole height: when it is
shown, Logic names the track headers no more. Selections are read by this probe from the Mixer and, after the Mixer is
hidden again, from the headers. The copy is closed without saving.
"""
import argparse
from pathlib import Path
import shutil
import signal
import tempfile

from recipe_runner import Live, wait_for

FIXTURE = Path.home() / ".hermes/cache/logic-cto/train-e-live/fixture/FlexPitch.logicx"


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--binary", required=True)
    parser.add_argument("--out", type=Path, required=True)
    args = parser.parse_args()
    out = args.out.resolve()
    out.mkdir(parents=True, exist_ok=True)
    work = Path(tempfile.mkdtemp(dir=out))
    project = work / "Tracks.logicx"
    it, results = Live(args.binary, out, False), []
    get = it.get

    def check(name, ok, detail=""):
        results.append(bool(ok))
        print("PASS" if ok else "FAIL", name, str(detail)[:900], flush=True)

    def call(op, **params):
        reply, failed = it.call(op, params)
        return reply, failed

    def listed():
        return [e for e, _ in it.ax.walk(it.window(), 14) if get(e, "AXRole") == "AXGroup"
                and it.L.matches(get(e, "AXDescription"), "trackHeadersDescription")]

    def strips():
        area = it.mixer_area()
        chosen = get(area, "AXSelectedChildren") or []
        return [name for name, e in it.named_strips(area) if e in chosen]

    def mixer(shown):
        button = it.pane("mixer")
        if bool(get(button, "AXValue")) != shown:
            it.ax.perform(button, "AXPress")
        wait_for(lambda: bool(listed()) != shown, bool, 4)

    def tracks():
        # A snapshot can be stale in the first seconds after a project was opened; the answer says so and asks to repeat.
        report, failed = wait_for(lambda: call("project.inspect_session", scope="whole_project", domains=["tracks"]),
                                  lambda reply: reply[0].get("error") != "stale_snapshot", 8)
        found = report.get("tracks", {})
        return [row.get("name") for row in found.get("rows", [])], found.get("coverage"), found.get("read_failure"), found.get("next_step")

    def timeout(*_):
        raise TimeoutError("probe deadline")

    signal.signal(signal.SIGALRM, timeout)
    signal.alarm(200)
    try:
        if it.osa("get count of documents") != "0":
            raise RuntimeError("a document is open")
        shutil.copytree(FIXTURE, project)
        it.start()
        reply, failed = call("project.open", path=str(project), confirmed=True)
        if failed:
            raise RuntimeError(f"open {str(reply)[:300]}")
        it.pinned_document, it.copy = str(project), project
        it.ready(30)
        for window in list(get(it.app(), "AXWindows") or []):
            if window != it.window():
                it.ax.perform(get(window, "AXCloseButton"), "AXPress")
        headers = it.headers()
        names = [next(get(c, "AXDescription") for c in it.ax.children(h) if get(c, "AXRole") == "AXTextField") for h in headers]
        check("list_shown_without_mixer", len(listed()) == 1 and len(names) > 3, names)

        reply, failed = call("tracks.select", index=3)
        check("select_with_hidden_mixer", not failed and reply.get("state") == "A" and it.read_tracks_selected() == [3], reply)
        check("mixer_hidden_again", not get(it.pane("mixer"), "AXValue"))

        mixer(True)
        check("no_list_beside_mixer", listed() == [], it.ax.frame(it.window()))
        seen = tracks()
        check("inspect_reads_the_tracks", seen[0] == names, seen)
        reply, failed = call("tracks.select", index=2)
        check("select_beside_mixer", not failed and reply.get("state") == "A" and strips() == [names[2]], (strips(), reply))
        reply, failed = call("project.get_regions")
        check("regions_say_why", failed and "upper edge" in str(reply), reply)
        reply, failed = call("tracks.rename", index=1, name="Must not happen")
        check("rename_is_refused", failed, reply)

        it.server.stdin.close()
        it.server.wait(20)
        it.start()
        seen = tracks()
        check("a_new_server_says_why", seen[0] == [] and "upper edge" in str(seen[3]), seen)
        reply, failed = call("tracks.select", index=1)
        check("a_new_server_refuses_with_the_reason", failed and "upper edge" in str(reply) and strips() == [names[2]], reply)

        mixer(False)
        now = [next(get(c, "AXDescription") for c in it.ax.children(h) if get(c, "AXRole") == "AXTextField") for h in it.headers()]
        check("headers_agree_afterwards", now == names and it.read_tracks_selected() == [2], (now, it.read_tracks_selected()))
    except Exception as exc:
        check("run", False, f"{type(exc).__name__}: {exc}")
    finally:
        signal.alarm(60)
        if it.server:
            if it.osa("get count of documents") == "1" and it.osa("get path of every document") == str(project):
                call("project.close", path=str(project), saving="no", confirmed=True)
            it.server.stdin.close()
            it.server.wait(20)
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
