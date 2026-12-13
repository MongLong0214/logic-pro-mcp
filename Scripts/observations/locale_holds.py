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
from pathlib import Path
import os
import re
import sys

sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
from locale_labels import SUPPORTED_LOCALES  # noqa: E402
import census_evidence  # noqa: E402
from observations.locale_campaign_records import classify, complete_capture  # noqa: E402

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
    # Only the creator of a new directory may initialize a ledger. If a ledger
    # disappears from an existing directory, never replace other locales with an empty set.
    folder = os.path.dirname(path(repo))
    try:
        os.makedirs(folder)
        created = True
    except FileExistsError:
        created = False
    # The directory stays the same when a writer atomically replaces holds.json.
    directory = os.open(folder, os.O_RDONLY | os.O_DIRECTORY)
    try:
        fcntl.flock(directory, fcntl.LOCK_EX)
        if created and not os.path.lexists(path(repo)):
            doc = {"schema": 1, "holds": {}, "roles": {}}
        else:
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
        # Partial re-filings keep an older raw walk intact. Also validate the
        # records for its superseded surfaces without using them as inputs.
        filed = [(record["id"] + ".json", record) for record in selected.values()
                 if record["evidence"] == [rel]]
        missing = {classify(row, locale) for row in census["census"]} - {None} - {r["surface"] for _, r in filed}
        if missing and (match := census_evidence.EVIDENCE_NAME.fullmatch(os.path.basename(path))):
            day = match[1].split(".", 1)[0]
            for owner in Path(path).parent.parent.glob(f"{day}-{locale}-*-census.json"):
                prior = json.loads(owner.read_text(encoding="utf-8"), object_pairs_hook=unique_keys)
                if prior.get("evidence") == [rel] and prior.get("surface") in missing:
                    filed.append((owner.name, prior))
        complete_capture(path, census, filed)
        evidence[rel] = fingerprint(census)
    if None in evidence.values():
        raise ValueError("a selected record lacks its evidence census")
    return {"records": records, "evidence": evidence}


def select_sources(root, locale, release, *, available=None, named=None):
    """Read each selected surface once, even if an older incomplete walk must be retained."""
    root = Path(root)
    selected, sources = {}, {}
    if named and any(not re.fullmatch(r"[0-9a-zA-Z_.-]+-census", rid) for rid in named):
        raise ValueError("invalid baseline record name")
    paths = ([root / (record_id + ".json") for record_id in named] if named else
             sorted(root.glob(f"*-{locale}-*-census.json"), reverse=True))
    for path in paths:
        if available is not None and path.name not in available:
            continue
        record = json.loads(path.read_text(encoding="utf-8"), object_pairs_hook=unique_keys)
        host = record["host"]
        if (host.get("binding") == "unknown" or host.get("locale") != locale
                or any(host.get(k) != release[k] for k in ("version", "build"))):
            if named:
                raise ValueError(f"not a {locale} reading on this release: {path.name}")
            continue
        if record["id"] != path.stem:
            raise ValueError(f"wrong observation ID for {path.name}")
        if record["surface"] in selected:
            continue
        rel, = record["evidence"]
        if not re.fullmatch(r"evidence/[^/]+", rel):
            raise ValueError(f"invalid evidence path for {path.name}")
        selected[record["surface"]] = record
        if rel not in sources:
            sources[rel] = census_evidence.load(root / rel)
    return selected, [(root / rel, doc) for rel, doc in sources.items()]


def selected_walks(selected, sources):
    """Avoid mixing stale rows from one panel with the new record of another."""
    result, latest = [], {}
    for path, doc in sources:
        name = os.path.basename(path)
        match = census_evidence.EVIDENCE_NAME.fullmatch(name)
        stamp = match[1] if match else name
        key = doc["kind"]
        latest[key] = max((stamp, name), latest.get(key, ("", "")))
    for path, doc in sources:
        locale = doc["host"]["locale"]
        rel = "evidence/" + os.path.basename(path)
        rows = []
        for row in doc["census"]:
            surface = classify(row, locale)
            if (selected.get(surface, {}).get("evidence") == [rel]
                    or surface is None and latest[doc["kind"]][1] == os.path.basename(path)):
                rows.append(row)
        result.append(dict(doc, census=rows))
    return result


def references(root, locale, release, inputs, *, available=None, english=None):
    """Bind every walk used by alignment and role narrowing to the decision itself."""
    documents, identities = {}, {}
    for other in SUPPORTED_LOCALES:
        if other == locale:
            continue
        # A resumed gate must see the English baseline again. Later locales
        # cannot have participated in narrowing at the time this gate ran.
        selected, sources = select_sources(
            root, other, release, available=None if other == "en-US" else available,
            named=english if other == "en-US" else None)
        if not sources:
            continue
        identities[other] = input_identity(other, release, selected, sources)
        documents[other] = selected_walks(selected, sources)
    if identities:
        inputs["references"] = identities
    return documents


def decision_digest(sections, locale, release, inputs):
    """Even equal or empty holds belong to one locale, release and set of observations."""
    kept = {kind: items for kind, items in sections.items() if items}
    return fingerprint({"locale": locale, "version": release["version"], "build": release["build"],
                        "inputs": inputs, "holds": kept})


def counts(repo):
    """`{locale: {kind: n}}`, for the one-line JSON a campaign prints."""
    doc = load(repo)
    return {loc: {k: len(v) for k, v in sec.items()} for loc, sec in doc["holds"].items()}
