#!/usr/bin/env python3
"""Run under LIVE.lock, no open documents, debug binary."""
import argparse
from contextlib import contextmanager
import hashlib
import json
import os
import re
import shutil
import signal
import subprocess
import time
import traceback
from pathlib import Path

from recipe_runner import FIXTURE, Live, tone


def require(ok, detail):
    if not ok:
        raise RuntimeError(str(detail))


def windows(it):
    rows, dialogs, setups = [], [], []
    current = it.get(it.app(), "AXWindows")
    require(current is not None, "Logic AXWindows unreadable")
    for window in current:
        role = it.get(window, "AXSubrole") or it.get(window, "AXRole")
        title = it.get(window, "AXTitle") or ""
        row = dict(role=role, title=title, modal=bool(it.get(window, "AXModal")))
        rows.append(row)
        if (it.L.matches(title, "controlSurfaceSetupWindowTitle")
                and it.get(window, "AXRole") == "AXWindow" and not it.get(window, "AXDocument")):
            setups.append(window)
        if role in ("AXDialog", "AXSystemDialog", "AXSheet") or row["modal"]:
            buttons, texts = [], []
            for item, _ in it.ax.walk(window, 6):
                kind = it.get(item, "AXRole")
                if kind == "AXButton":
                    buttons.append(item)
                elif kind == "AXStaticText":
                    texts.append(str(it.get(item, "AXValue") or ""))
            row.update(text=texts, buttons=[it.get(b, "AXTitle") or "" for b in buttons])
            dialogs.append((row, buttons))
    return rows, dialogs, setups


def connect_index(row, matches):
    # LB-33. Never consent to a different device or a generic connection prompt.
    text = " ".join(row["text"]).lower()
    names = {"logicpromcp", "logicpromcp-osc", "logicpromcp-osc.local", "logicpromcp [ipad] (touchosc)"}
    quoted = [q.strip() for q in re.findall(r"""["'‘“„«「]([^"'’”“»」]+)["'’”“»」]""", text)]
    if "l’app osc touchosc su “" in text:     # the Italian sentence leaves the app's own name without quotes
        quoted.append("touchosc")
    if (row["role"] != "AXDialog" or row["title"] or "touchosc" not in quoted
            or len(quoted) != 2 or not names.intersection(quoted)):
        return None
    yes = [i for i, label in enumerate(row["buttons"]) if matches(label, "oscConnectAlertButton")]
    return yes[0] if len(yes) == 1 and len(row["buttons"]) == 2 else None


def udp(pid):
    result = subprocess.run(["/usr/sbin/lsof", "-nP", "-a", "-p", str(pid), "-iUDP", "-Fn"],
                            capture_output=True, text=True, timeout=4)
    require(result.returncode in (0, 1), result.stderr)
    return [line[1:] for line in result.stdout.splitlines() if line.startswith("n")]


def start_surface(it):
    # A retained binding may send nothing until the first page request.
    had_setup = bool(windows(it)[2])
    it.start()
    it.call("system.help")  # Discovery begins on demand, before watching for Connect.
    pid = it.L.logic_pid()
    require(pid, "no Logic pid")
    port = int(os.environ.get("LOGIC_MCP_OSC_PORT", 9000))
    deadline = time.monotonic() + 30
    pressed = closing = False
    connected_since = None
    previous = None
    while time.monotonic() < deadline:
        rows, dialogs, setups = windows(it)
        bound = [s for s in udp(it.server.pid) if re.fullmatch(r"[0-9.]+:" + str(port), s)]
        peers = [s for s in udp(pid) if s.endswith(":" + str(port)) and "->" in s]
        state = dict(windows=rows, server_udp=bound, logic_udp=peers)
        if state != previous:
            it.note(osc_setup=state)
            previous = state
        if len(bound) == 1 and len(dialogs) == 1 and not pressed:
            row, buttons = dialogs[0]
            index = connect_index(row, it.L.matches)
            if index is not None:
                status = it.ax.perform(buttons[index], "AXPress")
                it.note(connect_pressed=row, ax_status=status)
                require(status == 0, ("Connect AXPress", status))
                pressed = True
        if (rows and not dialogs and len(bound) == 1
                and any(s.endswith("->" + bound[0]) for s in peers)):
            if connected_since is None:
                connected_since = time.monotonic()
            if (had_setup or not setups) and time.monotonic() - connected_since >= .8:
                return
            if not had_setup and len(setups) == 1 and not closing:
                close = it.get(setups[0], "AXCloseButton")
                require(close is not None and it.ax.perform(close, "AXPress") == 0, "cannot close OSC setup")
                closing = True
        else:
            connected_since = None
        time.sleep(.3)
    raise RuntimeError(("OSC connection timeout", previous))


def failure(exc, it):
    frames = traceback.extract_tb(exc.__traceback__)
    where = " > ".join(f"{Path(f.filename).name}:{f.lineno}" for f in frames)
    try:
        visible = windows(it)[0] if it else []
        if it:
            it.note(exception=traceback.format_exc(), windows=visible)
    except Exception as error:
        visible = str(error)
    detail = " ".join(f"{type(exc).__name__} {exc}".split())[:350]
    shown = json.dumps(visible, ensure_ascii=False, default=str)
    return f"{where} {detail} windows=" + " ".join(shown.splitlines())


@contextmanager
def independent(it, *points):
    """Keep a failed assertion local. Dependent writes still need their own preconditions."""
    try:
        yield
    except TimeoutError:
        raise
    except Exception as exc:
        detail = failure(exc, it)
        for point in points:
            it.failures.setdefault(point, detail)


def run(points, measure, fixture=FIXTURE, timeout=520, surface=True):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--binary", required=True)
    parser.add_argument("--out", type=Path, required=True)
    if measure is globals()["measure"]:
        parser.add_argument("--circuit", choices=circuits)
    args = parser.parse_args()
    if getattr(args, "circuit", None):
        points = [p for p in points if p not in circuits or p == args.circuit]
    out = args.out.resolve()
    passed = set()
    failures = {}
    reason = "not reached"
    it = None
    cleanup_error = None

    def stop(*_):
        raise TimeoutError("probe interrupted or timed out")

    def check(point, ok, detail):
        require(ok, detail)
        passed.add(point)

    signal.signal(signal.SIGALRM, stop)
    signal.signal(signal.SIGTERM, stop)
    signal.alarm(timeout)
    try:
        out.mkdir(parents=True)
        it = Live(args.binary, out, False)
        it.failures = failures
        it.circuit = getattr(args, "circuit", None)
        it.copy = out / "Probe.logicx"
        it.pinned_document = str(it.copy)
        count = 'if application "Logic Pro" is running then tell application "Logic Pro" to get count of documents'
        require(subprocess.check_output(["osascript", "-e", count], text=True, timeout=10).strip() in ("", "0"),
                "a document is already open")
        shutil.copytree(fixture, it.copy)
        os.environ["LOGIC_MCP_OSC_SURFACE"] = "1" if surface else "0"
        os.environ["LOGIC_MCP_OSC_TRACE"] = str(out / "osc.trace")
        try:
            subprocess.run(["open", "-b", "com.apple.logic10", str(it.copy)], check=True, timeout=20)
            it.bring("com.apple.logic10")
            it.ready()
            start_surface(it) if surface else it.start()
            it.note(binary_sha256=hashlib.sha256(Path(args.binary).read_bytes()).hexdigest(), locale=it.locale())
            it.names.update({f"track{i}": n for i, n in enumerate(it.read_tracks())})
            require(it.get(it.pane("play"), "AXValue") == 0, "transport not stopped")
            lists = it.pane("listEditors")
            if lists is not None and it.get(lists, "AXValue") == 1:
                it.owned_lists = True
                it.restore_event_list()
            call(it, "project.inspect_session", scope="whole_project", domains=["tracks"])
            with it.mixer_for_read():
                try:
                    measure(it, check)
                except (Exception, KeyboardInterrupt, SystemExit) as exc:
                    reason = failure(exc, it)
                    raise
        except (Exception, KeyboardInterrupt, SystemExit) as exc:
            if reason == "not reached":
                reason = failure(exc, it)
        finally:
            signal.alarm(65)
            try:
                if it.server:
                    it.server.stdin.close()
                    try:
                        it.server.wait(12)
                    except subprocess.TimeoutExpired:
                        it.server.kill()
                        it.server.wait(3)
            finally:
                it.osa(f"close (every document whose path is {json.dumps(str(it.copy))}) saving no")
                require(it.osa("get count of documents") == "0", "copy did not close")
                shutil.rmtree(it.copy)
            passed.add("cleanup")
    except (Exception, KeyboardInterrupt, SystemExit) as exc:
        cleanup_error = failure(exc, it)
        if reason == "not reached":
            reason = cleanup_error
    finally:
        signal.alarm(0)
    # A late exception (for example, restoring the borrowed Mixer) also fails cleanup.
    if reason != "not reached" and passed.issuperset(points):
        passed.discard("cleanup")
    for point in [*points, "cleanup"]:
        if point == "cleanup" and cleanup_error:
            reason = cleanup_error
        print(f"PASS {point}" if point in passed else f"FAIL {point} {failures.get(point, reason)}")
    print(f"RESULT {len(passed)}/{len(points)+1}")
    return int(len(passed) != len(points)+1)


def call(it, op, **params):
    require(it.read_document_count() == 1 and Path(it.osa("get path of front document")).resolve() == it.copy
            and it.get(it.pane("play"), "AXValue") == 0, "lost stopped copy")
    result, refused = it.call(op, params)
    require(not refused and result.get("state", "A") == "A", (op, result))
    return result


def insert_ref(it, index):
    return call(it, "plugins.get_inventory", track=0)["plugins"][index]["plugin_insert_ref"]


def trace(it):
    path = it.out / "osc.trace"
    return path.read_text().splitlines() if path.exists() else []


units = {"Thrs": "dB", "Ratio": ":1", "Attack": "ms", "Release": "ms", "Make Up": "dB",
         "Knee": "none", "LimtThrs": "dB", "Mix": "%", "Freq": "Hz", "Q": "Q", "Gain": "dB"}


def physical(name, text, unit):
    match = re.fullmatch(r"([-+]?\d+(?:[.,]\d+)?)\s*(.*)", text)
    require(match, (name, text))
    suffix = match[2]
    expected = "" if unit in ("none", "Q") else unit
    scaled = (unit, suffix) in (("Hz", "kHz"), ("ms", "s"), ("ms", "sec"))
    require(suffix == expected or scaled, ("wrong display unit", name, text, unit))
    return float(match[1].replace(",", ".")) * (1000 if scaled else 1)


def check_number(name, text, value, unit):
    expected = units[name]
    require(unit == expected and type(value) in (float, int)
            and abs(physical(name, text, expected) - value) < 1e-5, (name, text, value, unit))


def snapshot(it, ref, size, track=0):
    """Pair fresh name and display messages within one page, never across page presses."""
    start = len(trace(it))
    reply = call(it, "plugins.get_parameters_verified", target_ref=ref)
    seen, page = {}, {}
    blank = False
    plugin, selected = None, None
    expected = "Compressor" if size == 20 else "Channel EQ"

    def finish():
        nonlocal blank
        previous_blank = blank
        blank = (plugin in ("", "--") and len(page) == 16
                 and all(row.get("parname") in ("", "-") and row.get("value") == ""
                         and float(row.get("par", "0")) == 0 for row in page.values()))
        if plugin != expected or selected != it.names[f"track{track}"]:
            return
        for slot, row in page.items():
            if row.get("parname") not in (None, "", "-") and row.get("value"):
                if "par" in row or previous_blank:
                    pair = (float(row.get("par", "0")), row["value"])
                    require(seen.setdefault(row["parname"], pair) == pair, ("overlap", row))

    for i, line in enumerate(trace(it)):
        if i == start or " T " in line:
            finish()
            page.clear()
        if " R /3/pluginname " in line:
            plugin = line.split(" R /3/pluginname ", 1)[1].strip().lstrip("*").split(" (")[0]
        if " R /3/trackname " in line:
            selected = line.split(" R /3/trackname ", 1)[1].strip()
        match = re.fullmatch(r"\d+ R /3/(parname|value|par)(\d+) (.*)", line)
        if match:
            field, slot, value = match.groups()
            if i >= start:
                page.setdefault(slot, {})[field] = value.strip()
    finish()
    reported = {r["param"]: (r["control"], r["display"]) for r in reply["parameters"]}
    it.note(incoming=seen)
    require(len(seen) == size == len(reply["parameters"]) and seen == reported, ("incomplete or inconsistent pages", seen, reported))
    if size == 20:
        require(units.keys() <= seen.keys(), seen)
        for row in reply["parameters"]:
            name = row["param"]
            if name in units:
                check_number(name, seen[name][1], row.get("value"), row.get("unit"))
    return seen


def apply(it, ref, key, **params):
    return call(it, "plugins.apply_parameters_verified", target_ref=ref, confirmed=True, idempotency_key=key, **params)


def undo(it, ref, key):
    call(it, "plugins.undo_parameters_verified", target_ref=ref, idempotency_key=key)


def unchanged(it, action):
    mark = len(trace(it))
    action()
    return not any(re.search(r" T /3/par\d+ ", line) for line in trace(it)[mark:])


def check_peer_echoes(lines):
    # A later row could repair a side effect invisible in the final snapshot.
    # A navigation press ends the interval because it can repopulate every slot.
    write = None
    for line in lines:
        if " T " in line:
            write = re.search(r" T /3/par(\d+) ", line)
        if write:
            echo = re.search(r" R /3/(?:par|value)(\d+) ", line)
            if echo and echo[1] != write[1]:
                raise RuntimeError(("peer moved", write.string, line))


def holds(before, after, wanted):
    for name, (control, text) in after.items():
        if name not in wanted:
            require(before.get(name) == (control, text), ("collateral change", name, text))
        else:
            expected = wanted[name]
            if isinstance(expected, bool):
                expected = "On" if expected else "Off"
            if isinstance(expected, str):
                require(text == expected, (name, text, expected))
            else:
                unit = units.get(name, "Hz" if name.endswith(("Frq", "Freq")) else "Q" if name.endswith(" Q") else "dB")
                require(abs(physical(name, text, unit) - expected) < 1e-5, (name, text, expected))
    return wanted.keys() <= after.keys()


circuits = ["PltnDigt", "Studio A", "Studio T", "ClassicA", "VintageA", "VintageT", "VintgOpt"]
points = ["surface", "recall", "unsupported", "confirmation", "advice", "no-op", "undo", *circuits, "compressor-reset", "duplicate"]


def controls_rows(it, *labels):
    """The two sliders of each named Compressor row in the Controls view: [[value, Logic's text], ...]."""
    from probe_1921 import controls_view, editor

    def read(window):
        table, = [e for e, _ in it.ax.walk(window, 12) if it.get(e, "AXRole") == "AXTable"]
        found = {}
        for row in it.get(table, "AXRows") or []:
            nodes = [e for e, _ in it.ax.walk(row, 6)]
            texts = [str(it.get(e, "AXValue")).replace(":", "").strip() for e in nodes if it.get(e, "AXRole") == "AXStaticText"]
            for label in labels:
                if label not in texts:
                    continue
                sliders = [[it.get(e, "AXValue"), it.get(e, "AXValueDescription")] for e in nodes if it.get(e, "AXRole") == "AXSlider"]
                require(label not in found and len(sliders) == 2 and all(v is not None for v, _ in sliders), (label, sliders))
                found[label] = sliders
        require(len(found) == len(labels), found)
        it.note(controls_view_rows=found)
        return found

    require([name for name, _ in it.read_strip(0, "inserts")].count("Compressor") == 1, "expected one Compressor")
    opened = [w for w in it.get(it.app(), "AXWindows") if it.get(w, "AXTitle") == it.names["track0"]
              and any(it.get(e, "AXRole") == "AXStaticText" and it.get(e, "AXValue") == "Compressor"
                      for e, _ in it.ax.walk(w, 6))]
    if opened:
        window, = opened
        with controls_view(it, window):
            return read(window)
    with editor(it, "Compressor") as window:
        return read(window)


def gain_values(it):
    return controls_rows(it, "Input Gain", "Output Gain")


def measure(it, check):
    def insert(slot):
        call(it, "plugins.insert_verified", track=0, insert=slot, plugin="Compressor", expected_name=it.names["track0"],
             mode="duplicate_applyback", project_expected_path=str(it.copy))

    insert(1)
    ref = insert_ref(it, 1)
    before = snapshot(it, ref, 20)
    check("surface", "CirctTyp" in before and not {"Input Gain", "Output Gain"}.intersection(before), before)

    def recall(observed):
        for key, name in dict(ratio="Ratio", attack="Attack", release="Release", makeup="Make Up", circuit_type="CirctTyp").items():
            reading = call(it, "plugins.get_param_verified", target_ref=ref, param=key)
            require(reading.get("observed_display") == observed[name][1] and reading.get("write_attempted") is False, reading)
            if name in units:
                check_number(name, observed[name][1], reading.get("observed_raw"), reading.get("raw_unit"))
            else:
                circuits_by_display = {"PltnDigt": "Platinum Digital", "Studio A": "Studio VCA"}
                require(reading.get("observed_raw") == circuits_by_display[observed[name][1]], reading)
        require(snapshot(it, ref, 20) == observed, "scalar reads changed the Compressor")

    with independent(it, "recall"):
        recall(before)
        wanted = {"CirctTyp": "Studio A", "Ratio": 5.6, "Attack": 50, "Release": 160, "Make Up": 7.5}
        apply(it, ref, "configured", changes=[dict(param=k, value=v) for k, v in wanted.items()])
        try:
            configured = snapshot(it, ref, 20)
            require(holds(before, configured, wanted) and all(configured[k] != before[k] for k in wanted), configured)
            recall(configured)
        finally:
            undo(it, ref, "configured")
        check("recall", snapshot(it, ref, 20) == before, "configured settings not restored")
    with independent(it, "unsupported"):
        for param in ("input_gain", "output_gain"):
            bad = dict(target_ref=ref, confirmed=True, idempotency_key="bad-" + param,
                       changes=[dict(param=param, value=3, unit="dB")])
            gains = gain_values(it)
            mark = len(trace(it))
            refusal, error = it.call("plugins.apply_parameters_verified", bad)
            held = gain_values(it)
            require(held == gains, (param, gains, held))
            require((error or refusal.get("state") == "C") and refusal.get("write_attempted") is False
                    and [(r["param"], r["status"]) for r in refusal["entries"]] == [(param, "unknown_parameter")]
                    and not any(re.search(r" T /3/par\d+ ", line) for line in trace(it)[mark:]), refusal)
        check("unsupported", snapshot(it, ref, 20) == before, "unsupported gain changed Compressor")
    with independent(it, "confirmation", "advice", "no-op", "undo"):
        path = tone(it.out / "uneven.wav", (440, 20000), steps=(1, .1))
        advice = call(it, "audio.recommend_compressor", path=path)
        fingerprint = "sha256:" + hashlib.sha256(Path(path).read_bytes()).hexdigest()
        require(advice["analysis"]["artifactFingerprint"] == fingerprint, "recording fingerprint mismatch")
        names = dict(threshold="Thrs", ratio="Ratio", attack="Attack", release="Release",
                     makeup="Make Up", auto_release="Auto Rel", auto_gain="AutoGain")
        wanted = {names[r["param"]]: r["value"] for r in advice["changes"] if r["reason"]}
        require(len(wanted) == 7, wanted)
        params = dict(changes=advice["changes"], recommendation=advice["recommendation"])
        mark = len(trace(it))
        refusal, error = it.call("plugins.apply_parameters_verified", dict(target_ref=ref, idempotency_key="advice", **params))
        check("confirmation", error and refusal.get("state") == "C" and refusal.get("write_attempted") is False
              and refusal.get("error") == "confirmation_required"
              and not any(re.search(r" T /3/par\d+ ", line) for line in trace(it)[mark:])
              and snapshot(it, ref, 20) == before, refusal)
        params["recommendation"] = refusal["recommendation"]
        apply(it, ref, "advice", **params)
        after = snapshot(it, ref, 20)
        check("advice", after != before and holds(before, after, wanted), after)
        with independent(it, "no-op"):
            check("no-op", unchanged(it, lambda: apply(it, ref, "again", **params)) and snapshot(it, ref, 20) == after, after)
        undo(it, ref, "advice")
        check("undo", snapshot(it, ref, 20) == before, "advice not restored")
    # LB-157, including discrete choices and the first *measured* Q step.
    settings = {
        "Thrs": (-50, -25, 0), "Ratio": (1, 5.6, 30), "Attack": (0, 50, 200),
        "Release": (5, 160, 5000), "Auto Rel": (False, True, False), "Make Up": (-20, 7.5, 50),
        "AutoGain": ("Off", "0dB", "-12dB"), "Knee": (0, .5, 1), "Peak/RMS": ("Peak", "RMS", "Peak"),
        "LimitrOn": (True, False, True), "LimtThrs": (-10, -5, 0), "Distrton": ("Off", "Hard", "Clip"),
        "Mix": (0, 50, 100), "SiChDetc": ("Max", "Sum", "Max"), "State": ("Off", "Listen", "On"),
        "Mode": ("LP", "HP", "Hi Shelf"), "Freq": (16.352, 587.33, 19912),
        "Q": (.56, 1.6, 5), "Gain": (-24, 0, 24),
    }
    for circuit in ([it.circuit] if it.circuit else circuits):
        with independent(it, circuit):
            previous = snapshot(it, ref, 20) if it.failures else before
            for step in range(3):
                key = f"{circuit}-{step}"
                targets = {"CirctTyp": circuit, **{name: values[step] for name, values in settings.items()}}
                changes = [dict(param=name, value=value) for name, value in targets.items()]
                mark = len(trace(it))
                apply(it, ref, key, changes=changes)
                check_peer_echoes(trace(it)[mark:])
                current = snapshot(it, ref, 20)
                require(holds(previous, current, targets), (key, current))
                if step == 1:
                    require(unchanged(it, lambda: apply(it, ref, key + "-held", changes=changes)), "repeat wrote again")
                previous = current
        if circuit in it.failures:
            continue
        if circuit == (it.circuit or circuits[-1]):
            with independent(it, "compressor-reset"):
                require(previous != before, "reset needs non-default controls")
                apply(it, ref, "fresh", reset=True)
                require(snapshot(it, ref, 20) == before, "reset differs from newly inserted Compressor")
                undo(it, ref, "fresh")
                check("compressor-reset", snapshot(it, ref, 20) == previous, "reset inverse lost the circuit or controls")
        with independent(it, circuit):
            saved = [dict(param=name, control=control, display=text) for name, (control, text) in before.items()]
            apply(it, ref, circuit + "-restore", changes=saved)
            check(circuit, snapshot(it, ref, 20) == before, "circuit or controls not restored")
    insert(2)
    duplicate = insert_ref(it, 1)
    refused = []
    silent = unchanged(it, lambda: refused.append(it.call("plugins.apply_parameters_verified",
        dict(target_ref=duplicate, confirmed=True, idempotency_key="dup", changes=[dict(param="attack", value=10)]))))
    check("duplicate", silent and (refused[0][1] or refused[0][0].get("state") == "C")
          and [n for n, _ in it.read_strip(0, "inserts")].count("Compressor") == 2, refused)


if __name__ == "__main__":
    raise SystemExit(run(points, measure, timeout=1700))
