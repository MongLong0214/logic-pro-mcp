#!/usr/bin/env python3
"""Run under LIVE.lock with Logic already running and no document open."""
import argparse
import json
import os
import queue
import shutil
import signal
import subprocess
import time
import traceback
from contextlib import contextmanager
from pathlib import Path

from recipe_runner import FIXTURE, Live, association_sources, selected_strip


def describe(error):
    frame = traceback.extract_tb(error.__traceback__)[-1]
    return f"{Path(frame.filename).name}:{frame.lineno} {type(error).__name__} {error}"


def observe(it, phase):
    """Read both selection surfaces as found. Never reveal a pane to diagnose a failed toggle."""
    def read(fn):
        try:
            return fn()
        except TimeoutError:
            raise
        except Exception as error:
            return "unread: " + describe(error)

    def element(e):
        return [it.get(e, attr) for attr in ("AXRole", "AXTitle", "AXDescription")] if e is not None else None

    def mixer():
        areas = []
        for area in it.project_mixers(it.window()):
            strips = [e for e in it.ax.children(area) if it.get(e, "AXRole") == "AXLayoutItem"]
            selected = it.get(area, "AXSelectedChildren")
            areas.append(dict(count=len(strips), selected=None if selected is None else [
                dict(index=strips.index(e) if e in strips else None, name=it.strip(e)["name"]) for e in selected],
                row_flags=[it.get(e, "AXSelected") for e in strips]))
        return areas

    state = dict(windows=read(lambda: [element(w) for w in it.get(it.app(), "AXWindows")]),
                 focused_window=read(lambda: element(it.get(it.app(), "AXFocusedWindow"))),
                 focus=read(lambda: element(it.get(it.app(), "AXFocusedUIElement"))),
                 tracks=read(it.read_tracks), selected=read(it.read_tracks_selected), mutes=read(it.read_mutes),
                 visible=read(it.read_mixer_visible), mixers=read(mixer))
    it.note(phase=phase, window=state)
    return state


class Results(set):
    def __init__(self):
        super().__init__()
        self.failures = {}

    @contextmanager
    def point(self, it, label):
        try:
            yield
        except TimeoutError:
            raise
        except Exception as error:
            state = observe(it, label + "-failed")
            self.failures[label] = f"{describe(error)} window={state}"
        else:
            self.add(label)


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
    except TimeoutError:
        raise
    except Exception as error:
        raise RuntimeError(f"{describe(error)} window={observe(it, 'setup-failed')}") from error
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
    passed = Results()
    reason = "not observed"

    def timeout(*_):
        raise TimeoutError("probe deadline")

    signal.signal(signal.SIGALRM, timeout)
    signal.signal(signal.SIGTERM, timeout)
    signal.alarm(500)
    try:
        out.mkdir(parents=True)
        with fixture(args.binary.resolve(strict=True), out) as it:
            try:
                measure(it, passed)
            except (Exception, KeyboardInterrupt) as error:
                reason = describe(error)
                if not isinstance(error, (TimeoutError, KeyboardInterrupt)):
                    reason += f" window={observe(it, 'unexpected-error')}"
        passed.add("cleanup")
    except (Exception, KeyboardInterrupt) as error:
        reason = describe(error)
    finally:
        signal.alarm(0)
    points = [*points, "cleanup"]
    for point in points:
        detail = passed.failures.get(point, reason)
        if detail == "not observed" and passed.failures:
            detail = f"blocked by {next(iter(passed.failures))}"
        detail = " ".join(detail.split())
        print(f"PASS {point}" if point in passed else f"FAIL {point} {detail}")
    print(f"RESULT {len(passed)}/{len(points)}")
    return int(set(points) != passed)


def toggle_cycle(it, passed):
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

    def write(label, initial, expected):
        state = observe(it, label + "-before")
        if state["tracks"] != names or state["selected"] != [index]:
            raise RuntimeError("track identity or selection changed before write")
        if state["mutes"] != sorted(initial):
            raise RuntimeError(f"cannot establish pre-write mutes {initial}")
        reply, refused = it.call("tracks.mute", {"index": index, "enabled": index in expected})
        observe(it, label + "-after")
        try:
            check(expected)
        except RuntimeError as error:
            raise RuntimeError(f"{error}; reply={reply}") from error
        if refused or reply.get("state") != "A":
            raise RuntimeError(f"unverified call {reply}")

    with passed.point(it, "tracks.mute"):
        write("tracks.mute", before, changed)
    with passed.point(it, "restore"):
        actual = set(it.read_mutes())
        if actual != changed:
            raise RuntimeError(f"no proven mutation to restore, AX mutes {actual}, baseline {before}")
        write("restore", changed, before)
    with passed.point(it, "following-read"):
        check(before)


def measure(it, passed):
    it.start()
    with passed.point(it, "fresh-tracks"):
        toggle_cycle(it, passed)


def reveal(it):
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
        revealed = False
        while request not in it.pending and time.monotonic() - started < 90:
            if it.read_mixer_visible():
                revealed = True
                break
            try:
                message = json.loads(it.lines.get_nowait())
            except queue.Empty:
                time.sleep(0.01)
                continue
            if "id" in message:
                it.pending[message["id"]] = message
        result = it.receive(request, 90 - (time.monotonic() - started)).get("result", {})
        hidden, refused = it.record_reply("project.inspect_session", params, front, started, result)
        if not revealed:
            raise RuntimeError("AX never observed the server reveal the Mixer, see records.jsonl")
        if (it.read_mixer_visible() or it.get(it.app(), "AXFocusedUIElement") != focus
                or it.read_tracks_selected() != [index] or it.read_tracks() != names or it.read_mutes() != mutes):
            raise RuntimeError("hidden Mixer, focus, selection or tracks not restored by inspect_session")
        if (refused or hidden.get("sources", {}).get("strips") != "ax_request_read"
                or expected not in [r["name"] for r in hidden["strips"]["rows"]]):
            raise RuntimeError("inspect_session did not read the independently observed hidden strip")

    finally:
        if visible and not it.read_mixer_visible():
            it.ax.perform(it.pane("mixer"), "AXPress")
            if not it.settle("mixer_visible", bool):
                raise RuntimeError("original visible Mixer not restored")


def associations(it, passed):
    index, = it.read_tracks_selected()
    names = it.read_tracks()
    visible = it.read_mixer_visible()
    # Associations are available only on an already exposed Mixer (docs/API.md).
    with it.mixer_for_read():
        window, headers = it.window(), it.headers()
        mixer, = it.project_mixers(window)
        held = list(it.named_strips(mixer))
        frames = [it.ax.frame(e) for _, e in held]
        retired = []
        strip_names = [name for name, _ in held]
        sources = association_sources()

        def strips():
            current = list(it.named_strips(mixer))
            if (it.window() != window or it.headers() != headers or it.read_tracks() != names
                    or list(it.project_mixers(window)) != [mixer] or [n for n, _ in current] != strip_names):
                raise RuntimeError("project, rail or Mixer changed during association check")
            return current

        def selection():
            items = strips()
            children = it.get(mixer, "AXSelectedChildren")
            slot = selected_strip(held, items, frames, [it.ax.frame(e) for _, e in items], children, retired)
            selected = items[slot][1]
            if held[slot] != items[slot]:
                retired.append((held[slot][1], slot))
                held[slot] = items[slot]
            track, = it.read_tracks_selected()
            focus = it.get(it.app(), "AXFocusedUIElement")
            name = it.strip(selected)["name"]
            if not name or name != names[track] or name != strip_names[slot] or focus is None:
                raise RuntimeError("no single selected AX track and strip with readable focus")
            return track, slot, name, it.read_mutes(), focus, focus == selected

        def choose(slot):
            items = strips()
            if items != held or it.ax.set(mixer, "AXSelectedChildren", [items[slot][1]]) != 0:
                raise RuntimeError(f"cannot select Mixer strip {slot}")
            for _ in range(15):
                time.sleep(.1)
                if (list(it.get(mixer, "AXSelectedChildren") or []) == [strips()[slot][1]]
                        and it.read_tracks_selected() == [names.index(strip_names[slot])]):
                    return selection()
            raise RuntimeError(f"AX selection did not settle on strip {slot}")

        restored = True

        def inspect(observed):
            nonlocal restored
            track, slot, name, _, _, focused = observed
            it.note(phase="association-before", track_index=track, strip_index=slot,
                    strip_name=name, strip_focused=focused)
            restored = False
            report, refused = it.call("project.inspect_session", {"allow_ui_navigation": True})
            after = selection()
            if after != observed:
                raise RuntimeError(f"inspect_session changed AX selection, mutes or focus: {observed} -> {after}")
            restored = True
            if refused or report.get("sources", {}).get("tracks") != "ax_request_read":
                raise RuntimeError(f"fresh inspect_session unavailable {report.get('error')}")
            row, = [r for r in report["tracks"]["rows"] if r["track_index"] == track]
            strip, = [r for r in report["strips"]["rows"] if r["strip_index"] == slot]
            link, = [a for a in report["associations"]["rows"] if a["track_index"] == track]
            if (report["sources"]["strips"] != "ax_request_read" or row["name"] != name
                    or strip["name"] != name or row.get("is_selected") is not True
                    or not row.get("track_ref") or not strip.get("mixer_strip_ref")
                    or link["track_ref"] != row["track_ref"] or link["mixer_strip_ref"] != strip["mixer_strip_ref"]
                    or link["source"] not in sources):
                raise RuntimeError(f"AX track {track}, strip {slot} ({name}), declared proofs {sorted(sources)}, got {link}")
            return link

        before = selection()
        if before[0] != index or names.count(before[2]) != 1 or strip_names.count(before[2]) != 1:
            raise RuntimeError("ambiguous original selection")
        with passed.point(it, "inspect-session-association"):
            first = inspect(before)
            peer = next(i for i, n in enumerate(strip_names)
                        if i != before[1] and n and names.count(n) == strip_names.count(n) == 1)
            try:
                other = choose(peer)
                if other[0] == index or other[1] != peer or other[3] != before[3]:
                    raise RuntimeError("AX counter-selection did not move to a distinct pair cleanly")
                second = inspect(other)
                if any(first[key] == second[key] for key in ("track_ref", "mixer_strip_ref")):
                    raise RuntimeError("different AX pairs returned the same reference")
            except Exception:
                observe(it, "counter-selection-failed")
                raise
            finally:
                choose(before[1])
        if selection() != before or not restored:
            raise RuntimeError("AX focus, mutes, selection or inventory changed")
    if it.read_mixer_visible() != visible:
        raise RuntimeError("Mixer visibility changed")


def caller(it, passed):
    measure(it, passed)
    with passed.point(it, "inspect-session-reveal"):
        reveal(it)
    with passed.point(it, "inspect-session-restore"):
        associations(it, passed)


if __name__ == "__main__":
    raise SystemExit(run(["fresh-tracks", "tracks.mute", "restore", "following-read",
                          "inspect-session-reveal", "inspect-session-association", "inspect-session-restore"], caller))
