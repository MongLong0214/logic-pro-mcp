#!/usr/bin/env python3
"""The committed list of everything a campaign did NOT apply, with the reason.

`docs/locale/holds.json` is written by the tools, never by hand. A run that declines to take a reading
(a changed string that is not the label's own canon value, a new variant the canon does not vouch for, a
label whose element role no census row names) records it here, so the decision is a file a reviewer can
read rather than a line in a log that scrolled away. Each locale owns one section and a re-run REPLACES
it: a hold that no longer applies disappears, and a hold that still applies is rewritten identically.

    {"schema": 1, "roles": {label: {roles, basis, census_locale}},
     "holds": {locale: {"changed": {label: {...}}, "new_variant": {label: {...}},
                        "role_undeclared": {label: reason}, "unconfirmed": {label: {...}}}}}
"""
import fcntl
import hashlib
import json
import stat
import tempfile
import os
import re
import sys

sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
from locale_labels import SUPPORTED_LOCALES  # noqa: E402

KINDS = ("changed", "new_variant", "role_undeclared", "unconfirmed")


def _compact():
    import importlib.util
    spec = importlib.util.spec_from_file_location(
        "compact_json_for_holds", os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), "compact_json.py"))
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def path(repo):
    return os.path.join(repo, "docs", "locale", "holds.json")


def validate(doc):
    """A damaged ledger must not look like zero holds, or be overwritten on the next apply."""
    if (not isinstance(doc, dict) or type(doc.get("schema")) is not int or doc["schema"] != 1
            or not isinstance(doc.get("holds"), dict) or not isinstance(doc.get("roles", {}), dict)):
        raise ValueError("expected a schema 1 holds ledger")
    for locale, section in doc["holds"].items():
        if locale not in SUPPORTED_LOCALES or not isinstance(section, dict) or any(
                kind not in KINDS or not isinstance(items, dict) for kind, items in section.items()):
            raise ValueError(f"invalid holds for {locale}")
    return doc


def unique_keys(pairs):
    doc = dict(pairs)
    if len(doc) != len(pairs):
        raise ValueError("duplicate key in campaign data")
    return doc


def load(repo):
    with open(path(repo), encoding="utf-8") as handle:
        doc = validate(json.load(handle, object_pairs_hook=unique_keys))
    doc.setdefault("roles", {})
    return doc


def save(repo, doc):
    validate(doc)
    doc = {"roles": {}, **doc}
    target = path(repo)
    os.makedirs(os.path.dirname(target), exist_ok=True)
    try:
        mode = stat.S_IMODE(os.stat(target).st_mode)
    except FileNotFoundError:
        mode = 0o644
    text = _compact().dumps(json.loads(json.dumps(doc, sort_keys=True)), 1)
    pending = None
    try:
        with tempfile.NamedTemporaryFile("w", dir=os.path.dirname(target), prefix=".holds-", delete=False,
                                         encoding="utf-8", newline="\n") as handle:
            pending = handle.name
            handle.write(text)
            handle.flush()
            os.fchmod(handle.fileno(), mode)
            os.fsync(handle.fileno())
        os.replace(pending, target)
        pending = None
    finally:
        if pending is not None:
            os.unlink(pending)
    if load(repo) != doc:
        raise ValueError("saved holds differ from the campaign decisions")


def record(repo, locale, sections, declared_roles=None, narrowed_roles=None):
    """Replace `locale`'s section with `sections` (`{kind: {label: detail}}`); merge declared roles."""
    if locale not in SUPPORTED_LOCALES:
        raise ValueError(f"unknown locale {locale!r}")
    for kind in sections:
        if kind not in KINDS:
            raise ValueError(f"unknown hold kind {kind!r}; known: {KINDS}")
    # The directory stays the same when a writer atomically replaces holds.json.
    directory = os.open(os.path.dirname(path(repo)), os.O_RDONLY | os.O_DIRECTORY)
    try:
        fcntl.flock(directory, fcntl.LOCK_EX)
        doc = load(repo)
        _merge(doc, locale, sections, declared_roles, narrowed_roles)
        save(repo, doc)
        return doc
    finally:
        os.close(directory)


def _merge(doc, locale, sections, declared_roles, narrowed_roles):
    cleaned = {kind: dict(sorted(items.items())) for kind, items in sections.items() if items}
    # An empty section records an explicit decision that there were no holds.
    doc["holds"][locale] = dict(sorted(cleaned.items()))
    if declared_roles:
        doc["roles"].update(declared_roles)
    if narrowed_roles:
        doc.setdefault("roles_narrowed", {}).update(narrowed_roles)
        doc["roles_narrowed"] = dict(sorted(doc["roles_narrowed"].items()))
    doc["roles"] = dict(sorted(doc["roles"].items()))
    doc["holds"] = dict(sorted(doc["holds"].items()))


def fingerprint(value):
    return hashlib.sha256(json.dumps(value, sort_keys=True, separators=(",", ":"),
                                     allow_nan=False).encode()).hexdigest()


def input_identity(locale, release, selected, sources):
    """Bind the records actually used per surface and each distinct raw census, including uncited rows."""
    records, evidence = {}, {}
    for surface, record in selected.items():
        rel, = record["evidence"]
        if not re.fullmatch(r"evidence/[^/]+", rel) or record["surface"] != surface:
            raise ValueError(f"invalid census reference for {surface}")
        records[surface] = fingerprint(record)
        evidence[rel] = None
    for path, census in sources:
        rel = "evidence/" + os.path.basename(path)
        if rel not in evidence or evidence[rel] is not None:
            raise ValueError(f"unexpected regeneration input {rel}")
        host = census["host"]
        if host["locale"] != locale or any(host.get(k) != release[k] for k in ("version", "build")):
            raise ValueError(f"wrong locale or release in {rel}")
        evidence[rel] = fingerprint(census)
    if None in evidence.values():
        raise ValueError("a selected record lacks its evidence census")
    return {"records": records, "evidence": evidence}


def decision_digest(sections, locale, release, inputs):
    """Even equal or empty holds belong to one locale, release and set of observations."""
    kept = {kind: items for kind, items in sections.items() if items}
    return fingerprint({"locale": locale, "version": release["version"], "build": release["build"],
                        "inputs": inputs, "holds": kept})


def counts(repo):
    """`{locale: {kind: n}}`, for the one-line JSON a campaign prints."""
    doc = load(repo)
    return {loc: {k: len(v) for k, v in sec.items()} for loc, sec in doc["holds"].items()}
