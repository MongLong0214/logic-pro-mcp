"""Measure which registry paths work, one evidence record per path.

    python3 -m Scripts.ui_flows.measure --dry-run [--flows track.set_mute,...] [--params params.json]
    python3 -m Scripts.ui_flows.measure --backend pkg.module:factory --params params.json \\
        --logic-version 13.0 --logic-build 7801 --locale ko-KR --write

Per flow: resolve the control, list its AX action names, check whether AXValue is settable, then
drive every path on its own with readback. `--params` maps a flow id to
{"params": {...}, "cycle": {"value": [1, 0]}}; `cycle` alternates a parameter across paths so each
path has a real change to make, and the first value seen is restored at the end.
"""
from __future__ import annotations

import argparse
import datetime
import importlib
import json
import sys
import time
from dataclasses import dataclass
from pathlib import Path
from typing import Callable

from . import registry as registry_module
from .backend import Backend
from .executor import Unresolved, resolve, run
from .registry import Registry

def RUNNABLE(kind: str) -> bool:
    """The Swift-only handler kind has nothing an executor can drive."""
    return kind != "ax_handler"


@dataclass(frozen=True)
class Context:
    logic_version: str
    logic_build: str
    locale: str
    date: str


def needed_params(registry: Registry, flow_id: str) -> list[str]:
    flow, names = registry.flows[flow_id], set()

    def walk(value):
        if isinstance(value, dict):
            if set(value) == {"param"}:
                names.add(value["param"])
            for inner in value.values():
                walk(inner)
        elif isinstance(value, list):
            for inner in value:
                walk(inner)

    walk(flow)
    if flow["find"]:
        walk(registry.scopes[flow["find"]["scope"]])
    return sorted(names)


def plan(registry: Registry, flow_ids: list[str], specs: dict) -> list[dict]:
    """The dry run: what a live run would drive, and what it cannot drive yet and why."""
    out = []
    for flow_id in flow_ids:
        flow = registry.flows[flow_id]
        needs = needed_params(registry, flow_id)
        have = specs.get(flow_id, {})
        given = set(have.get("params", {})) | set(have.get("cycle", {}))
        steps = [{"path": i, "kind": p["kind"], "status": p["status"], "runnable": RUNNABLE(p["kind"])}
                 for i, p in enumerate(flow["paths"])]
        if flow["fallback"]:
            steps.append({"path": len(flow["paths"]), "kind": "click", "status": "fallback", "runnable": True})
        skip = None
        if not any(s["runnable"] for s in steps):
            skip = "no executable path: decompose the Swift handler first"
        elif flow["readback"] is None:
            skip = "no readback: a path could be sent but not judged"
        elif set(needs) - given:
            skip = f"missing params {sorted(set(needs) - given)}"
        out.append({"flow": flow_id, "needs_params": needs, "skip": skip, "steps": steps})
    return out


def measure_flow(registry: Registry, backend: Backend, flow_id: str, spec: dict, context: Context,
                 sleep: Callable[[float], None]) -> list[dict]:
    flow = registry.flows[flow_id]
    base = dict(spec.get("params", {}))
    cycle = spec.get("cycle", {})
    stamp = {"logic_version": context.logic_version, "logic_build": context.logic_build,
             "locale": context.locale, "date": context.date, "source": "measure.py"}

    def record(label: str, path: int | None, kind: str, outcome: str, **more) -> dict:
        return {"id": f"{context.date}/{context.locale}/{context.logic_version}/{flow_id}#{label}",
                "flow": flow_id, "path": path, "kind": kind, "outcome": outcome, **stamp, **more}

    def params_for(step: int) -> dict:
        return {**base, **{name: values[step % len(values)] for name, values in cycle.items()}}

    records = []
    initial = None
    if flow["find"]:
        try:
            element = resolve(registry, backend, flow["find"], params_for(0))
            frame, window = backend.frame(element), None
            node = element
            while backend.parent(node) is not None:
                node = backend.parent(node)
            if backend.frame(node):
                window = [backend.frame(node).w, backend.frame(node).h]
            if flow["readback"] and flow["readback"].get("attribute") and not flow["readback"].get("find"):
                initial = backend.attr(element, flow["readback"]["attribute"])
            records.append(record("inspect", None, "inspect", "resolved", actions=sorted(backend.actions(element)),
                                  value_settable=backend.settable(element, "AXValue"), window=window,
                                  control=frame.as_list() if frame else None))
        except Unresolved as error:
            records.append(record("inspect", None, "inspect", error.reason, detail=error.detail))
    steps = [(i, p["kind"]) for i, p in enumerate(flow["paths"])]
    if flow["fallback"]:
        steps.append((len(flow["paths"]), "click"))
    driven = 0
    for index, kind in steps:
        if not RUNNABLE(kind):
            continue
        result = run(registry, flow_id, params_for(driven), backend, only_path=index, sleep=sleep)
        status = result.attempts[0].status if result.attempts else result.outcome
        if result.outcome == "ok":
            outcome, driven = "ok", driven + 1
        elif result.outcome in ("already", "sent_unverified", "precondition_failed"):
            outcome = "not_measured"
        elif status in ("unavailable", "unsupported", "needs_frontmost"):
            outcome = "unavailable"
        else:
            outcome = "fail"
        records.append(record(str(index), index, kind, outcome, detail=status, observed=result.observed,
                              frames=result.frames or None))
    if cycle and initial is not None and driven:
        # Put the control back where it was found, through whichever path works.
        restore = {**base, **{name: initial for name in cycle}}
        result = run(registry, flow_id, restore, backend, sleep=sleep)
        records.append(record("restore", None, "restore", "ok" if result.ok else "fail", observed=result.observed))
    return records


def measure(registry: Registry, backend: Backend, flow_ids: list[str], specs: dict, context: Context,
            sleep: Callable[[float], None]) -> list[dict]:
    records = []
    for step in plan(registry, flow_ids, specs):
        if step["skip"] is None:
            records += measure_flow(registry, backend, step["flow"], specs.get(step["flow"], {}), context, sleep)
    return records


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--dry-run", action="store_true")
    parser.add_argument("--flows", default="")
    parser.add_argument("--params")
    parser.add_argument("--backend", help="module:factory returning a Backend (the live bridge)")
    parser.add_argument("--logic-version")
    parser.add_argument("--logic-build")
    parser.add_argument("--locale")
    parser.add_argument("--date", default=datetime.date.today().isoformat())
    parser.add_argument("--write", action="store_true", help="append evidence and update path statuses")
    args = parser.parse_args(argv[1:])
    registry = registry_module.load()
    flow_ids = [f for f in args.flows.split(",") if f] or sorted(registry.flows)
    unknown = [f for f in flow_ids if f not in registry.flows]
    if unknown:
        parser.error(f"unknown flows {unknown}")
    specs = json.loads(Path(args.params).read_text(encoding="utf-8")) if args.params else {}
    if args.dry_run or not args.backend:
        steps = plan(registry, flow_ids, specs)
        json.dump(steps, sys.stdout, ensure_ascii=False, indent=1)
        print(f"\n{sum(s['skip'] is None for s in steps)} of {len(steps)} flows would be measured", file=sys.stderr)
        return 0
    if not (args.logic_version and args.logic_build and args.locale):
        parser.error("a measurement names --logic-version, --logic-build and --locale")
    module, _, factory = args.backend.partition(":")
    backend = getattr(importlib.import_module(module), factory)()
    records = measure(registry, backend, flow_ids, specs,
                      Context(args.logic_version, args.logic_build, args.locale, args.date), time.sleep)
    if args.write:
        kept = [r for r in registry.evidence.values() if r["id"] not in {n["id"] for n in records}]
        registry_module.EVIDENCE.write_text(
            "".join(json.dumps(r, ensure_ascii=False) + "\n" for r in kept + records), encoding="utf-8")
        fresh = registry_module.load()
        registry_module.apply_evidence(fresh)
        registry_module.write(fresh.doc)
    json.dump(records, sys.stdout, ensure_ascii=False, indent=1)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
