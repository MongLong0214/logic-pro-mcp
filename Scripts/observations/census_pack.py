#!/usr/bin/env python3
"""Keep census evidence small: one JSON Lines file per locale per kind per Logic build, records compact.

    census_pack.py repack          rewrite every census record on the DECLARED release in the compact form,
                                   and its evidence as JSON Lines (`census_evidence`); the old file goes
    census_pack.py prune [--repoint] [--dry-run]
                                   delete the evidence a newer census of the same locale, kind and build
                                   supersedes, and the records that cite only it -- unless a ledger cell
                                   still cites the record, which is reported and kept
    census_pack.py status          what is on disk, by locale

A census is a measurement of ONE Logic build in ONE locale; a second file for the same triple is the same
measurement taken twice, and each costs a thousand lines to review. `repack` and `prune` are mechanical and
change no fact: every string, row and citation is the one that was there. The digest a reading carries
(`record_sha256`) covers the BYTES of the record and of its evidence, so after either one the ledger is
re-bound with `locale_labels.py --write --rebind`, the documented path; `locale_campaign.py` does that.

Only the declared release is touched. A record of an older build is history, and is left as written.
"""
import glob
import importlib.util
import json
import os
import sys
import tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
SCRIPTS = os.path.dirname(HERE)
REPO = os.path.dirname(SCRIPTS)


def _load(name, filename):
    spec = importlib.util.spec_from_file_location(name, os.path.join(SCRIPTS, filename))
    module = importlib.util.module_from_spec(spec)
    sys.modules[name] = module
    spec.loader.exec_module(module)
    return module


def _tools():
    return (_load("census_pack_evidence", "census_evidence.py"), _load("census_pack_compact", "compact_json.py"),
            _load("census_pack_labels", "locale_labels.py"))


def _on_declared(doc, declared):
    host = doc.get("host") or {}
    return (str(host.get("version")), str(host.get("build"))) == (declared["version"], declared["build"])


def repack(repo=REPO):
    """Rewrite the declared release's census evidence as JSONL and its records compactly. Returns counts."""
    census_evidence, compact, labels = _tools()
    obs_dir = os.path.join(repo, "docs", "observations")
    declared = labels.declared_logic(os.path.join(repo, "Sources", "LogicProMCP", "Accessibility", "AXLocalePolicy.swift"))
    with census_evidence.capture_lock(obs_dir, write=True):
        return _repack(obs_dir, declared, census_evidence, compact)


def _repack(obs_dir, declared, census_evidence, compact):
    moved = rewritten = 0
    renames = {}
    for path in sorted(glob.glob(os.path.join(obs_dir, "evidence", "*.census.json"))):
        match = census_evidence.EVIDENCE_NAME.match(os.path.basename(path))
        if not match:
            continue
        with open(path, encoding="utf-8") as handle:
            doc = json.load(handle)
        if not _on_declared(doc, declared):
            continue
        kind = match.group(3)
        target = path + "l"
        with open(target, "w", encoding="utf-8", newline="\n") as handle:
            handle.write(census_evidence.dumps(dict(doc, kind=kind)))
        os.remove(path)
        renames[f"evidence/{os.path.basename(path)}"] = f"evidence/{os.path.basename(target)}"
        moved += 1
    for path, rec in census_evidence.observation_records(obs_dir):
        if not rec.get("id", "").endswith("-census") or not _on_declared(rec, declared):
            continue
        rec["evidence"] = [renames.get(rel, rel) for rel in rec.get("evidence") or []]
        if rec.get("canon"):
            # Same citations, the three repeated fields stated once per reference (`canon_groups`).
            groups = _load("census_pack_groups", "canon_groups.py").group(rec.pop("canon"))
            rec["canon_groups"] = groups + (rec.get("canon_groups") or [])
        with open(path, "w", encoding="utf-8", newline="\n") as handle:
            handle.write(compact.dumps(rec, 2))
        rewritten += 1
    return {"evidence_files": moved, "records": rewritten}


def _cited_records(repo):
    with open(os.path.join(repo, "docs", "locale", "ui-labels.json"), encoding="utf-8") as handle:
        doc = json.load(handle)
    cited = set()
    for entry in (doc.get("labels") or {}).values():
        for block in (entry.get("provenance") or {}).values():
            if isinstance(block, dict) and block.get("record"):
                cited.add(block["record"])
        cited |= {r for r in (entry.get("coverage_records") or {}).values() if r}
        cited |= {r for r in (entry.get("coverage_absent") or {}).values() if isinstance(r, str)}
    return cited


def _repoint(repo, mapping, dry_run):
    """Retain old quotes, roles and match rules. Only move an identical reading with an intact binding."""
    if not mapping:
        return
    _, _, labels = _tools()
    obs = os.path.join(repo, "docs", "observations")
    path = os.path.join(repo, "docs", "locale", "ui-labels.json")
    with open(path, encoding="utf-8") as handle:
        doc = json.load(handle)
    facts = {}

    def redirect(original, locale, sha):
        target = mapping[original]
        for rid in (original, target["id"]):
            if rid not in facts:
                facts[rid] = labels.record_facts(rid, obs)
        prior, current = facts[original], facts[target["id"]]
        if (prior.get("status") != "ok" or not sha or prior.get("sha256") != sha
                or prior["locale"] != locale or current.get("status") != "ok"
                or any(prior[k] != current[k] for k in ("locale", "version", "build"))):
            raise ValueError(f"cannot repoint a damaged or unbound reading of {original}")
        return target, current["sha256"]

    for entry in doc["labels"].values():
        for block in (entry.get("provenance") or {}).values():
            if isinstance(block, dict) and block.get("record") in mapping:
                target, sha = redirect(block["record"], block["locale"], block.get("record_sha256"))
                block.update(record=target["id"], date=target["date"], record_sha256=sha)
        for key in ("coverage_records", "coverage_absent"):
            for locale, rid in (entry.get(key) or {}).items():
                if isinstance(rid, str) and rid in mapping:
                    hashes = entry.get("coverage_record_sha256") or {}
                    target, sha = redirect(rid, locale, hashes.get(locale))
                    entry[key][locale] = target["id"]
                    hashes[locale] = sha
    if not dry_run:
        pending = tempfile.NamedTemporaryFile("w", dir=os.path.dirname(path), delete=False, encoding="utf-8")
        try:
            with pending:
                pending.write(labels.render(doc))
                pending.flush()
                os.fsync(pending.fileno())
            os.replace(pending.name, path)
        finally:
            if os.path.exists(pending.name):
                os.unlink(pending.name)


def prune(repo=REPO, dry_run=False, repoint=False):
    """Delete superseded evidence of the declared release. Returns `(deleted files, retained readings)`.

    A cited file may be retired only when its binding verifies and a newer
    capture preserves the complete readings of every cited surface.
    """
    _ev, _compact, labels = _tools()
    obs_dir = os.path.join(repo, "docs", "observations")
    declared = labels.declared_logic(os.path.join(repo, "Sources", "LogicProMCP", "Accessibility", "AXLocalePolicy.swift"))
    with _ev.capture_lock(obs_dir, write=True):
        return _prune(repo, dry_run, repoint, _ev, obs_dir, declared)


def _prune(repo, dry_run, repoint, _ev, obs_dir, declared):
    groups = {}
    folder = os.path.join(obs_dir, "evidence")
    for name in os.listdir(folder):
        path = os.path.join(folder, name)
        match = _ev.EVIDENCE_NAME.match(os.path.basename(path))
        if not match:
            continue
        census = _ev.load(path)
        if not _on_declared(census, declared):
            continue
        if "capture" in census and (census["capture"]["date"], census["host"]["locale"], census["kind"]) != (
                match[1].partition(".")[0], match[2], match[3]):
            raise ValueError("census path disagrees with the original measurement")
        key = (match.group(2), match.group(3))
        groups.setdefault(key, []).append((match.group(1), path))
    by_evidence = _ev.owners(obs_dir)
    records = _load("census_pack_records", "observations/locale_campaign_records.py")
    cited = _cited_records(repo)
    retire, redirects, kept = [], {}, []

    def verified(path):
        owners = by_evidence.get(os.path.normpath(path), [])
        doc = _ev.load(path)
        return records.complete_capture(path, doc, owners)

    def missing(old, newer):
        needed = []
        for surface, (record, rows) in old.items():
            rid = record["id"]
            replacement, fresh = newer.get(surface, (None, []))
            # A second opener may share the same surface. A measurement that
            # omits that opener cannot supersede the first one.
            if (not replacement or {r.get("step") for r in rows if r.get("step")} - {r.get("step") for r in fresh}
                    or rid in cited and (not repoint or rows != fresh
                                         or record["host"].get("os") != replacement["host"].get("os"))):
                needed.append(rid)
        return needed

    for files in groups.values():
        if len(files) < 2:
            continue
        newer = []
        for _, path in sorted(files, reverse=True):
            current = verified(path)
            for successor in newer:
                needed = missing(current, successor)
                if not needed:
                    retire.append(path)
                    for surface, (record, _) in current.items():
                        if record["id"] in cited:
                            redirects[record["id"]] = successor[surface][0]
                    break
            else:
                if newer:
                    kept.append((os.path.relpath(path, repo), needed))
                newer.append(current)
    _repoint(repo, redirects, dry_run)
    deleted = []
    for path in sorted(retire):
        owners = by_evidence[os.path.normpath(path)]
        if not dry_run:
            for rec_path, _r in owners:
                os.remove(rec_path)
            os.remove(path)
        deleted.append(os.path.relpath(path, repo))
        deleted += [os.path.relpath(p, repo) for p, _r in owners]
    return deleted, kept


def main(argv):
    cmd = argv[0] if argv else "status"
    if cmd == "repack":
        print(json.dumps(repack(), sort_keys=True))
        return 0
    if cmd == "prune":
        deleted, kept = prune(dry_run="--dry-run" in argv, repoint="--repoint" in argv)
        for name in deleted:
            print(f"deleted {name}")
        for name, why in kept:
            print(f"KEPT {name}: needed by {', '.join(why)}")
        return 0
    obs_dir = os.path.join(REPO, "docs", "observations", "evidence")
    for path in sorted(glob.glob(os.path.join(obs_dir, "*.census.json*"))):
        print(f"{sum(1 for _ in open(path, encoding='utf-8')):7d} lines  {os.path.basename(path)}")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
