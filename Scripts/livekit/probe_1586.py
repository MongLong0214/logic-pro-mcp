#!/usr/bin/env python3
"""Run under LIVE.lock with Logic already running and no document open."""
import argparse
import json
import os
import shutil
import signal
import subprocess
import time
from contextlib import contextmanager
from pathlib import Path

from recipe_runner import FIXTURE, Live


@contextmanager
def fixture(binary, out):
    it = Live(binary, out, False)
    copy = out / "Probe.logicx"
    opened = False
    try:
        if "LOGIC_PRO_MCP_QUALIFICATION_SIGNING_KEY" in os.environ:
            raise RuntimeError("remove signing material before starting a live candidate")
        if not it.L.logic_pid() or it.read_document_count() != 0:
            raise RuntimeError("need running Logic with no open documents")
        try:
            shutil.copytree(FIXTURE, copy)
        except BaseException:
            if copy.is_dir():
                shutil.rmtree(copy)
            raise
        it.copy, it.fixture, it.pinned_document = copy, FIXTURE, str(copy)
        opened = True
        subprocess.run(["open", "-b", it.L.LOGIC_BUNDLE, str(copy)], check=True, timeout=30)
        it.bring(it.L.LOGIC_BUNDLE)
        it.ready()
        yield it
    finally:
        signal.alarm(75)
        try:
            if it.server:
                try:
                    it.server.stdin.close()
                    it.server.wait(12)
                except (BrokenPipeError, subprocess.TimeoutExpired):
                    it.server.kill()
                    it.server.wait(5)
        finally:
            it.record.close()
            if opened:
                subprocess.run(["osascript", "-e", 'tell application "Logic Pro" to close '
                                f'(every document whose path is {json.dumps(str(copy))}) saving no'],
                               check=True, timeout=25)
                if it.read_document_count():
                    raise RuntimeError("cannot confirm fixture closed")
                shutil.rmtree(copy)


def run(points, measure):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--binary", type=Path, required=True)
    parser.add_argument("--out", type=Path, required=True)
    args = parser.parse_args()
    out = args.out.resolve()
    passed = set()
    reason = "not observed"

    def timeout(*_):
        raise TimeoutError("probe deadline")

    signal.signal(signal.SIGALRM, timeout)
    signal.signal(signal.SIGTERM, timeout)
    signal.alarm(500)
    try:
        out.mkdir(parents=True)
        with fixture(args.binary.resolve(strict=True), out) as it:
            measure(it, passed)
        passed.add("cleanup")
    except (Exception, KeyboardInterrupt) as error:
        reason = " ".join(str(error).split()) or type(error).__name__
    finally:
        signal.alarm(0)
    points = [*points, "cleanup"]
    for point in points:
        print(f"PASS {point}" if point in passed else f"FAIL {point} {reason}")
    print(f"RESULT {len(passed)}/{len(points)}")
    return int(set(points) != passed)


def measure(it, passed):
    it.start()
    names = it.read_tracks()
    index, = it.read_tracks_selected()
    if not all(names) or len(set(names)) != len(names):
        raise RuntimeError(f"ambiguous AX names {names}")
    before = set(it.read_mutes())
    changed = before ^ {index}

    def check(expected):
        if it.read_tracks() != names or it.read_tracks_selected() != [index]:
            raise RuntimeError("AX selection or track inventory changed")
        actual = set(it.read_mutes())
        start = time.time()
        envelope = it.resource("logic://tracks")
        receipt = it.last.get("system.refresh_cache", {})
        if (receipt.get("refreshed") is not True or receipt.get("source") != "ax_fallback_poller"
                or "tracks" not in receipt.get("changed_sections", [])):
            raise RuntimeError(f"no native tracks advance {receipt}")
        rows = envelope["data"]
        it.note(ax_mutes=sorted(actual), envelope=envelope, started=start)
        if (actual != expected or [row["name"] for row in rows] != names
                or [r["isMuted"] for r in rows] != [i in actual for i in range(len(names))]
                or envelope.get("acquisition") != "cache" or envelope.get("source") != "ax_live"
                or not start < envelope["observed_at_unix"] <= time.time()):
            raise RuntimeError(f"AX mutes {actual}, expected {expected}, see records.jsonl")

    check(before)
    passed.add("fresh-tracks")
    for label, expected in [("tracks.mute", changed), ("restore", before)]:
        reply, refused = it.call("tracks.mute", {"index": index, "enabled": index in expected})
        check(expected)
        if refused or reply.get("state") != "A":
            raise RuntimeError(f"unverified call {reply}")
        passed.add(label)
    check(before)
    passed.add("following-read")


def caller(it, passed):
    measure(it, passed)
    index, = it.read_tracks_selected()
    names = it.read_tracks()
    # Only the probe's disposable document is touched. Test the hidden path even if it opened visible.
    visible = it.read_mixer_visible()
    if visible:
        it.ax.perform(it.pane("mixer"), "AXPress")
        if it.settle("mixer_visible", lambda value: not value):
            raise RuntimeError("could not establish a hidden Mixer")
    try:
        with it.mixer_for_read():
            mixer, = it.project_mixers(it.window())
            selected, = it.get(mixer, "AXSelectedChildren") or []
            expected = it.strip(selected)["name"]
        focus = it.get(it.app(), "AXFocusedUIElement")
        mutes = it.read_mutes()
        if (focus is None or it.read_mixer_visible() or it.read_tracks_selected() != [index]
                or expected != names[index]):
            raise RuntimeError("could not restore hidden Mixer baseline")
        params = {"allow_ui_navigation": True}
        front, started = it.front(), time.monotonic()
        request = it.submit("tools/call", {"name": "logic_project", "arguments": {
            "command": "inspect_session", "params": params}})
        while not it.read_mixer_visible():
            if not it.lines.empty() or time.monotonic() - started > 90:
                raise RuntimeError("AX never observed the server reveal the Mixer")
            time.sleep(0.01)
        result = it.receive(request, 90).get("result", {})
        hidden, refused = it.record_reply("project.inspect_session", params, front, started, result)
        if (it.read_mixer_visible() or it.get(it.app(), "AXFocusedUIElement") != focus
                or it.read_tracks_selected() != [index] or it.read_tracks() != names or it.read_mutes() != mutes):
            raise RuntimeError("hidden Mixer, focus, selection or tracks not restored by inspect_session")
        if (refused or hidden.get("sources", {}).get("strips") != "ax_request_read"
                or expected not in [r["name"] for r in hidden["strips"]["rows"]]):
            raise RuntimeError("inspect_session did not read the independently observed hidden strip")
        passed.add("inspect-session-reveal")
    finally:
        if visible and not it.read_mixer_visible():
            it.ax.perform(it.pane("mixer"), "AXPress")
            if not it.settle("mixer_visible", bool):
                raise RuntimeError("original visible Mixer not restored")
    # Associations are available only on an already exposed Mixer (docs/API.md).
    with it.mixer_for_read():
        def selection():
            mixer, = it.project_mixers(it.window())
            strips = [e for e in it.ax.children(mixer) if it.get(e, "AXRole") == "AXLayoutItem"]
            selected, = it.get(mixer, "AXSelectedChildren") or []
            return (it.read_tracks_selected(), strips.index(selected), it.strip(selected)["name"],
                    it.read_mutes(), it.get(it.app(), "AXFocusedUIElement"))

        before = selection()
        if before[0] != [index] or before[2] != names[index] or before[4] is None:
            raise RuntimeError("no single selected AX track and strip with readable focus")
        report, refused = it.call("project.inspect_session", {"allow_ui_navigation": True})
        if refused or report.get("sources", {}).get("tracks") != "ax_request_read":
            raise RuntimeError(f"fresh inspect_session unavailable {report.get('error')}")
        row, = [r for r in report["tracks"]["rows"] if r["track_index"] == index]
        strip, = [r for r in report["strips"]["rows"] if r["strip_index"] == before[1]]
        link, = [a for a in report["associations"]["rows"] if a["track_index"] == index]
        if (report["sources"]["strips"] != "ax_request_read" or row["name"] != before[2]
                or strip["name"] != before[2] or not row.get("track_ref") or not strip.get("mixer_strip_ref")
                or link["track_ref"] != row["track_ref"] or link["mixer_strip_ref"] != strip["mixer_strip_ref"]
                or link["source"] != "held_exclusive_selection_focus"):
            raise RuntimeError(f"selected AX pair disagrees with {link}")
        passed.add("inspect-session-association")
        if selection() != before or it.read_tracks() != names:
            raise RuntimeError("AX focus, mutes, selection or inventory changed")
    if it.read_mixer_visible() != visible:
        raise RuntimeError("Mixer visibility changed")
    passed.add("inspect-session-restore")


if __name__ == "__main__":
    raise SystemExit(run(["fresh-tracks", "tracks.mute", "restore", "following-read",
                          "inspect-session-reveal", "inspect-session-association", "inspect-session-restore"], caller))
