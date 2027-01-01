#!/usr/bin/env python3
"""set_output_verified while the Mixer has no selected strip and a track is selected (LB-200).

Run with Logic running and no documents. Logic comes into this state after undoing created tracks; writing an empty
selection is tried first. Works on a copy of the R11 fixture and closes it without saving.
"""
import argparse
from pathlib import Path
import shutil
import signal
import tempfile

from recipe_runner import Live, wait_for

FIXTURE = Path.home() / ".hermes/cache/logic-cto/impl-logic13/R11/fixture/QualFixtureR11.logicx"


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--binary", required=True)
    parser.add_argument("--out", type=Path, required=True)
    args = parser.parse_args()
    out = args.out.resolve()
    out.mkdir(parents=True, exist_ok=True)
    work = Path(tempfile.mkdtemp(dir=out))
    project = work / "Empty.logicx"
    it, results = Live(args.binary, out, False), []

    def check(name, ok, detail=""):
        results.append(bool(ok))
        print("PASS" if ok else "FAIL", name, str(detail)[:700], flush=True)

    def done(op, **params):
        reply, failed = it.call(op, params)
        if failed:
            raise RuntimeError(f"{op}: {str(reply)[:600]}")
        return reply

    def strips():
        area = it.mixer_area()
        chosen = it.get(area, "AXSelectedChildren") or []
        return [name for name, e in it.named_strips(area) if e in chosen]

    def empty(track):
        """A selected track beside a Mixer without a selected strip; how it was reached, or None."""
        done("tracks.select", index=track)
        it.ax.set(it.mixer_area(), "AXSelectedChildren", [])
        if wait_for(strips, lambda s: s == [], 1) == [] and it.read_tracks_selected() == [track]:
            return "written"
        for _ in range(3):
            done("tracks.create_audio")
            it.call("edit.undo", {})
            seen = (strips(), it.read_tracks_selected())
            print("SEEN after undo of a created track", seen, flush=True)
            if seen[0] == [] and len(seen[1]) == 1:
                return "undo"
        return None

    def timeout(*_):
        raise TimeoutError("probe deadline")

    signal.signal(signal.SIGALRM, timeout)
    signal.alarm(270)
    try:
        if it.osa("get count of documents") != "0":
            raise RuntimeError("a document is open")
        shutil.copytree(FIXTURE, project)
        it.start()
        done("project.open", path=str(project), confirmed=True)
        it.pinned_document = str(project)
        it.ready(30)
        it.copy = project
        it.learn()
        with it.mixer_for_read():
            plan = done("mixer.ensure_aux_bus_verified", track=0, via="send", name="Empty return")
            made = done("mixer.ensure_aux_bus_verified", track=0, via="send", name="Empty return", confirmed=True,
                        allow_create_aux=True, idempotency_key=plan["idempotency_key"],
                        confirmed_plan_hash=plan["confirmed_plan_hash"])
            bus = {"kind": "bus", "number": made["bus"]}
            stereo = {"kind": "stereo_output"}
            for op, before, after in (("get", stereo, None), ("set", stereo, bus), ("set", bus, stereo)):
                ref = it.reference(1, require_header=False)
                how = empty(1)
                check(f"state_before_{op}_{(after or before)['kind']}", how, (how, strips(), it.read_tracks_selected()))
                if not how:
                    break
                params = dict(target_ref=ref)
                if after:
                    params.update(destination=after, expected_current=before)
                reply, failed = it.call(f"mixer.{op}_output_verified", params)
                shown = it.read_strip(1, "output")
                check(f"{op}_{(after or before)['kind']}", not failed and shown == (after or before), (shown, reply))
                print("SEEN selection afterwards", strips(), it.read_tracks_selected(), flush=True)
    except Exception as exc:
        check("run", False, f"{type(exc).__name__}: {exc}")
    finally:
        signal.alarm(60)
        if it.server:
            if it.osa("get count of documents") == "1" and it.osa("get path of every document") == str(project):
                it.call("project.close", dict(path=str(project), saving="no", confirmed=True))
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
