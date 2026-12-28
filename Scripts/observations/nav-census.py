#!/usr/bin/env python3
"""The navigation half of a locale census: open each surface the plan names, read it, put it back.

    nav-census.py LOCALE [--write] [--confirm] [--steps a,b] [--list] [--compare [--record ID]]

`label-census.py` reads what is on screen without pressing anything, and that cannot reach a sheet, a dialog,
a window or a popup that only an action opens. This does, one step at a time, through the product's own
operations -- a menu item pressed -- and never by a coordinate, a typed character or an OK button:

    resolve   the menu item for a step is found by what the LOCALE's own census calls it: a label set's strings
              (`nav-plan.json` names the label, never a string), a menu identifier, or a key equivalent
    before    the window set (`locale-nav --windows`) and the project's newest modification time
    open      `locale-nav.swift` presses the one item, waits, reads every window, sheet and menu that appeared
    close     ... and closes what it opened through the surface's own AXCancelButton or AXCloseButton
    after     the window set and the modification time again. They must EQUAL `before`. If they do not, this
              stops at once, files nothing, and exits 3 -- a navigation that cannot be undone is not a census.

A step whose menu item the locale's census cannot resolve (or resolves twice) is reported as UNRESOLVED and
blocks the whole plan before any press. With `--write` the
rows are filed as a `navigation` census through `label-census.py ingest` (records, evidence, canon citations).

Exit: 0 every requested step was read and restored, 10 partial readings, 2 a precondition failed,
3 a step could not be undone.
"""
import argparse
import datetime
import importlib.util
import json
import os
import re
import subprocess
import sys
import tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
SCRIPTS = os.path.dirname(HERE)
REPO = os.path.dirname(SCRIPTS)
PLAN = os.path.join(HERE, "nav-plan.json")
PROBE = os.path.join(HERE, "locale-nav.swift")
FIXTURE = os.environ.get("LPM_LOCALE_FIXTURE") or os.path.expanduser(
    "~/.hermes/cache/logic-cto/impl-logic13/R11/fixture/QualFixtureR11.logicx")


def _load(name, path):
    spec = importlib.util.spec_from_file_location(name, path)
    module = importlib.util.module_from_spec(spec)
    sys.modules[name] = module
    spec.loader.exec_module(module)
    return module


# The publishing agent must resolve the same action again without touching Logic.
evidence = _load("nav_evidence", os.path.join(SCRIPTS, "census_evidence.py"))
fold, resolve, open_spec = evidence.fold, evidence.resolve, evidence.open_spec


# --------------------------------------------------------------------------------------------------
# THE WAY BACK
# --------------------------------------------------------------------------------------------------
def project_mtime(fixture=FIXTURE):
    """The newest modification time (ns) of anything in the project package: a navigation must not move it."""
    newest = 0
    for root, _dirs, files in os.walk(fixture):
        for name in files + [""]:
            try:
                newest = max(newest, os.stat(os.path.join(root, name) if name else root).st_mtime_ns)
            except OSError:
                continue
    return newest


def compile_probe(out_dir):
    binary = os.path.join(out_dir, "locale-nav")
    main = os.path.join(out_dir, "main.swift")
    os.symlink(PROBE, main)
    built = subprocess.run(["swiftc", "-O", main, os.path.join(HERE, "locale_probe_identity.swift"),
                            os.path.join(HERE, "locale_surface_identity.swift"),
                            "-o", binary], capture_output=True, text=True)
    if built.returncode != 0:
        raise RuntimeError(f"cannot compile the navigation probe: {built.stderr.strip()[:300]}")
    return binary


def windows(binary):
    done = subprocess.run([binary, "--windows"], capture_output=True, text=True)
    if done.returncode != 0:
        raise RuntimeError(f"cannot read the window set: {done.stderr.strip()[:200]}")
    return json.loads(done.stdout)


def run_step(binary, spec, scratch, fixture=FIXTURE, runner=subprocess.run):
    """One step. Returns the step's result dict; `restored` is only true if windows AND mtime are equal."""
    before_windows, before_mtime = windows(binary), project_mtime(fixture)
    if (len(before_windows) != 1 or before_windows[0].get("role") != "AXWindow"
            or before_windows[0].get("subrole") != "AXStandardWindow" or before_mtime <= 0):
        raise RuntimeError("expected one project window and a readable fixture before navigation")
    path = os.path.join(scratch, "spec.json")
    with open(path, "w", encoding="utf-8") as handle:
        json.dump(spec, handle, ensure_ascii=False)
    done = runner([binary, path], capture_output=True, text=True)
    try:
        result = json.loads(done.stdout)
        if done.returncode != 0:
            result["restored"] = False
    except ValueError:
        result = {"opened": False, "restored": False, "error": f"the probe printed no result ({done.returncode}): "
                  f"{done.stderr.strip()[:200]}", "census": [], "appeared": [], "closed_by": []}
    # The probe already waited for its own exact handle to disappear.
    # A second surface here is new evidence, even if it disappears a moment later.
    after_windows = windows(binary)
    after_mtime = project_mtime(fixture)
    result["restored"] = (result.get("restored") is True and result.get("before") == before_windows
                          and result.get("after") == before_windows and after_windows == before_windows)
    result["project_untouched"] = after_mtime == before_mtime
    result["windows_before"], result["windows_after"] = before_windows, after_windows
    return result


# --------------------------------------------------------------------------------------------------
# THE CENSUS
# --------------------------------------------------------------------------------------------------
def run(locale, plan, census, labels, binary, scratch, only=None, fixture=FIXTURE, out=print, runner=subprocess.run):
    """Run every step; return `(rows, reports, ok)`. Stops at the first step that was not undone."""
    rows, reports = [], []
    plan = evidence.selected_plan(plan, only)
    resolved = []
    for step in plan["steps"]:
        spec, why = open_spec(step, census, labels, plan.get("menu_titles"))
        action = {"id": step["id"], "surface": step["surface"], "plan": step, "target": spec}
        if spec is None:
            reports.append(dict(action, status="UNRESOLVED", rows=0))
            out(f"  UNRESOLVED {step['id']}: {why}")
        else:
            resolved.append((step, spec, action))
    if reports:
        return [], reports, False
    for step, spec, action in resolved:
        result = run_step(binary, spec, scratch, fixture, runner)
        for gap in result.get("gaps", []):
            out(f"  GAP {step['id']}: {gap}")
        if result.get("closed_by"):
            out(f"  {step['id']} closed_by={result['closed_by']} restored={result['restored']}")
        opened = result.get("opened") is True and not result.get("error")
        status = "OPENED" if opened else "NOT OPENED"
        if opened and result["census"] and not evidence.matched_surface(
                spec, result["census"], result.get("appeared"), result.get("closed_by")):
            result = dict(result, restored=False, error="Unexpected surface or close action")
        readings = evidence.publishable_rows(spec, result["census"]) if opened and result["restored"] else []
        appeared = [{k: readings[0].get(k) or "" for k in ("role", "subrole", "title")}] if readings else []
        report = {**action, "status": status, "rows": len(readings),
                  "restored": result["restored"], "project_untouched": result["project_untouched"],
                  "closed_by": result.get("closed_by"), "appeared": appeared, "error": result.get("error")}
        reports.append(report)
        out(f"  {status:10s} {step['id']}: {len(result['census'])} rows, restored={result['restored']}, "
            f"project untouched={result['project_untouched']}" + (f", {result['error']}" if result.get("error") else ""))
        if not (result["restored"] and result["project_untouched"]):
            report["status"] = "NOT RESTORED"
            out(f"    windows before={json.dumps(result.get('windows_before'), ensure_ascii=False)} "
                f"after={json.dumps(result.get('windows_after'), ensure_ascii=False)} "
                f"closed_by={json.dumps(result.get('closed_by'), ensure_ascii=False)}")
            return rows, reports, False
        if spec["open"].get("deferredTitle") and result.get("error") == "Menu command unavailable":
            report["status"] = "UNRESOLVED"
            return [], reports, False
        if opened:
            rows.extend(dict(row, step=step["id"]) for row in readings)
    return rows, reports, True


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    parser.add_argument("locale")
    parser.add_argument("--write", action="store_true")
    parser.add_argument("--confirm", action="store_true")
    parser.add_argument("--steps")
    parser.add_argument("--list", action="store_true")
    parser.add_argument("--compare", action="store_true")
    parser.add_argument("--record", help="compare exactly this saved navigation record ID")
    args = parser.parse_args(argv)
    if args.compare and (args.list or args.write or args.confirm):
        parser.error("--compare cannot be combined with --list, --write or --confirm")
    if args.record is not None and (not args.compare or args.steps is not None):
        parser.error("--record requires --compare and takes its steps from the saved rows")
    with open(PLAN, encoding="utf-8") as handle:
        plan = json.load(handle)
    listed = plan
    if args.steps is not None:
        try:
            listed = evidence.selected_plan(plan, set(args.steps.split(",")))
        except ValueError as error:
            print(f"REFUSED: {error}")
            return 2
    if args.list:
        for step in listed["steps"]:
            print(f"{step['id']:24s} {step['surface']:26s} {json.dumps(step['open'], ensure_ascii=False)}")
        return 0
    sys.path.insert(0, HERE)
    import live_lock
    ok, release = live_lock.take(f"nav-census {args.locale}")
    if not ok:
        print(f"REFUSED: {release}")
        return 2
    try:
        return _run_navigation_plan(args, plan)
    finally:
        release()


def _run_navigation_plan(args, plan):
    labels_mod = _load("nav_labels", os.path.join(SCRIPTS, "locale_labels.py"))
    declared = labels_mod.declared_logic(os.path.join(REPO, "Sources", "LogicProMCP", "Accessibility", "AXLocalePolicy.swift"))
    try:
        probe = _load("compare_menu", os.path.join(HERE, "label-census.py"))
        records = probe._records()
        requested = set(args.steps.split(",")) if args.steps else None
        chosen = evidence.selected_plan(plan, requested)
        if args.compare:
            selected = None
            if requested:
                selected = {}
                for step in chosen["steps"]:
                    selected.setdefault(step["surface"], set()).add(step["id"])
            expected = records.saved_strings(REPO, args.locale, declared, "navigation", selected, args.record,
                                             steps=plan["steps"])
            if args.record is not None:
                chosen = evidence.selected_plan(plan, {name for _, name in expected})
            # A comparison also needs a fresh, process-bound menu. Retain its
            # private receipt only. No observation is filed by this path.
            census = probe.live_capture(args.locale, REPO, labels_mod, True)
        else:
            census = evidence.latest_menu(REPO, args.locale, declared, records.complete_capture)
        plan = chosen
    except (RuntimeError, OSError, ValueError, TypeError, KeyError, IndexError) as error:
        print(f"PRECONDITION: {error}")
        return 2
    if census is None:
        print(f"PRECONDITION: no navigation-free census of {args.locale} on Logic {declared['version']} "
              f"({declared['build']}); `label-census.py run {args.locale} --write` first -- the menu paths come from it")
        return 2
    process = census["host"].get("process", "")
    if not evidence.current_process(census["host"]):
        print("PRECONDITION: first capture the current Logic process with label-census.py run")
        return 2
    # Every probe, including both window reads around each action, checks this before it can press.
    try:
        evidence.retained_menu(REPO, census)
    except (KeyError, TypeError, OSError, ValueError) as exc:
        print(f"PRECONDITION: invalid source menu: {exc}")
        return 2
    os.environ["LPM_CENSUS_PROCESS"] = process
    os.environ["LPM_CENSUS_VERSION"] = census["host"]["version"]
    os.environ["LPM_CENSUS_BUILD"] = census["host"]["build"]
    if not os.path.isdir(FIXTURE):
        print(f"PRECONDITION: fixture {FIXTURE} does not exist")
        return 2
    labels = labels_mod.load_json()
    with tempfile.TemporaryDirectory() as scratch:
        try:
            binary = compile_probe(scratch)
            print(f"navigation census, {args.locale}, {len(plan['steps'])} step(s) planned")
            rows, reports, ok = run(args.locale, plan, census, labels, binary, scratch)
        except RuntimeError as exc:
            print(f"PRECONDITION: {exc}")
            return 2
    if not ok:
        if any(report["status"] == "UNRESOLVED" for report in reports):
            print("PRECONDITION: unresolved navigation plan, nothing filed")
            return 2
        print("A STEP WAS NOT UNDONE: nothing is filed. Restore Logic by hand before anything else runs.")
        return 3
    fields = ("id", "surface", "plan", "target", "status", "rows", "restored", "project_untouched",
              "appeared", "closed_by")
    doc = {"kind": "navigation", "host": dict(census["host"]), "menu_bar": [], "census": rows,
           "steps": [{k: r[k] for k in fields if k in r} for r in reports]}
    gaps = evidence.navigation_gaps(doc, plan, census, labels)
    if gaps:
        print("HOLD: no reading for " + ", ".join(gaps))
    status = 10 if gaps else 0
    if args.compare:
        result = records.compare_strings(args.locale, expected, evidence.publishable(doc)["census"], by_step=True)
        return result or (2 if gaps else 0)
    if not args.write:
        print(f"{len(rows)} rows from {sum(1 for r in reports if r['status'] == 'OPENED')} surface(s); not filed (no --write)")
        return status
    try:
        evidence.retain_live_navigation(REPO, doc, census, labels)
    except (OSError, KeyError, ValueError) as error:
        print(f"REFUSED: cannot retain the navigation context: {error}")
        return 2
    with tempfile.TemporaryDirectory() as scratch:
        path = os.path.join(scratch, "navigation.census.json")
        with open(path, "w", encoding="utf-8") as handle:
            json.dump(doc, handle, ensure_ascii=False)
        done = subprocess.run([sys.executable, os.path.join(HERE, "label-census.py"), "ingest", args.locale, path,
                               "--write"] + (["--confirm"] if args.confirm else []))
    return done.returncode or status


if __name__ == "__main__":
    sys.exit(main())
