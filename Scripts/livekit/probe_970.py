#!/usr/bin/env python3
"""Run under LIVE.lock with Logic 13 running without documents.
Build flat and stacked colour controls from the recipe fixture. Compare
target AX attributes and parameterized text before and after reopening.
"""
import json
import argparse
from contextlib import contextmanager
from pathlib import Path
import re
import shutil
import traceback
import signal
import subprocess
import time

from recipe_runner import FIXTURE, Live


def require(ok, reason):
    if not ok:
        raise RuntimeError(reason)


def data(bundle):
    path, = (bundle / "Alternatives").glob("*/ProjectData")
    return path.read_bytes()


def saved_rows(blob):
    def word(b, offset, size=4):
        return int.from_bytes(b[offset:offset+size], "little")

    require(blob[:4] == b"#G\xc0\xab" and word(blob, 4, 2) == 2514 and
            word(blob, 16) == len(blob)-24, "expected Logic 13 format 2514")
    pos = 24
    objects, channels, rails = {}, {}, [[]]
    while pos < len(blob):
        tag = blob[pos:pos+4]
        version = word(blob, pos+4, 2)
        end = pos+36+word(blob, pos+28)
        require(end <= len(blob), "truncated record")
        p = blob[pos+36:end]
        if tag == b"karT":
            if p:
                require(len(p) >= 40, "short track")
                rails[-1].append((word(p, 8), p[14], p[24:40].hex()))
            elif rails[-1]:
                rails.append([])
        if tag == b"OCuA" and version == 7 and word(blob, pos+18, 2) == 65535 and len(p) > 200:
            owner = word(blob, pos+14, 2)
            if len(p) > len(channels.get(owner, b"")):
                channels[owner] = p
        if tag == b"ivnE" and version == 12 and len(p) > 176 and word(p, 0, 2) in (1312, 1760, 1800):
            size = word(p, 158, 2)
            if size:
                key = word(p, 16)
                require(key not in objects and size <= len(p)-160, "ambiguous object")
                objects[key] = (p[-16:], p[160:160+size].decode(), p[155])
        pos = end
    strips = {}
    for p in channels.values():
        uid = p[-48:-32]
        if p[24:26] == b"\x01\x01" and any(uid):
            require(uid not in strips, "shared strip UUID")
            strips[uid] = p[60:92].split(b"\0")[0].decode().strip()
    rails = [rail for rail in rails if len(rail) > 1]
    sets = [set(key for key, _, _ in rail) for rail in rails]
    candidates = [r for r, ids in zip(rails, sets) if any(ids < other for other in sets)]
    rail, = candidates or rails
    result = []
    for key, depth, row_uuid in rail[:-1]:
        uid, name, color = objects[key]
        result.append(dict(name=name, color=color, channel=strips[uid], depth=depth, uuid=uid.hex(), row_uuid=row_uuid))
    return result


def edit(it, source, label, edits):
    dest = it.work / (label + ".logicx")
    require(not dest.exists() and it.read_document_count() == 0, "expected closed copies")
    reply, refused = it.call("project.offline_edit", dict(source=str(source), destination=str(dest),
                                                         confirmed=True, edits=edits))
    require(not refused and reply.get("state") == "A" and it.read_document_count() == 0,
            f"{label} failed {reply.get('error')} {reply.get('hint')}")
    return dest


def checkpoint(it, phase, window=False):
    row = dict(phase=phase, time=time.time(), project=str(it.copy))
    print("PHASE", phase, it.copy, flush=True)
    it.note(**row)
    if not window:
        return
    # The pinned project lookup itself can fail. Read Logic's windows directly.
    def observe(read):
        try:
            return read()
        except TimeoutError:
            raise
        except Exception as exc:
            return repr(exc)

    def describe(w):
        info = {k: it.get(w, k) for k in ("AXTitle", "AXDocument", "AXRole", "AXSubrole", "AXMain", "AXModal")}
        if info["AXModal"] or info["AXRole"] == "AXSheet" or info["AXSubrole"] in ("AXDialog", "AXSystemDialog"):
            info["text"] = [it.get(child, "AXValue") for child, _ in it.ax.walk(w, 5)
                            if it.get(child, "AXRole") == "AXStaticText"]
        return info

    def windows():
        items = it.get(it.app(), "AXWindows")
        if items is None:
            return "AXWindows unavailable"
        return [dict(describe(w), sheets=[describe(x) for x in it.get(w, "AXSheets") or []])
                for w in items]

    view = dict(front=observe(it.front), windows=observe(windows),
                tracks=observe(it.read_tracks), selected=observe(it.read_tracks_selected))
    it.note(**row, view=view)
    print("WINDOW", phase, json.dumps(view, ensure_ascii=False, default=str), flush=True)


def diagnostic(exc):
    if not getattr(exc, "_probe_reported", False):
        traceback.print_exception(type(exc), exc, exc.__traceback__)
        exc._probe_reported = True
    frames = traceback.extract_tb(exc.__traceback__)
    frame = frames[-2] if len(frames) > 1 and frames[-1].name == "require" else frames[-1]
    return f"{frame.filename}:{frame.lineno} {exc!r}"


@contextmanager
def project(it, fixture, label):
    require(it.read_document_count() == 0, "close other documents first")
    it.copy = it.work / ("View-" + label + ".logicx")
    it.pinned_document = str(it.copy)
    it.held = None
    shutil.copytree(fixture, it.copy)
    try:
        checkpoint(it, "opening")
        subprocess.run(["open", "-b", it.L.LOGIC_BUNDLE, str(it.copy)], check=True, timeout=25)
        it.bring(it.L.LOGIC_BUNDLE)
        it.ready()
        if it.get(it.app(), "AXMainWindow") != it.window():
            it.ax.perform(it.window(), "AXRaise")
            time.sleep(.5)
        stopped(it)
        with it.mixer_for_read():
            try:
                checkpoint(it, "measuring", window=True)
                yield
            except Exception as exc:
                diagnostic(exc)
                checkpoint(it, "measurement failed", window=True)
                raise
            checkpoint(it, "restoring mixer", window=True)
        checkpoint(it, "mixer restored")
    except Exception as exc:
        if not getattr(exc, "_probe_reported", False):
            diagnostic(exc)
            checkpoint(it, "project failed", window=True)
        raise
    finally:
        checkpoint(it, "checking document before close", window=True)
        if it.read_document_count():
            it.window()
            require(it.read_document_count() == 1 and
                    Path(it.osa("get path of front document")).resolve() == it.copy,
                    "cannot close foreign document")
            checkpoint(it, "closing owned copy")
            try:
                it.close_own()
            except Exception as exc:
                diagnostic(exc)
                checkpoint(it, "close failed", window=True)
                raise
        checkpoint(it, "closed")
        shutil.rmtree(it.copy)


def stopped(it):
    require(it.front() == it.L.LOGIC_BUNDLE and it.get(it.app(), "AXMainWindow") == it.window()
            and it.get(it.pane("play"), "AXValue") == 0
            and it.get(it.pane("record"), "AXValue") == 0, "wrong window or transport")


def run(points, measure, description=__doc__):
    parser = argparse.ArgumentParser(description=description)
    parser.add_argument("--binary", required=True)
    parser.add_argument("--out", required=True, type=Path)
    args = parser.parse_args()
    results = {}
    error = "unmeasured"
    it = None

    interrupted = 0

    def timeout(signum, frame):
        nonlocal interrupted
        interrupted = signum
        print("INTERRUPTED", signal.Signals(signum).name, frame.f_code.co_filename,
              frame.f_lineno, frame.f_code.co_name, flush=True)
        traceback.print_stack(frame)
        raise TimeoutError(signal.Signals(signum).name)

    signal.signal(signal.SIGTERM, timeout)
    signal.signal(signal.SIGINT, timeout)
    signal.signal(signal.SIGALRM, timeout)
    signal.alarm(440)
    try:
        args.out.mkdir(parents=True, exist_ok=True)
        require(not any(args.out.iterdir()), "use a fresh output directory")
        it = Live(args.binary, args.out, False)
        it.work = args.out.resolve() / "copies"
        it.work.mkdir()
        it.start()
        require(it.read_document_count() == 0, "close other documents first")
        it.seed = it.work / "Seed.logicx"
        shutil.copytree(FIXTURE, it.seed)
        measure(it, results)
    except Exception as exc:
        error = diagnostic(exc)
        if all(p in results for p in points):
            results[points[-1]] = error
    finally:
        signal.alarm(0)
        if it:
            if it.server:
                it.server.stdin.close()
                try:
                    it.server.wait(10)
                except subprocess.TimeoutExpired:
                    it.server.kill()
                    it.server.wait()
            it.record.close()
            try:
                if it.read_document_count() == 1:
                    path = Path(it.osa("get path of front document")).resolve()
                    require(path.parent == it.work and path.suffix == ".logicx", "foreign document")
                    it.close_own()
                require(it.read_document_count() == 0, "open document, kept copies")
                shutil.rmtree(it.work)
            except Exception as exc:
                results[points[-1]] = f"cleanup: {diagnostic(exc)}"
    for point in points:
        result = results.get(point, error)
        print("PASS " + point if result is True else f"FAIL {point} {result!r}")
    passed = sum(results.get(p) is True for p in points)
    print(f"RESULT {passed}/{len(points)}")
    return 128 + interrupted if interrupted else int(passed != len(points))


def selection_capability(it, mixer):
    import objc
    from Foundation import NSBundle
    api = {}
    objc.loadBundleFunctions(NSBundle.bundleWithPath_(it.L.HISERVICES), api,
                             [("AXUIElementIsAttributeSettable", b"i@@o^Z")])
    status, writable = api["AXUIElementIsAttributeSettable"](mixer, "AXSelectedChildren", None)
    return dict(status=status, writable=bool(writable) if status == 0 else None)


def colours(it, row, api, strip=False):
    from Quartz import CGColorGetComponents, CGColorGetColorSpace, CGColorSpaceCopyName
    fields = [c for c in it.ax.children(row) if it.get(c, "AXRole") == "AXTextField"
              and (not strip or it.L.matches(it.get(c, "AXDescription"), "mixerStripNameField"))]
    if len(fields) != 1:
        return dict(status="ambiguous text field", values={})
    field, = fields
    error, names = api["AXUIElementCopyParameterizedAttributeNames"](field, None)
    parameters = dict(status=error, names=list(names or []))
    span = api["AXValueCreate"](4, (0, 1))  # kAXValueCFRangeType
    status, text = api["AXUIElementCopyParameterizedAttributeValue"](
        field, "AXAttributedStringForRange", span, None)
    values = {}
    if status == 0 and text and text.length():
        text_attributes, _ = text.attributesAtIndex_effectiveRange_(0, None)
        for key, value in text_attributes.items():
            if str(key) in ("AXForegroundColor", "AXBackgroundColor"):
                space = CGColorSpaceCopyName(CGColorGetColorSpace(value))
                if space:
                    values[str(key)] = [str(space), list(CGColorGetComponents(value))]
    return dict(status=status, values=values, parameters=parameters, attributes=attributes(it, field, api))


def attributes(it, element, api, child=False):
    status, names = api["AXUIElementCopyAttributeNames"](element, None)
    if child and (status != 0 or not names):
        return {"attribute_names": dict(status=status, value=None)}
    require(status == 0 and names, f"attribute names unreadable {status}")
    values = {}
    for name in names:
        status, value = it.ax.f["AXUIElementCopyAttributeValue"](element, name, None)
        values[str(name)] = dict(status=status, value=str(value) if value is not None else None)
    return values


def comparable(entry):
    if entry is None:
        return None
    # Keep raw values in records.jsonl. Only discard AX wrapper addresses.
    value = re.sub(r"(<AX(?:UIElement|Value) )0x[0-9a-fA-F]+>", r"\1>", entry["value"] or "")
    return entry["status"], value if entry["value"] is not None else None


def differences(shape, selected, surface, before, after):
    changed = sorted(k for k in before.keys() | after.keys()
                     if comparable(before.get(k)) != comparable(after.get(k)))
    for key in changed:
        print("AX_DIFF", shape, selected, surface, key,
              json.dumps([before.get(key), after.get(key)], ensure_ascii=False), flush=True)
    if not changed:
        print("AX_DIFF", shape, selected, surface, "none", flush=True)


def controls(it, shape, base, api, results):
    baseline = saved_rows(data(base))
    target_row, = [r for r in baseline if r["name"] == "Target"]
    alt = edit(it, base, shape + "-alternate",
               [dict(field="track_color", channel=target_row["channel"], value=73)])
    alternate = saved_rows(data(alt))
    pair = ["Target", "Control"]
    names = [r["name"] for r in baseline]
    require(all(names.count(n) == 1 for n in pair), "ambiguous controls")
    target, control = [names.index(n) for n in pair]
    expected = [r.copy() for r in baseline]
    require(len(alternate) == len(baseline) and baseline[target]["color"] == baseline[control]["color"] == 81
            and alternate[target]["color"] == 73, "expected two controlled colours")
    expected[target]["color"] = alternate[target]["color"]
    require(expected == alternate and len({r["uuid"] for r in baseline}) == len(baseline),
            "track identity, order or control changed")
    if shape == "stacked":
        header_index = max(i for i in range(min(target, control)) if baseline[i]["depth"] == 0)
        require(all(r["depth"] == 1 for r in baseline[header_index+1:max(target, control)+1]),
                "controls must be direct siblings in one stack")
    else:
        require(baseline[target]["depth"] == baseline[control]["depth"] == 0, "nested flat controls")
    it.note(shape=shape, baseline=baseline, alternate=alternate)
    census = {}
    results["saved-controls"] = True
    samples = []

    def named_strip(mixer, name):
        match, = [s for s in it.ax.children(mixer) if it.get(s, "AXRole") == "AXLayoutItem"
                  and any(it.get(c, "AXRole") == "AXTextField"
                          and it.L.matches(it.get(c, "AXDescription"), "mixerStripNameField")
                          and it.get(c, "AXValue") == name for c in it.ax.children(s))]
        return match

    for label, source in [("baseline", base), ("different", alt), ("reopened", base)]:
        with project(it, source, label):
            require(saved_rows(data(it.copy)) == (alternate if label == "different" else baseline), "copy mismatch")
            for name in pair:
                checkpoint(it, f"{shape} {label} selecting {name}")
                stopped(it)
                mixer, = it.project_mixers(it.window())
                visible = it.read_tracks()
                if shape == "stacked" and "Target" not in visible:
                    header = names[header_index]
                    require(visible.count(header) == 1 and baseline[header_index]["depth"] == 0, "unknown stack")
                    switch, = [c for c in it.ax.children(named_strip(mixer, header))
                               if it.get(c, "AXRole") == "AXButton"
                               and it.L.matches(it.get(c, "AXDescription"), "mixerTrackStackSwitch")]
                    it.ax.perform(switch, "AXPress")
                    visible = it.settle("tracks", lambda x: all(n in x for n in pair))
                    mixer, = it.project_mixers(it.window())
                strip = named_strip(mixer, name)
                require(len(set(names)) == len(names) and visible == [n for n in names if n in visible]
                        and all(n in visible for n in pair), "ambiguous or missing visible controls")
                capability = selection_capability(it, mixer)
                require(it.read_tracks() == visible, "changed rail")
                status = it.ax.set(mixer, "AXSelectedChildren", [strip])
                print("MIXER_SELECT", name, capability, "write", status, flush=True)
                require(status == 0, f"failed selection {status}")
                time.sleep(.5)
                stopped(it)
                require(it.read_tracks_selected() == [visible.index(name)], "selection mismatch")
                rows = it.headers()
                # Selection can rebuild the strip elements. Resolve them again each time.
                mixer, = it.project_mixers(it.window())
                strips = [named_strip(mixer, n) for n in pair]
                selected, = it.get(mixer, "AXSelectedChildren") or []
                require(selected == strips[pair.index(name)], "strip selection mismatch")
                for surface, element in (("header", rows[visible.index("Target")]), ("strip", strips[0])):
                    values = attributes(it, element, api)
                    # AXChildren itself only contains opaque element references.
                    # Compare the actual child attributes as diagnostic evidence.
                    stopped(it)
                    for i, child in enumerate(it.ax.children(element)):
                        for attr, entry in attributes(it, child, api, child=True).items():
                            values[f"child[{i}].{attr}"] = entry
                    it.note(shape=shape, copy=label, selected=name, surface=surface, attributes=values)
                    if label == "baseline":
                        census[name, surface] = values
                    elif label == "different":
                        differences(shape, name, surface, census[name, surface], values)
                sample = [dict(header=colours(it, rows[visible.index(n)], api),
                               strip=colours(it, strip, api, strip=True)) for n, strip in zip(pair, strips)]
                stopped(it)
                require(it.read_tracks() == visible and it.read_tracks_selected() == [visible.index(name)],
                        "unstable target")
                it.note(shape=shape, copy=label, selected=name, sample=sample, tracks=visible)
                for surface, reading in sample[0].items():
                    key = name, surface + "-field"
                    if label == "baseline":
                        census[key] = reading.get("attributes", {})
                    elif label == "different":
                        differences(shape, name, key[1], census[key], reading.get("attributes", {}))
                    print("AX_TEXT", shape, label, name, surface, reading["status"],
                          reading.get("parameters"), flush=True)
                samples.append([{area + "." + k: v for area, item in s.items()
                                 for k, v in item["values"].items()} for s in sample])
    results["selection-and-reopen"] = True
    candidates = [k for k, v in samples[0][0].items()
                  if all(c.get(k) == v and k in t and (t[k] != v) == (i in (2, 3))
                         for i, (t, c) in enumerate(samples)) and samples[2][0][k] == samples[3][0][k]]
    for surface in ("header", "strip"):
        results[surface + "-colour-differential"] = (True if any(k.startswith(surface + ".") for k in candidates)
                                                    else "no stable AX text colour, see records.jsonl")
    it.note(candidates=candidates)


def measure(it, results):
    import objc
    from Foundation import NSBundle
    api = {}
    objc.loadBundleFunctions(NSBundle.bundleWithPath_(it.L.HISERVICES), api, [
        ("AXValueCreate", b"@In^{CFRange=qq}"),
        ("AXUIElementCopyAttributeNames", b"i@o^@"),
        ("AXUIElementCopyParameterizedAttributeNames", b"i@o^@"),
        ("AXUIElementCopyParameterizedAttributeValue", b"i@@@o^@")])
    app = it.AppKit.NSRunningApplication.runningApplicationWithProcessIdentifier_(it.L.logic_pid())
    it.note(build=NSBundle.bundleWithURL_(app.bundleURL()).infoDictionary()["CFBundleVersion"],
            version=it.read_logic_version())
    rows = saved_rows(data(it.seed))
    flat = [r["channel"] for r in rows if r["depth"] == 0 and r["channel"].startswith("Audio ")]
    nested = []
    for i, row in enumerate(rows):
        if row["depth"] == 0:
            children = []
            for child in rows[i+1:]:
                if child["depth"] != 1:
                    break
                if child["channel"].startswith("Audio "):
                    children.append(child["channel"])
            if len(children) >= 2:
                nested = children[:2]
                break
    for shape in SHAPES:
        local = {}
        try:
            source = it.seed
            members = nested if shape == "stacked" and nested else flat[:2]
            if len(members) < 2:
                anchor = next(r["channel"] for r in rows if r["depth"] == 0)
                source = edit(it, source, shape + "-pair", [
                    dict(field="track_create", value="audio", after=anchor, name=n)
                    for n in ("Probe A", "Probe B")])
                members = [r["channel"] for r in saved_rows(data(source))
                           if r["name"] in ("Probe A", "Probe B") and r["depth"] == 0]
            require(len(members) == len(set(members)) == 2, "need two unique audio channels")
            edits = []
            for name, channel in zip(("Target", "Control"), members):
                edits.extend([dict(field="track_name", channel=channel, value=name),
                              dict(field="track_color", channel=channel, value=81)])
            if shape == "stacked" and not nested:
                edits.append(dict(field="track_stack", value="Colour Pair", members=members, stack="folder"))
            base = edit(it, source, shape + "-base", edits)
            controls(it, shape, base, api, local)
        except TimeoutError:
            raise
        except Exception as exc:
            if not getattr(exc, "_probe_reported", False):
                checkpoint(it, "fixture failed", window=True)
            reason = diagnostic(exc)
            for point in POINTS:
                local.setdefault(point, reason)
            if all(local.get(p) is True for p in POINTS):
                local[POINTS[-1]] = reason
        results.update({shape + "-" + k: v for k, v in local.items()})


SHAPES = ("baseline", "stacked")
POINTS = ("saved-controls", "selection-and-reopen", "header-colour-differential", "strip-colour-differential")

if __name__ == "__main__":
    raise SystemExit(run([shape + "-" + p for shape in SHAPES for p in POINTS], measure))
