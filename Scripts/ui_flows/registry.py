"""Load, validate and maintain docs/ui-flows.json.

    python3 -m Scripts.ui_flows.registry check          # schema + cross references + routing table
    python3 -m Scripts.ui_flows.registry sync-routes    # add a stub flow for every new routing-table row
    python3 -m Scripts.ui_flows.registry apply-evidence # copy measured outcomes onto the paths
"""
from __future__ import annotations

import json
import re
import sys
import unicodedata
from pathlib import Path

REPO = Path(__file__).resolve().parents[2]
FLOWS = REPO / "docs" / "ui-flows.json"
SCHEMA = REPO / "docs" / "ui-flows.schema.json"
EVIDENCE = REPO / "docs" / "ui-flows-evidence.jsonl"
LABELS = REPO / "docs" / "locale" / "ui-labels.json"
ROUTES = REPO / "Sources" / "LogicProMCP" / "Channels" / "RoutingTable.swift"

#: Swift ChannelID case -> the path kind a routing-table row seeds. Raw MIDI sends (CoreMIDI alone)
#: and AppleScript app-level verbs are not UI paths, so a row needs one of UI_CHANNELS to get a flow.
CHANNEL_KIND = {
    "accessibility": "ax_handler",
    "mcu": "mcu",
    "midiKeyCommands": "midi_key_command",
    "cgEvent": "key_command",
    "coreMIDI": "core_midi",
    "appleScript": "applescript",
    "scripter": "scripter",
    "osc": "osc",
}
UI_CHANNELS = {"accessibility", "mcu", "midiKeyCommands", "cgEvent"}
#: Every evidence record states where, when and on what it was observed; null where the source did not say.
EVIDENCE_KEYS = {"id", "flow", "path", "kind", "outcome", "logic_version", "logic_build", "locale", "date", "source"}
#: The kinds that stand for the Accessibility channel once a handler is decomposed.
AX_KINDS = {"ax_handler", "ax_set_value", "ax_action"}


def normalize(text: str) -> str:
    """The comparison form of a label: NFC, no-break space folded, case folded."""
    return unicodedata.normalize("NFC", text).replace(" ", " ").casefold()


class Registry:
    def __init__(self, doc: dict, labels: dict, evidence: list[dict]):
        self.doc = doc
        self.flows: dict[str, dict] = doc["flows"]
        self.scopes: dict[str, dict] = doc["scopes"]
        self.pending: dict[str, dict] = doc["pending_labels"]
        self._labels = labels["labels"]
        self.evidence = {record["id"]: record for record in evidence}

    def has_label(self, key: str) -> bool:
        return key in self._labels or key in self.pending

    def variants(self, key: str) -> list[str]:
        """Every spelling of a label key, normalized. ui-labels.json first, pending labels second."""
        if key in self._labels:
            entry = self._labels[key]
            raw = [entry["canonical"], *entry["variants"]]
        else:
            raw = [text for texts in self.pending[key]["variants"].values() for text in texts]
        return sorted({normalize(text) for text in raw if text})

    def known_label_texts(self) -> set[str]:
        out = set()
        for key in [*self._labels, *self.pending]:
            out.update(self.variants(key))
        return out

    def label_keys(self, flow_id: str) -> set[str]:
        """Label keys a flow depends on, through its scope, find, readback and expected value."""
        flow = self.flows[flow_id]
        keys: set[str] = set()

        def walk(value):
            if isinstance(value, dict):
                for name, inner in value.items():
                    if name in ("label", "title_label") and isinstance(inner, str):
                        keys.add(inner)
                    elif name == "menu":
                        keys.update(inner)
                    else:
                        walk(inner)
            elif isinstance(value, list):
                for inner in value:
                    walk(inner)

        walk({k: flow.get(k) for k in ("find", "readback", "preconditions")})
        scope = (flow.get("find") or {}).get("scope")
        if scope:
            walk(self.scopes[scope])
        return keys


def load(flows: Path = FLOWS, labels: Path = LABELS, evidence: Path = EVIDENCE) -> Registry:
    records = [json.loads(line) for line in evidence.read_text(encoding="utf-8").splitlines() if line.strip()]
    return Registry(json.loads(flows.read_text(encoding="utf-8")),
                    json.loads(labels.read_text(encoding="utf-8")), records)


# --- structural validation: a small JSON Schema subset, so the schema file is the one definition ---

def schema_errors(value, schema: dict, root: dict | None = None, at: str = "$") -> list[str]:
    root = root or schema
    if "$ref" in schema:
        target = root
        for part in schema["$ref"].removeprefix("#/").split("/"):
            target = target[part]
        return schema_errors(value, target, root, at)
    if "oneOf" in schema:
        if sum(not schema_errors(value, option, root, at) for option in schema["oneOf"]) != 1:
            return [f"{at}: matches none or several of the allowed shapes"]
        return []
    errors: list[str] = []
    kinds = schema.get("type")
    if kinds:
        python = {"object": dict, "array": list, "string": str, "boolean": bool, "null": type(None),
                  "integer": int, "number": (int, float)}
        allowed = [kinds] if isinstance(kinds, str) else kinds
        if not any(isinstance(value, python[k]) and not (k in ("integer", "number") and isinstance(value, bool))
                   for k in allowed):
            return [f"{at}: expected {' or '.join(allowed)}"]
    if "enum" in schema and value not in schema["enum"]:
        errors.append(f"{at}: {value!r} is not one of {schema['enum']}")
    if isinstance(value, str) and "pattern" in schema and not re.search(schema["pattern"], value):
        errors.append(f"{at}: {value!r} does not match {schema['pattern']}")
    if isinstance(value, dict):
        properties = schema.get("properties", {})
        for name in schema.get("required", []):
            if name not in value:
                errors.append(f"{at}: missing {name}")
        extra = schema.get("additionalProperties", True)
        for name, inner in value.items():
            if name in properties:
                errors += schema_errors(inner, properties[name], root, f"{at}.{name}")
            elif isinstance(extra, dict):
                errors += schema_errors(inner, extra, root, f"{at}.{name}")
            elif extra is False:
                errors.append(f"{at}: unknown key {name}")
        if "propertyNames" in schema:
            for name in value:
                errors += schema_errors(name, schema["propertyNames"], root, f"{at}.<{name}>")
    if isinstance(value, list) and "items" in schema:
        for index, inner in enumerate(value):
            errors += schema_errors(inner, schema["items"], root, f"{at}[{index}]")
    return errors


def reference_errors(registry: Registry) -> list[str]:
    """What the schema cannot say: every reference in the registry lands on something."""
    errors: list[str] = []
    for key in registry.pending:
        if key in registry._labels:
            errors.append(f"pending label {key} is now in ui-labels.json; delete the pending copy")
    vocabulary = registry.doc["ax_vocabulary"]

    def check_step(step: dict, where: str):
        if step.get("role") and step["role"] not in vocabulary["roles"]:
            errors.append(f"{where}: role {step['role']} is not in ax_vocabulary.roles")
        for name in ("label", "title_label"):
            if step.get(name) and not registry.has_label(step[name]):
                errors.append(f"{where}: unknown label key {step[name]}")
        if step.get("attribute") and step["attribute"] not in vocabulary["attributes"]:
            errors.append(f"{where}: attribute {step['attribute']} is not in ax_vocabulary.attributes")

    for scope_id, scope in registry.scopes.items():
        for part in ("window",):
            if scope.get(part):
                check_step(scope[part], f"scope {scope_id}")
        for step in scope.get("steps", []):
            check_step(step, f"scope {scope_id}")
        if scope.get("opened_by") and scope["opened_by"] not in registry.flows:
            errors.append(f"scope {scope_id}: opened_by names no flow")
    for flow_id, flow in registry.flows.items():
        find = flow.get("find")
        if find:
            if find["scope"] not in registry.scopes:
                errors.append(f"{flow_id}: unknown scope {find['scope']}")
            for key in find.get("menu", []):
                if not registry.has_label(key):
                    errors.append(f"{flow_id}: unknown label key {key}")
            for step in find.get("steps", []):
                check_step(step, flow_id)
        for index, path in enumerate(flow["paths"]):
            where = f"{flow_id} path {index} ({path['kind']})"
            if path["kind"] in ("ax_set_value", "ax_action") and not find:
                errors.append(f"{where}: an AX path needs find")
            if path.get("action") and path["action"] not in vocabulary["actions"]:
                errors.append(f"{where}: action {path['action']} is not in ax_vocabulary.actions")
            if path.get("attribute") and path["attribute"] not in vocabulary["attributes"]:
                errors.append(f"{where}: attribute {path['attribute']} is not in ax_vocabulary.attributes")
            if (path["status"] == "unmeasured") != (path.get("evidence") is None):
                errors.append(f"{where}: a measured path names its evidence and an unmeasured one names none")
            elif path.get("evidence") and path["evidence"] not in registry.evidence:
                errors.append(f"{where}: evidence {path['evidence']} is not in ui-flows-evidence.jsonl")
            elif path.get("evidence"):
                record = registry.evidence[path["evidence"]]
                if (record["flow"], record["kind"]) != (flow_id, path["kind"]):
                    errors.append(f"{where}: evidence {record['id']} measured {record['flow']} {record['kind']}")
                elif (path["status"] == "measured_ok") != (record["outcome"] == "ok"):
                    errors.append(f"{where}: status {path['status']} contradicts evidence outcome {record['outcome']}")
        if flow.get("fallback") and not find:
            errors.append(f"{flow_id}: a click fallback needs find")
        readback = flow.get("readback")
        if readback:
            if readback.get("find"):
                if readback["find"]["scope"] not in registry.scopes:
                    errors.append(f"{flow_id}: readback names unknown scope")
                for step in readback["find"].get("steps", []):
                    check_step(step, f"{flow_id} readback")
            elif readback.get("attribute") and not find:
                errors.append(f"{flow_id}: readback of the control needs find")
            if readback.get("attribute") and readback["attribute"] not in vocabulary["attributes"]:
                errors.append(f"{flow_id}: readback attribute is not in ax_vocabulary.attributes")
            expect = readback.get("expect")
            if isinstance(expect, dict) and "label" in expect and not registry.has_label(expect["label"]):
                errors.append(f"{flow_id}: unknown expected label {expect['label']}")
            present = readback.get("scope_present")
            if present and present["scope"] not in registry.scopes:
                errors.append(f"{flow_id}: readback names unknown scope {present['scope']}")
    table = routes()
    for flow_id, flow in registry.flows.items():
        for use in flow["used_by"]:
            if use.startswith("route:") and use[len("route:"):] not in table:
                errors.append(f"{flow_id}: used_by {use} names no routing-table row")
    for record in registry.evidence.values():
        missing = EVIDENCE_KEYS - set(record)
        if missing:
            errors.append(f"evidence {record['id']}: missing {sorted(missing)}")
        if record["flow"] not in registry.flows:
            errors.append(f"evidence {record['id']}: unknown flow {record['flow']}")
    return errors


# --- the routing table is where the product declares an operation; the registry must cover it ---

def routes(source: Path = ROUTES) -> dict[str, list[str]]:
    text = re.sub(r"//.*", "", source.read_text(encoding="utf-8"))
    table: dict[str, list[str]] = {}
    for op, channels in re.findall(r'"([a-z_.0-9]+)":\s*\[([^\]]*)\]', text):
        table[op] = re.findall(r"\.(\w+)", channels)
    return table


def ui_routes(source: Path = ROUTES) -> dict[str, list[str]]:
    return {op: channels for op, channels in routes(source).items() if UI_CHANNELS & set(channels)}


def route_kinds(paths: list[dict]) -> list[str]:
    """A flow's paths as the routing table would spell them: AX kinds collapse to one rung."""
    out: list[str] = []
    for path in paths:
        kind = "ax_handler" if path["kind"] in AX_KINDS else path["kind"]
        if not out or out[-1] != kind:
            out.append(kind)
    return out


def route_errors(registry: Registry, source: Path = ROUTES) -> list[str]:
    errors = []
    table = ui_routes(source)
    for op, channels in table.items():
        flow = registry.flows.get(op)
        if flow is None:
            errors.append(f"routing table row {op} has no flow; run registry sync-routes")
            continue
        want = [CHANNEL_KIND[c] for c in channels]
        # OSC is outside UI_CHANNELS: a flow may carry an OSC path the row lacks, but a row that
        # routes through OSC must have it, in its place.
        have = [k for k in route_kinds(flow["paths"]) if k != "osc" or "osc" in want]
        if have != want:
            errors.append(f"{op}: paths {have} disagree with the routing table {want}")
    for flow_id, flow in registry.flows.items():
        if f"route:{flow_id}" in flow["used_by"] and flow_id not in table:
            errors.append(f"{flow_id}: claims a routing-table row that no longer exists")
    return errors


def stub(op: str, channels: list[str]) -> dict:
    return {
        "summary": f"Routed operation {op}; the Swift handler is not decomposed into registry paths yet.",
        "used_by": [f"route:{op}"],
        "preconditions": {"frontmost": False, "document_open": True},
        "find": None,
        "paths": [{"kind": CHANNEL_KIND[c], "status": "unmeasured", "evidence": None} for c in channels],
        "fallback": None,
        "readback": None,
    }


def reconcile(paths: list[dict], channels: list[str]) -> tuple[list[dict], dict[int, int]]:
    """Paths in the routing table's rung order; a rung the flow lacks gets an unmeasured stub.

    Paths keep their data and AX paths keep their order inside the AX rung. Kinds the row does
    not name stay, after the routed ones, for check to report. Returns the old->new index map.
    """
    buckets: dict[str, list[int]] = {}
    for i, path in enumerate(paths):
        buckets.setdefault("ax_handler" if path["kind"] in AX_KINDS else path["kind"], []).append(i)
    order: list[int | dict] = []
    for kind in dict.fromkeys(CHANNEL_KIND[c] for c in channels):
        order += buckets.pop(kind, None) or [{"kind": kind, "status": "unmeasured", "evidence": None}]
    order += [i for rest in buckets.values() for i in rest]
    new = [paths[o] if isinstance(o, int) else o for o in order]
    return new, {o: n for n, o in enumerate(order) if isinstance(o, int)}


def write_evidence(records: list[dict], path: Path = EVIDENCE) -> None:
    path.write_text("".join(json.dumps(r, ensure_ascii=False) + "\n" for r in records), encoding="utf-8")


def check(registry: Registry) -> list[str]:
    schema = json.loads(SCHEMA.read_text(encoding="utf-8"))
    errors = schema_errors(registry.doc, schema)
    return errors or reference_errors(registry) + route_errors(registry)


def write(doc: dict, path: Path = FLOWS) -> None:
    doc["flows"] = dict(sorted(doc["flows"].items()))
    path.write_text(json.dumps(doc, ensure_ascii=False, indent=1) + "\n", encoding="utf-8")


def apply_evidence(registry: Registry) -> int:
    """The newest measure.py record per (flow, path) decides that path's status."""
    changed = 0
    latest: dict[tuple[str, int], dict] = {}
    for record in registry.evidence.values():
        if record["outcome"] in ("ok", "fail") and record.get("path") is not None:
            key = (record["flow"], record["path"])
            if key not in latest or record["date"] >= latest[key]["date"]:
                latest[key] = record
    for (flow_id, index), record in latest.items():
        paths = registry.flows[flow_id]["paths"]
        if index >= len(paths) or paths[index]["kind"] != record["kind"]:
            continue
        status = "measured_ok" if record["outcome"] == "ok" else "measured_fail"
        if (paths[index]["status"], paths[index]["evidence"]) != (status, record["id"]):
            paths[index]["status"], paths[index]["evidence"] = status, record["id"]
            changed += 1
    return changed


def main(argv: list[str]) -> int:
    command = argv[1] if len(argv) > 1 else "check"
    if command not in ("check", "sync-routes", "apply-evidence"):
        print("usage: python3 -m Scripts.ui_flows.registry [check|sync-routes|apply-evidence]", file=sys.stderr)
        return 2
    registry = load()
    if command == "sync-routes":
        added = [op for op in ui_routes() if op not in registry.flows]
        for op in added:
            registry.flows[op] = stub(op, ui_routes()[op])
        reordered = []
        for op, channels in ui_routes().items():
            flow = registry.flows[op]
            flow["paths"], moved = reconcile(flow["paths"], channels)
            if any(o != n for o, n in moved.items()) or len(moved) != len(flow["paths"]):
                reordered.append(op)
                for record in registry.evidence.values():
                    if record["flow"] == op and record.get("path") is not None:
                        record["path"] = moved[record["path"]]
        write(registry.doc)
        write_evidence(list(registry.evidence.values()))
        print(f"added {len(added)} stub flows: {added}; reordered {len(reordered)}: {reordered}")
        return 0
    if command == "apply-evidence":
        print(f"updated {apply_evidence(registry)} paths")
        write(registry.doc)
        return 0
    errors = check(registry)
    for error in errors:
        print(error)
    paths = [p for f in registry.flows.values() for p in f["paths"]]
    print(f"{len(registry.flows)} flows, {len(paths)} paths, "
          f"{sum(p['status'] != 'unmeasured' for p in paths)} measured, {len(errors)} errors")
    return 1 if errors else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
