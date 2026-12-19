"""After a Logic update: which flows must be measured again.

    python3 -m Scripts.ui_flows.worklist --crawl-plan
    python3 -m Scripts.ui_flows.worklist --old <snapshots of the old version> --new <snapshots of the new one> \\
        [--old-labels <ui-labels.json as of the old version>]

Snapshots are AXSnapshot.Document files (what AtlasCapture writes; Tests/Fixtures/AX holds recorded
ones). Each flow's `find` is resolved in the old and the new snapshot of its scope and the two are
compared. The answer is fail-closed, like AtlasDiff: a flow no snapshot pair covers is `uncovered`,
never stable.
"""
from __future__ import annotations

import argparse
import json
import sys
from pathlib import Path

from . import registry as registry_module
from .executor import Unresolved, _apply_steps
from .registry import Registry, normalize
from .tree import Node, TreeBackend, from_snapshot


def _scope_ids(registry: Registry, document: dict) -> list[str]:
    """Registry scopes a snapshot document is a capture of."""
    out = []
    for scope_id, scope in registry.scopes.items():
        key = scope["snapshot_scope"]
        if key is None:
            continue
        if key == "window":
            if document["scope"] == "window":
                out.append(scope_id)
        elif normalize(document["scope"]) in registry.variants(key):
            out.append(scope_id)
    return out


def _fingerprint(registry: Registry, flow: dict, root: Node, steps: list[dict]) -> frozenset | None:
    """Where and what the control is in one snapshot, or None when the find does not land."""
    try:
        found = _apply_steps(registry, TreeBackend([root]), [root], steps, {}, "snapshot")
    except Unresolved:
        return None
    marks = set()
    for node in found:
        path, ancestor = [], node.parent
        while ancestor is not None:
            path.append(ancestor.role)
            ancestor = ancestor.parent
        marks.add((tuple(path), node.subrole, node.attrs.get("valueRange"), node.identifier))
    return frozenset(marks)


def _index(registry: Registry, documents: list[dict]) -> dict[tuple[str, str], Node]:
    return {(scope_id, document["locale"]): from_snapshot(document)
            for document in documents for scope_id in _scope_ids(registry, document)}


def worklist(registry: Registry, old: list[dict], new: list[dict], old_labels: dict | None = None) -> dict:
    before, after = _index(registry, old), _index(registry, new)
    changed_labels = set()
    if old_labels is not None:
        then = Registry(registry.doc, old_labels, [])
        for key in set(old_labels["labels"]) | set(registry._labels):
            if key not in old_labels["labels"] or key not in registry._labels or then.variants(key) != registry.variants(key):
                changed_labels.add(key)
    remeasure, stable, uncovered = [], [], []
    for flow_id, flow in sorted(registry.flows.items()):
        reasons = [f"label_changed:{key}" for key in sorted(registry.label_keys(flow_id) & changed_labels)]
        find = flow["find"]
        compared = False
        if find and "menu" not in find:
            scope = registry.scopes[find["scope"]]
            # A capture of the scope itself, else a whole-window capture the scope's own steps lead into.
            sources = [(find["scope"], find.get("steps", []))]
            if scope["window"] and scope["window"].get("main") and scope["snapshot_scope"] != "window":
                sources += [(other, scope["steps"] + find.get("steps", []))
                            for other, entry in registry.scopes.items() if entry["snapshot_scope"] == "window"]
            for scope_id, steps in sources:
                for (candidate, locale), old_root in sorted(before.items(), key=lambda item: item[0]):
                    if candidate != scope_id or (candidate, locale) not in after:
                        continue
                    was = _fingerprint(registry, flow, old_root, steps)
                    now = _fingerprint(registry, flow, after[(candidate, locale)], steps)
                    if was is None and now is None:
                        continue
                    compared = True
                    if now is None:
                        reasons.append(f"missing:{locale}")
                    elif was is None:
                        reasons.append(f"appeared:{locale}")
                    elif {m[0] for m in was} != {m[0] for m in now}:
                        reasons.append(f"moved:{locale}")
                    elif was != now:
                        reasons.append(f"attributes_changed:{locale}")
                if compared:
                    break
        if reasons:
            remeasure.append({"flow": flow_id, "reasons": sorted(set(reasons))})
        elif compared:
            stable.append(flow_id)
        else:
            uncovered.append(flow_id)

    def versions(documents: list[dict]) -> list[str]:
        return sorted({d["logicVersion"] for d in documents})

    return {"from": versions(old), "to": versions(new), "remeasure": remeasure, "uncovered": uncovered,
            "stable": stable}


def crawl_plan(registry: Registry) -> list[dict]:
    """The recrawl spec: one capture per scope, and for a scope that cannot be captured yet, why."""
    plan = []
    for scope_id, scope in sorted(registry.scopes.items()):
        key = scope["snapshot_scope"]
        flows = sorted(f for f, flow in registry.flows.items() if (flow["find"] or {}).get("scope") == scope_id)
        entry = {"scope": scope_id, "opened_by": scope["opened_by"], "flows": len(flows)}
        if key is None:
            entry["capture"] = None
            entry["why_not"] = ("menus are read from the menu bar census, not a snapshot" if scope["window"] is None
                                else "--ax-snapshot captures the main window only; this scope needs a window selector")
        else:
            # --ax-snapshot-scope takes `window`, `control-bar`, or the group's description in the running locale.
            entry["capture"] = {"ax_snapshot_scope": "window" if key == "window" else
                                "control-bar" if key == "controlBarGroupLabel" else {"label": key}}
        plan.append(entry)
    return plan


def _documents(paths: list[str]) -> list[dict]:
    files = []
    for raw in paths:
        path = Path(raw)
        files += sorted(path.glob("*.json")) if path.is_dir() else [path]
    return [json.loads(f.read_text(encoding="utf-8")) for f in files]


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--crawl-plan", action="store_true", help="print what to capture per scope and stop")
    parser.add_argument("--old", nargs="+")
    parser.add_argument("--new", nargs="+")
    parser.add_argument("--old-labels")
    args = parser.parse_args(argv[1:])
    if args.crawl_plan:
        json.dump(crawl_plan(registry_module.load()), sys.stdout, ensure_ascii=False, indent=1)
        return 0
    if not (args.old and args.new):
        parser.error("--old and --new are required")
    labels = json.loads(Path(args.old_labels).read_text(encoding="utf-8")) if args.old_labels else None
    report = worklist(registry_module.load(), _documents(args.old), _documents(args.new), labels)
    json.dump(report, sys.stdout, ensure_ascii=False, indent=1)
    print(f"\nre-measure {len(report['remeasure'])}, uncovered {len(report['uncovered'])}, "
          f"stable {len(report['stable'])}", file=sys.stderr)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
