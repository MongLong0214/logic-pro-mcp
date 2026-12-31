#!/usr/bin/env python3
"""The open Tempo List while a second program reads it (#2074, LB-240). Run without documents, in any language.

The tempo mode is set once in Project Settings: from then on Logic replaces the rows of the open list whenever its
windows are walked through, by the server itself or by another program.
A second process reads the list with a pause of 100, 20 and 0 ms between its turns; beside it the server sets the
tempo, reads the tempo map and edits the event, --times each. `--control` is the server that has to fail.
"""
import argparse
import json
from pathlib import Path
import shutil
import subprocess
import sys
import time

HERE = Path(__file__).resolve().parent
sys.path[:0] = [str(HERE), str(HERE.parents[1])]
PAUSES = (.1, .02, 0)


def reader(pause):
    """The second program: rows, cells, groups and their texts, turn after turn, until its input is closed."""
    import select
    import logic_live_ax as L
    ax = L.AX()
    app = ax.f["AXUIElementCreateApplication"](L.logic_pid())
    table = next(e for w in ax.value(app, "AXWindows") for e, _ in ax.walk(w, 12) if ax.value(e, "AXRole") == "AXTable"
                 and len(ax.children(ax.value(e, "AXHeader")) if ax.value(e, "AXHeader") else []) == 3)
    turns = replaced = broken = 0
    last, start = None, time.monotonic()
    while not select.select([sys.stdin], [], [], pause)[0]:
        rows = ax.value(table, "AXRows") or []
        cells = [c for row in rows for c in ax.children(row)]
        texts = [ax.value(g, "AXDescription") for c in cells for g in ax.children(c)]
        turns += 1
        broken += len(cells) != 3 * len(rows) or len(texts) != len(cells) or None in texts
        replaced += last is not None and rows != last
        last = rows
    print(json.dumps(dict(turns=turns, rows_replaced=replaced, broken=broken,
                          ms=round((time.monotonic() - start) * 1000 / max(turns, 1), 1))))


def session(binary, setter, out, times, tally, tab=False):
    from probe_304 import read, owned, require
    from recipe_runner import FIXTURE, Live, wait_for
    out.mkdir(parents=True)
    it = Live(str(binary), out, False)
    it.copy = out / "Tempo.logicx"
    it.pinned_document = str(it.copy)
    shutil.copytree(FIXTURE, it.copy)
    subprocess.run(["open", "-b", it.L.LOGIC_BUNDLE, str(it.copy)], check=True, timeout=30)
    try:
        it.bring(it.L.LOGIC_BUNDLE)
        it.ready()
        time.sleep(1)
        it.note(locale=it.locale(), binary=str(binary))
        windows = lambda: list(it.get(it.app(), "AXWindows") or [])
        old = windows()
        it.press_menu(["editMenuBar", "tempoMenuItem", "showTempoListMenuItem"])
        window, = wait_for(lambda: [w for w in windows() if w not in old and owned(it, w)], bool, 6)
        # After the tempo mode was set in Project Settings, a walk through Logic's windows replaces the rows of the
        # open list (S11-langs-cause2074). v3.24.0 can't set the mode, so the server under test does it for all.
        it.binary = str(setter)
        it.start()
        reply, _ = it.call("project.tempo_mode", {"mode": "adapt", "confirmed": True})
        require(reply.get("state") == "A", reply)
        it.server.stdin.close()
        it.server.wait(15)
        table = next(e for e, _ in it.ax.walk(window, 12) if it.get(e, "AXRole") == "AXTable")
        dead = 0
        for _ in range(10):
            row = it.get(table, "AXRows")[0]
            for w in windows():
                for e, _ in it.ax.walk(w, 12):
                    it.get(e, "AXRole")
            dead += not it.ax.children(row)
        print(out.name, f"rows dead after a walk through the windows {dead}/10", flush=True)
        if tab:
            # The same list as a tab of the List Editors, in the Tracks window.
            it.ax.perform(it.get(window, "AXCloseButton"), "AXPress")
            time.sleep(.6)
            window = it.window()
            if it.get(it.pane("listEditors"), "AXValue") != 1:
                it.ax.perform(it.pane("listEditors"), "AXPress")
                time.sleep(1)
            choice, = [e for e, _ in it.ax.walk(window, 6) if it.get(e, "AXRole") == "AXRadioButton" and any(
                it.L.matches(it.get(e, k) or "", "tempoSliderContainsLabel") for k in ("AXTitle", "AXDescription"))]
            it.ax.perform(choice, "AXPress")
            time.sleep(1)
        it.binary = str(binary)
        it.start()

        def tempo_map():
            response = it.send("resources/read", {"uri": "logic://tempo/map"})
            it.note(map=response)
            body = json.loads(response["result"]["contents"][0]["text"])
            return dict(hint=body.get("hint") or body.get("reason"), generation=body.get("generation"),
                        path=body.get("project_file_path"), events=(body.get("data") or {}).get("events"))

        def listed():
            # Its own reading breaks as well while the reader runs, so it is taken after it has ended.
            return [e["tempo"] for e in read(it, window)]

        require(listed() == [120], ("start", listed()))
        for pause in ((None,) if tab else (None, *PAUSES)):
            beside = pause is not None and subprocess.Popen(
                [sys.executable, "-B", str(HERE / "probe_2074.py"), "--reader", str(pause)],
                stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True)
            time.sleep(1.5 if beside else 0)
            rows = {"set_tempo": [], "tempo_map": [], "set_tempo_event": []}
            expected = 120
            try:
                for i in range(times):
                    goal = 121 if i % 2 == 0 else 120
                    start = time.monotonic()
                    reply, refused = it.call("transport.set_tempo", {"tempo": goal})
                    good = not refused and reply.get("state") == "A" and reply.get("observed") == goal
                    if good:
                        expected = goal
                    rows["set_tempo"].append((good, time.monotonic() - start, reply))
                for i in range(times):
                    start = time.monotonic()
                    body = tempo_map()
                    good = [e.get("tempo") for e in body.get("events") or []] == [expected]
                    rows["tempo_map"].append((good, time.monotonic() - start, body))
                for i in range(times):
                    body = next((b for b in (tempo_map() for _ in range(5)) if b.get("events") and b.get("generation")), None)
                    if body is None:
                        rows["set_tempo_event"].append((False, 0, {"hint": "no tempo map to start from"}))
                        continue
                    goal = 121 if expected == 120 else 120
                    params = dict({k: body[k] for k in ("generation", "path", "events")},
                                  position=body["events"][0]["position"], bpm=goal, confirmed=True)
                    start = time.monotonic()
                    reply, refused = it.call("project.set_tempo_event", params)
                    good = not refused and reply.get("state") == "A"
                    if good:
                        expected = goal
                    rows["set_tempo_event"].append((good, time.monotonic() - start, reply))
            finally:
                told = json.loads(beside.communicate("\n", timeout=20)[0]) if beside else None
            time.sleep(.5)
            final = listed()
            for op, done in rows.items():
                wrong = [r.get("hint") or r.get("error") or json.dumps(r)[:200] for good, _, r in done if not good]
                name = f"{op}-{'alone' if pause is None else f'{round(pause * 1000)}ms'}"
                tally[name] = len(done) - len(wrong), len(done), wrong
                print(out.name, name, f"{len(done) - len(wrong)}/{len(done)}", "slowest",
                      round(max(s for _, s, _ in done), 2), "s", "reader", told, "list", final, wrong[:2], flush=True)
            if final != [120]:
                it.call("transport.set_tempo", {"tempo": 120})
            require(final == [expected], ("the list and the answers differ", final, expected))
    finally:
        if it.server:
            it.server.stdin.close()
            it.server.wait(15)
        it.record.close()
        it.osa(f"close (every document whose path is {json.dumps(str(it.copy))}) saving no")
        time.sleep(1)
        shutil.rmtree(it.copy)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--binary", required=True)
    parser.add_argument("--out", type=Path, required=True)
    parser.add_argument("--control", type=Path)
    parser.add_argument("--before", type=Path, help="the server before the change, measured beside it, judged by nobody")
    parser.add_argument("--times", type=int, default=10)
    parser.add_argument("--tab", action="store_true", help="the list as a tab of the Tracks window, without a second reader")
    args = parser.parse_args()
    results = []
    for name, binary in (("control", args.control), ("before", args.before), ("candidate", args.binary)):
        if not binary:
            continue
        tally = {}
        try:
            session(binary, args.binary, args.out.resolve() / name, args.times, tally, args.tab)
        except Exception as error:
            print(name, "stopped", repr(error), flush=True)
            if name != "before":
                results.append((name, False, repr(error)))
        if name == "control":
            wrong = [w for _, _, texts in tally.values() for w in texts if "-25202" in str(w)]
            results.append(("control-shows-the-error", bool(wrong), f"{len(wrong)} answers with -25202"))
        elif name == "candidate":
            results += [(point, good == count, f"{good}/{count} {wrong[:1]}") for point, (good, count, wrong) in tally.items()]
    for point, ok, detail in results:
        print("PASS" if ok else "FAIL", point, detail)
    passed = sum(ok for _, ok, _ in results)
    print(f"RESULT {passed}/{len(results)}")
    return int(passed != len(results))


if __name__ == "__main__":
    if sys.argv[1:2] == ["--reader"]:
        reader(float(sys.argv[2]))
    else:
        raise SystemExit(main())
