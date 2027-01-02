#!/usr/bin/env python3
"""Run under the Logic lock, no documents open. One disposable R11 per unit."""
import argparse
import hashlib
import json
import plistlib
import shutil
import signal
import subprocess
import time
from pathlib import Path

from probe_306 import FIXTURE, Live, close_copy, measure, registered_version, require, wait

UNITS = ("Replika", "iZOzoneImager2AUHook", "iZVinylAUHook", "iZTrashAUHook")


def metadata(bundle):
    root = Path("/Library/Audio/Plug-Ins/Components") / (bundle + ".component") / "Contents"
    info = plistlib.loads((root / "Info.plist").read_bytes())
    unit, = info["AudioComponents"]
    maker, name = unit["name"].split(": ", 1)
    image = root / "MacOS" / info["CFBundleExecutable"]
    return dict(name=name, maker=maker, build=info["CFBundleVersion"], bundle_id=info["CFBundleIdentifier"],
                fingerprint="sha256:" + hashlib.sha256(image.read_bytes()).hexdigest(),
                **{key: unit[key] for key in ("type", "subtype", "manufacturer", "version")})


def targets(lo, hi, start):
    if None in (lo, hi, start) or not lo <= start <= hi or hi - lo < 3:
        return []
    step = start + (1 if hi - start >= start - lo else -1)
    values = [v for v in (round(lo + (hi-lo)*f) for f in (.25, .75, .5, 0, 1))
              if lo <= v <= hi and v != start and v != step]
    return [step, start, *list(dict.fromkeys(values))[:2], start]


def inspect_rows(it, table, slot_name, result):
    result["slot_name"] = slot_name
    get = it.get

    def rows():
        element = table()
        listed = get(element, "AXRows")
        return list(listed) if listed is not None else [
            c for c in it.ax.children(element) if get(c, "AXRole") == "AXRow"]

    def read(row):
        nodes = [n for n, _ in it.ax.walk(row, 8)]
        sliders = [n for n in nodes if get(n, "AXRole") == "AXSlider"]
        if not sliders:
            return None, None
        labels = [str(get(n, "AXValue") or "").strip().rstrip(":") for n in nodes
                  if get(n, "AXRole") == "AXStaticText"]
        controls = sliders + [n for n in nodes if get(n, "AXRole") == "AXValueIndicator"]
        texts = {get(n, "AXValueDescription") for n in controls} - {None, ""}
        receivers = [s for s in sliders if not get(s, "AXValueDescription")]
        slider = receivers[0] if len(receivers) == 1 else sliders[0] if len(sliders) == 1 else None
        positions = {get(n, "AXValue") for n in sliders}
        return dict(name=labels[0] if len(labels) == 1 else None,
                    display=next(iter(texts)) if len(texts) == 1 else None,
                    position=next(iter(positions)) if len(positions) == 1 else None,
                    minimum=get(slider, "AXMinValue") if slider else None,
                    maximum=get(slider, "AXMaxValue") if slider else None), slider

    wait(rows)
    time.sleep(.25)
    initial = rows()
    sliders = [(i, sample, control) for i, row in enumerate(initial)
               for sample, control in [read(row)] if sample]
    result.update(sliders=len(sliders), first_five=[s for _, s, _ in sliders[:5]])
    it.call("system.refresh_cache")
    inventory, failed = it.call("plugins.get_inventory", {"track": 0})
    matches = [p for p in inventory.get("plugins", []) if p.get("name") == slot_name
               and p.get("occupied") and p.get("read_status") == "ok" and p.get("plugin_insert_ref")]
    if not failed and len(matches) == 1:
        reply, failed = it.call("plugins.get_host_parameter_manifest", dict(
            target_ref=matches[0]["plugin_insert_ref"], plugin=slot_name,
            expected_build_fingerprint=result["fingerprint"]))
        if not failed and reply.get("state") == "A":
            result["pages"] = len({p["page"] for p in reply["parameters"]})
            result["signature"] = reply.get("ui_signature_fingerprint")
        else:
            result["manifest_error"] = reply.get("error", "unread")
    else:
        result["manifest_error"] = "no unique inventory reference"

    for i, sample, slider in sliders:
        path = targets(sample["minimum"], sample["maximum"], sample["position"])
        if len(path) != 5 or not get(slider, "AXEnabled") or sample["name"] in (None, "", "-") or not sample["display"]:
            continue
        result.update(row=i, readings=[sample])
        prior = sample
        for value in path:
            current = rows()
            observed, control = read(current[i])
            require(current == initial and observed == prior and control == slider, "row changed")
            status = it.ax.set(slider, "AXValue", value)
            time.sleep(.35)
            observed, control = read(rows()[i])
            require(control == slider and observed["name"] == sample["name"], "slider changed")
            result["readings"].append(dict(observed, requested=value, status=status))
            prior = observed
        return


def shortens(label, name):
    """The Mixer cuts a long name in its slot ("Ozone 12 Eq") until the strip is drawn wider."""
    return label == name or bool(label and name and len(label) >= 10 and name.startswith(label))


def remove_candidate(it, slot_name):
    # The AX list of occupied inserts omits empty slots. Use the physical index.
    inventory, failed = it.call("plugins.get_inventory", {"track": 0})
    require(not failed, inventory)
    row, = [p for p in inventory["plugins"] if shortens(p.get("name"), slot_name)
            and p.get("occupied") and p.get("read_status") == "ok"]
    slot = row.get("insert")
    require(type(slot) is int and slot >= 0, row)
    reply, failed = it.call("mixer.remove_plugin", dict(track=0, slot=slot, plugin_name=row["name"], confirmed=True))
    require(not failed, reply)


def run(args, bundle, result):
    result.update(metadata(bundle))
    folder = args.out / bundle
    folder.mkdir()
    it = Live(args.binary, folder, False)
    it.copy = folder / "Candidate306.logicx"

    def external_windows():
        import Quartz as Q
        visible = Q.CGWindowListCopyWindowInfo(Q.kCGWindowListOptionOnScreenOnly, Q.kCGNullWindowID)
        pid = it.L.logic_pid()
        return {w[Q.kCGWindowNumber]: str(w.get(Q.kCGWindowName, "")) for w in visible
                if w.get(Q.kCGWindowLayer) == 0 and w.get(Q.kCGWindowOwnerPID) != pid}

    def check_windows(allowed):
        windows = it.get(it.app(), "AXWindows")
        require(windows is not None, "unreadable windows")
        extra = [w for w in windows if w not in allowed or it.get(w, "AXModal")]
        extra.extend(c for w in windows for c in it.ax.children(w) if it.get(c, "AXRole") == "AXSheet")
        outside = external_windows()
        titles = [outside[k] for k in outside.keys() - baseline]
        result["other_window"] = bool(result["other_window"] or extra or titles)
        if result.get("window_kind"):
            raise RuntimeError("additional window, left untouched")
        if extra or titles:
            words = " ".join(str(it.get(n, key) or "") for w in extra for n, _ in it.ax.walk(w, 5)
                             for key in ("AXTitle", "AXValue")).lower()
            words += " " + " ".join(titles).lower()
            result["window_kind"] = [k for k, terms in {
                "login": ("login", "log in", "sign in", "로그인", "activate"),
                "trial": ("trial", "demo", "체험"), "update": ("update", "업데이트")
            }.items() if any(t in words for t in terms)] or ["unknown"]
            raise RuntimeError("additional window, left untouched")

    try:
        require(it.osa("get count of documents") == "0", "need no documents")
        shutil.copytree(FIXTURE, it.copy)
        subprocess.run(["open", "-b", it.L.LOGIC_BUNDLE, str(it.copy)], check=True, timeout=20)
        it.bring(it.L.LOGIC_BUNDLE)
        it.pinned_document = str(it.copy)
        it.ready()
        result["registered_version"] = registered_version(it, [result[k] for k in ("type", "subtype", "manufacturer")])
        it.start()
        with it.mixer_for_read():
            baseline = set(external_windows())
            measure(it, set(), {}, maker=result["maker"], plugin=result["name"],
                    inspect=lambda table, slot: inspect_rows(it, table, slot, result), check_windows=check_windows,
                    remove=remove_candidate)
        result["removed"] = True
    finally:
        try:
            if it.server:
                it.server.stdin.close()
                try:
                    it.server.wait(5)
                except subprocess.TimeoutExpired:
                    it.server.kill()
                    it.server.wait(3)
        finally:
            it.record.close()
            if it.copy.exists():
                close_copy(it)
                result["closed"] = True
                shutil.rmtree(it.copy)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--binary", required=True)
    parser.add_argument("--out", type=Path, required=True)
    args = parser.parse_args()
    args.out = args.out.resolve()
    args.out.mkdir(parents=True)

    def timeout(*_):
        raise TimeoutError("candidate deadline")

    signal.signal(signal.SIGALRM, timeout)
    passed = 0
    with (args.out / "candidates.jsonl").open("x") as log:
        for bundle in UNITS:
            result = dict(bundle=bundle, pages=None, sliders=None, other_window=None)
            signal.alarm(110)
            try:
                run(args, bundle, result)
                readings = result.get("readings", [])
                require(result["pages"] and len(readings) == 6 and readings[0] ==
                        {k: readings[-1][k] for k in readings[0]} and
                        all(r["status"] == 0 and r["position"] == r["requested"] and r["display"]
                            for r in readings[1:]) and readings[2]["display"] == readings[0]["display"],
                        "incomplete manifest or calibration")
                passed += 1
                print("PASS", bundle)
            except Exception as exc:
                result["error"] = " ".join(str(exc).split())[:300]
                print("FAIL", bundle, result["error"])
            finally:
                signal.alarm(0)
                print(json.dumps(result, ensure_ascii=False, default=str), file=log, flush=True)
    print(f"RESULT {passed}/{len(UNITS)}")
    return int(passed != len(UNITS))


if __name__ == "__main__":
    raise SystemExit(main())
