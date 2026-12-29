#!/usr/bin/env python3
"""Run once per Desktop locale under LIVE.lock with no documents open."""
import argparse
import hashlib
import json
import re
import shutil
import signal
import subprocess
import time
import traceback
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
from urllib.parse import unquote, urlsplit

from recipe_runner import FIXTURE, Live, wait_for


def require(ok, detail):
    if not ok:
        raise RuntimeError(str(detail))


def document_path(it, window):
    url = urlsplit(it.get(window, "AXDocument") or "")
    if url.scheme == "file" and url.netloc in ("", "localhost"):
        return Path(unquote(url.path)).resolve()
    return None


def owned(it, window):
    return document_path(it, window) == it.copy


def read(it, window, digit=None):
    require(owned(it, window), "Tempo List document changed")
    nodes = [e for e, _ in it.ax.walk(window, 12)]
    table, = [e for e in nodes if it.get(e, "AXRole") == "AXTable"]
    count, = [it.get(e, "AXValue") for e in nodes if it.get(e, "AXRole") == "AXStaticText"
              and it.L.matches(it.get(e, "AXDescription"), "tempoListNumberOfItemsLabel")]
    rows = it.get(table, "AXRows")
    match = re.match(r"\s*(\d+)", str(count))
    require(rows and match and len(rows) == int(match[1]), f"count {count}, rows {rows}")
    events = []
    for row in rows:
        values = []
        for cell in it.ax.children(row):
            require(it.get(cell, "AXRole") == "AXCell", "unexpected row")
            group, = it.ax.children(cell)
            value = it.get(group, "AXDescription")
            require(value, "empty cell")
            if len(values) == 1:
                tempo_group = group
            values.append(str(value))
        position, tempo, smpte = values
        events.append(dict(position=position, tempo=float(tempo), smpte=smpte))
    if digit is not None:
        sliders = it.ax.children(tempo_group)
        require(len(sliders) == 7 and all(it.get(e, "AXRole") == "AXSlider"
                and it.get(e, "AXDescription") == f"Segment {i}" for i, e in enumerate(sliders)),
                "unmeasured digit control")
        return events, sliders[digit]
    return events


def preserves(rows, baseline, index):
    return len(rows) == len(baseline) and all(
        row["position"] == old["position"] and (i == index or row["tempo"] == old["tempo"])
        and (i > index or row["smpte"] == old["smpte"])
        for i, (row, old) in enumerate(zip(rows, baseline)))


def samples_preserved(samples, baseline, index, refusal):
    observed = (rows for _, rows in samples if isinstance(rows, list))
    if refusal:
        return all(rows == baseline for rows in observed)
    return all(preserves(rows, baseline, index) for rows in observed)


def window_evidence(it):
    attrs = ("AXTitle", "AXDocument", "AXRole", "AXSubrole", "AXMain", "AXFocused", "AXModal")
    return [dict({key: it.get(w, key) for key in attrs}, sheets=len(it.get(w, "AXSheets") or []))
            for w in it.get(it.app(), "AXWindows") or []]


def discovery_evidence(it, tempo):
    # Keep raw labels, including whitespace. The server prunes tables/outlines
    # and checks both title and description without trimming either.
    def visit(node, path, inside, selected):
        role = it.get(node, "AXRole")
        path = path + [role]
        if role in ("AXTable", "AXOutline", "AXStaticText"):
            item = dict(path=path, outsideContentTables=not inside,
                        title=it.get(node, "AXTitle"), description=it.get(node, "AXDescription"))
            if role == "AXTable":
                header = it.get(node, "AXHeader")
                item["columns"] = [it.get(c, "AXTitle") or it.get(c, "AXDescription")
                                   for c in it.ax.children(header)] if header else None
            if role == "AXStaticText" and selected:
                item["value"] = it.get(node, "AXValue")
            yield item
        inside = inside or role in ("AXTable", "AXOutline")
        if len(path) < 12 and (selected or not inside):
            for child in it.ax.children(node):
                yield from visit(child, path, inside, selected)

    for index, w in enumerate(it.get(it.app(), "AXWindows") or []):
        nodes = [item for child in it.ax.children(w) for item in visit(child, [], False, w == tempo)]
        it.note(window=index, title=it.get(w, "AXTitle"), discovery=nodes)
        columns = [item["columns"] for item in nodes if "columns" in item]
        print(f"AX window[{index}] columns", json.dumps(columns, ensure_ascii=False), flush=True)


def resource_edit(it, window, expected, seen):
    params = {"uri": "logic://tempo/map"}
    discovery_evidence(it, window)
    before = read(it, window)
    it.note(method="resources/read", params=params, windows=window_evidence(it), rows=before)
    response = it.send("resources/read", params)
    # Live.send bypasses Live.call's recorder. Flush even malformed replies before decoding.
    it.note(method="resources/read", response=response)
    after = read(it, window)
    it.note(method="resources/read", windows=window_evidence(it), rows=after)
    print("AX Tempo List", json.dumps(after, ensure_ascii=False), flush=True)
    require(expected == before == after, f"expected {expected}, AX before={before}, after={after}")
    if "error" in response:
        raise RuntimeError(f"map RPC failed {response['error']}")
    body = json.loads(response["result"]["contents"][0]["text"])
    token = body.get("generation") if isinstance(body, dict) else None
    if not isinstance(token, str) or not token:
        raise RuntimeError(f"map missing generation, AX rows={after}, response={body}")
    require(token not in seen, "generation did not rotate")
    seen.add(token)
    path = body.get("project_file_path")
    document = document_path(it, window)
    require(document == it.copy and path == str(document),
            f"resource project_file_path={path!r}, AX document={document}")
    data = body.get("data")
    require(body.get("source") == "ax_live" and body.get("readable") is True
            and body.get("complete") is False and body.get("coverage") == "partial"
            and body.get("reason") == "tempo_list_count_agreement_only",
            f"incorrect Tempo List coverage {body}")
    # read() independently requires AXRows to agree with Logic's Number of Items.
    require(isinstance(data, dict) and type(data.get("reportedEventCount")) is int
            and data["reportedEventCount"] == len(after) and data.get("events") == after,
            f"resource map={data}, AX count={len(after)}, rows={after}")
    return dict(path=path, generation=token, events=data["events"], confirmed=True)


def diagnostic(exc):
    frames = traceback.extract_tb(exc.__traceback__)
    frame = next((f for f in reversed(frames) if f.filename == __file__), frames[-1])
    traceback.print_exception(type(exc), exc, exc.__traceback__)
    return f"{frame.filename}:{frame.lineno} {exc!r}"


MODES = {"keep": "keepProjectTempo", "adapt": "adaptProjectTempo", "automatic": "automaticProjectTempo"}


def read_mode(it):
    """Open our own page. Never use the server's reported setting as evidence."""
    def pages():
        return [w for w in it.get(it.app(), "AXWindows") or []
                if it.L.matches((it.get(w, "AXTitle") or "").split(" - ")[-1], "projectSettingsMenuItem")]

    require(owned(it, it.window()) and not pages(), "lost copy or settings left open")
    it.press_menu(["fileMenuBar", "projectSettingsMenuItem", "smartTempoSettingsMenuItem"])
    page, = wait_for(pages, bool, 4)
    require((it.get(page, "AXTitle") or "").rsplit(" - ", 1)[0] in (it.copy.name, it.copy.stem),
            "settings page for a different project")
    try:
        def choices():
            return [(mode, it.get(e, "AXValue")) for e, _ in it.ax.walk(page, 12)
                    if it.get(e, "AXRole") == "AXPopUpButton"
                    for mode, key in MODES.items() if it.L.matches(it.get(e, "AXValue"), key)]
        (mode, raw), = wait_for(choices, bool, 3)
        it.note(mode=mode, popup_value=raw, page=it.get(page, "AXTitle"))
        return mode
    finally:
        it.ax.perform(it.get(page, "AXCloseButton"), "AXPress")
        require(not wait_for(pages, lambda ws: not ws, 3), "settings did not close")


def run(it, passed, failures):
    def check(name, ok, detail):
        require(ok, f"{name} {detail}")
        passed.add(name)

    windows = lambda: list(it.get(it.app(), "AXWindows") or [])
    for w in windows():
        if owned(it, w) and it.L.matches((it.get(w, "AXTitle") or "").split(" - ")[-1], "markerListWindowTitle"):
            close = it.get(w, "AXCloseButton")
            require(close is not None, "Marker List cannot close")
            it.ax.perform(close, "AXPress")
    time.sleep(.5)
    old = windows()
    it.press_menu(["editMenuBar", "tempoMenuItem", "showTempoListMenuItem"])
    time.sleep(1)
    window, = [w for w in windows() if w not in old and owned(it, w)]

    def stable():
        first = read(it, window)
        time.sleep(.15)
        second = read(it, window)
        require(first == second and not it.overlays(), f"unstable or blocked {first} {second}")
        return second

    seen = set()

    def trial(name, params, expected, refusal=False, derived=False, unchanged=False):
        baseline = stable()
        if unchanged:
            require(baseline == expected, f"changed before no-op {baseline}")
        index, = [i for i, row in enumerate(baseline) if row["position"] == params["position"]]
        require(owned(it, it.window()) and owned(it, window), "project changed")
        start = time.monotonic()
        samples = []
        with ThreadPoolExecutor(max_workers=1) as pool:
            call = pool.submit(it.call, "project.set_tempo_event", params)
            while not call.done():
                try:
                    sample = read(it, window)
                except (RuntimeError, ValueError, TypeError) as exc:
                    sample = str(exc)
                samples.append([round((time.monotonic() - start) * 1000, 2), sample])
                time.sleep(.02)
            reply, refused = call.result()
        actual = stable()
        clean = samples_preserved(samples, baseline, index, refusal or unchanged)
        if refusal:
            contract = refused and reply.get("write_attempted") is False
        elif unchanged:
            clean = clean and all(rows == baseline for _, rows in samples)
            contract = (not refused and reply.get("state") == "A" and reply.get("success") is True
                        and reply.get("verified") is True
                        and reply.get("unchanged") is True and reply.get("write_attempted") is False
                        and type(reply.get("attempts")) is int and reply["attempts"] == 0
                        and reply.get("requested") == reply.get("observed") == baseline[index]["tempo"])
        else:
            contract = not refused and reply.get("state") == "A" and 0 < reply.get("attempts", 0) <= 64
        if derived and len(actual) == len(expected):
            expected = [dict(row, smpte=actual[i]["smpte"]) if i > index else row for i, row in enumerate(expected)]
        if name == "precision":
            contract = contract and reply.get("reachable_neighbors") == [bpm, bpm+.001]
        evidence = dict(samples_ms=samples, path=str(it.copy), generation=params["generation"], position=baseline[index]["position"],
                        initial=baseline[index]["tempo"], before=baseline, after=actual, expected=expected,
                        observed=actual[index]["tempo"] if index < len(actual) else None)
        (it.out / (name + ".json")).write_text(json.dumps(evidence))
        if not refusal and not unchanged:
            contract = contract and reply.get("inverse") == dict(params, events=actual, bpm=baseline[index]["tempo"])
        check(name, clean and actual == expected and contract, (actual, reply, "samples clean", clean))
        return reply

    def check_changed_map(point, goal):
        edit = resource_edit(it, window, goal, seen)
        row = edit["events"][-1]
        trial(point, dict(edit, position=row["position"], bpm=row["tempo"]), goal, unchanged=True)

    # Measure from AX dispatch itself. RPC duration includes project discovery and modal scans.
    def timing(name, before, after, map_point, baseline_verified, digit):
        log = []
        forward, reverse = ("AXDecrement", "AXIncrement") if digit == 3 else ("AXIncrement", "AXDecrement")
        for action, initial, goal in [(forward, before, after), (reverse, after, before)]:
            require(stable() == initial and owned(it, it.window()), "changed before timing")
            rows, control = read(it, window, digit=digit)
            require(rows == initial, rows)
            start = time.monotonic()
            status = it.ax.perform(control, action)
            pairs = 0
            while time.monotonic() - start < .5:
                try:
                    left, right = read(it, window), read(it, window)
                except (RuntimeError, ValueError, TypeError) as exc:
                    left, right = str(exc), None
                log.append([action, status, round((time.monotonic()-start)*1000, 2), left, right])
                pairs = pairs + 1 if left == right == goal else 0
                if pairs == 2:
                    break
                time.sleep(.02)
            (it.out / (name + ".json")).write_text(json.dumps(log))
            require(status == 0 and pairs == 2 and stable() == goal, (action, log[-2:]))
            # All inverses have already run. A resource refresh here cannot invalidate them.
            if action == forward and baseline_verified:
                attempt([map_point], lambda: check_changed_map(map_point, goal), baseline=goal)
        check(name, stable() == before, log[-2:])

    def attempt(names, action, baseline=None):
        try:
            return action()
        except TimeoutError:
            raise
        except Exception as exc:
            detail = diagnostic(exc)
            for name in names:
                if name not in passed:
                    failures.setdefault(name, detail)
            windows_now = window_evidence(it)
            print("AX windows", json.dumps(windows_now, ensure_ascii=False, default=str))
            it.note(points=names, failure=detail, windows=windows_now)
            # Only a clean, independently restored fixture can serve the next point.
            require(owned(it, it.window()) and stable() == (before if baseline is None else baseline),
                    "fixture baseline lost")
            return None

    def round_trip(name, params, expected, derived=False):
        reply = trial(name, params, expected, derived=derived)
        # trial checks the inverse against the independently read map, including derived SMPTE.
        trial(name+"-inverse", reply["inverse"], before)

    def mode_trial(target):
        baseline = stable()
        original = read_mode(it)
        reading, refused = it.call("project.tempo_mode", {})
        require(not refused and reading.get("mode") == original and reading.get("settings_closed")
                and reading.get("write_attempted") is False, reading)
        initial = original
        try:
            # Exercise a real transition even for the fixture's original mode.
            if target == original:
                initial = next(mode for mode in MODES if mode != target)
                setup, failed = it.call("project.tempo_mode", dict(mode=initial, confirmed=True))
                require(not failed and read_mode(it) == initial and stable() == baseline, setup)
            reply, denied = it.call("project.tempo_mode", dict(mode=target, confirmed=True))
            actual = read_mode(it)
            require(not denied and reply.get("state") == "A" and reply.get("mode") == target == actual
                    and reply.get("write_attempted") is True and reply.get("inverse") == dict(mode=initial, confirmed=True)
                    and stable() == baseline, (reply, actual, baseline, read(it, window)))
            back, failed = it.call("project.tempo_mode", reply["inverse"])
            restored = read_mode(it)
            it.note(point="mode-"+target, initial=initial, observed=actual, restored=restored,
                    before=baseline, after=read(it, window))
            require(not failed and back.get("state") == "A" and restored == initial and stable() == baseline,
                    (back, initial, restored, read(it, window)))
        finally:
            if owned(it, it.window()) and read_mode(it) != original:
                reset, failed = it.call("project.tempo_mode", dict(mode=original, confirmed=True))
                require(not failed and read_mode(it) == original, reset)
        check("mode-"+target, stable() == baseline, (baseline, read(it, window)))

    for target in MODES:
        attempt(["mode-"+target], lambda: mode_trial(target), baseline=stable())

    for size, kind in [(1, "single"), (2, "multiple")]:
        if size == 2:
            it.call("transport.goto_position", {"bar": 5})
            require(owned(it, window) and not it.overlays(), "cannot prepare second event")
            create, = [e for e, _ in it.ax.walk(window, 10) if it.get(e, "AXRole") == "AXButton"
                       and (it.get(e, "AXDescription") or "").casefold() in
                       ("create new tempo event", "새로운 템포 이벤트 생성")]
            it.ax.perform(create, "AXPress")
            time.sleep(1)
        before = stable()
        require([e["position"].split() for e in before] == [[str(b), "1", "1", "1"] for b in (1, 5)[:size]], before)
        target = before[-1]
        bpm = int(target["tempo"])
        require(bpm == target["tempo"] and 100 <= bpm <= 969, target)
        pair = [kind, kind+"-inverse"]
        dependent = (["wrong-project", "precision", "stale-generation"] if size == 1
                     else ["stale-peer", "first", "first-inverse"]) + pair
        map_point = kind + "-map"
        fractional = kind + "-fractional-map"
        resource = attempt([map_point, fractional] + dependent, lambda: resource_edit(it, window, before, seen))
        if resource:
            params = dict(resource, position=target["position"], bpm=bpm+20.1)
            if size == 1:
                wrong = dict(params, path=str(it.out / "Other.logicx"))
                attempt(["wrong-project"], lambda: trial("wrong-project", wrong, before, True))
                attempt(["precision"], lambda: trial("precision", dict(params, bpm=bpm+.0001), before, True))
                renewed = attempt(["stale-generation"], lambda: resource_edit(it, window, before, seen))
                if renewed:
                    attempt(["stale-generation"], lambda: trial("stale-generation", params, before, True))
                    params = dict(params, **renewed)
            else:
                stale = [dict(before[0], tempo=before[0]["tempo"]+1), target]
                attempt(["stale-peer"], lambda: trial("stale-peer", dict(params, events=stale), before, True))
            after = before[:-1] + [dict(target, tempo=bpm+20.1)]
            attempt(pair, lambda: round_trip(kind, params, after))
            if size == 2:
                first = dict(params, position=before[0]["position"], bpm=before[0]["tempo"]+20.1)
                changed = [dict(before[0], tempo=first["bpm"]), before[1]]
                attempt(["first", "first-inverse"], lambda: round_trip("first", first, changed, derived=True))
        lower = before[:-1] + [dict(target, tempo=bpm-1)]
        attempt([kind+"-settle", map_point],
                lambda: timing(kind+"-settle", before, lower, map_point, bool(resource), 3))
        # LB-132: the third slider from the right moves one tenth.
        higher = before[:-1] + [dict(target, tempo=bpm+.1)]
        attempt([kind+"-fractional-settle", fractional],
                lambda: timing(kind+"-fractional-settle", before, higher, fractional, bool(resource), -3))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--binary", required=True, type=Path)
    parser.add_argument("--out", required=True, type=Path)
    args = parser.parse_args()
    out = args.out.resolve()
    out.mkdir(parents=True)
    it = Live(str(args.binary.resolve(strict=True)), out, False)
    it.copy = out / "Tempo304.logicx"
    it.pinned_document = str(it.copy)
    points = ["wrong-project", "precision", "stale-generation", "single", "single-inverse", "stale-peer",
              "multiple", "multiple-inverse", "first", "first-inverse", "single-map", "multiple-map",
              "single-settle", "multiple-settle", "single-fractional-map", "multiple-fractional-map",
              "single-fractional-settle", "multiple-fractional-settle", "mode-keep", "mode-adapt", "mode-automatic", "cleanup"]
    passed, errors, failures = set(), [], {}

    def stop(*_):
        raise TimeoutError("probe time limit")

    signal.signal(signal.SIGALRM, stop)
    signal.alarm(490)
    try:
        require(not it.read_logic_running() or it.osa("get count of documents") == "0", "open documents")
        shutil.copytree(FIXTURE, it.copy)
        subprocess.run(["open", "-b", it.L.LOGIC_BUNDLE, str(it.copy)], check=True, timeout=30)
        it.bring(it.L.LOGIC_BUNDLE)
        it.ready()
        require(it.read_document_count() == 1 and owned(it, it.window()), "fixture ownership")
        (out / "run.json").write_text(json.dumps(dict(locale=it.locale(), binary=str(args.binary),
            sha256=hashlib.sha256(args.binary.read_bytes()).hexdigest(), fixture=str(FIXTURE))))
        it.start()
        run(it, passed, failures)
    except Exception as exc:
        errors.append(diagnostic(exc))
        if it.server and not isinstance(exc, TimeoutError):
            try:
                windows = window_evidence(it)
                print("AX windows", json.dumps(windows, ensure_ascii=False, default=str))
                it.note(failure=errors[-1], windows=windows)
            except Exception as observation:
                errors.append(diagnostic(observation))
    finally:
        signal.alarm(90)
        try:
            if it.server:
                it.server.terminate()
                it.server.wait(10)
            it.record.close()
            if it.copy.exists():
                if it.read_logic_running():
                    require(it.osa("get path of every document").rstrip("/") == str(it.copy), "lost ownership")
                    it.osa(f'close (every document whose path is {json.dumps(str(it.copy))}) saving no')
                    time.sleep(2)
                    require(it.osa("get count of documents") == "0", "copy still open")
                shutil.rmtree(it.copy)
            passed.add("cleanup")
        except Exception as exc:
            errors.append(diagnostic(exc))
        signal.alarm(0)
    for name in points:
        detail = failures.get(name, " ".join(errors))
        print("PASS " + name if name in passed else f"FAIL {name} {detail[:400]}")
    print(f"RESULT {len(passed)}/{len(points)}")
    return int(len(passed) != len(points))


if __name__ == "__main__":
    raise SystemExit(main())
