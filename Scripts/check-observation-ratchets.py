#!/usr/bin/env python3
"""What the ledger does not yet know may only shrink.

`docs/observations/RATCHETS.json` holds a ceiling for every kind of gap the observation system can
count. This guard computes each gap from the tree and compares:

    live > ceiling   -> fail, unless RATCHETS.json carries a dated reason under `raised`
    live < ceiling   -> fail, with the number to lower it to — a ceiling that lags reality lets the
                        next regression hide under it
    live == ceiling  -> pass

The numbers used to live as constants inside individual guards (`TOTAL_VARIANT_CEILING = 257`),
which is where a ratchet becomes invisible to the person deciding whether to move it. One file, one
diff, one place a reviewer looks. ADR-019 D8.

The gaps, and where each is read from:

    undocumented_variants      docs/locale/ui-labels.json  variants without a `provenance` block
    unmeasured_coverage[loc]   docs/locale/ui-labels.json  coverage[loc] == "unmeasured"
    schema_v1_records          docs/observations/*.json    records without "schema": 2
    manual_reverify            docs/observations/*.json    reverify.kind == "manual"
    records_without_evidence   docs/observations/*.json    records citing no evidence file
    surfaces_without_records   SURFACES.md vs records      surfaces no record names
    cells_not_measured_on_current_version[loc]
                               docs/locale/ui-labels.json  label cells with no VERIFIED reading on the
                                                           Logic AXLocalePolicy declares as current
    canon_pinned_to_a_superseded_logic
                               docs/canon/MANIFEST.json    the canon's Logic pin when it is behind the
                                                           declared one (derived cells rest on it)

Exit 0 when every count equals its ceiling, 1 otherwise, 2 if an input cannot be read.
"""
import datetime
import glob
import json
import os
import re
import subprocess
import sys
import unicodedata

REPO = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
RATCHETS = os.path.join(REPO, "docs", "observations", "RATCHETS.json")
LABELS = os.path.join(REPO, "docs", "locale", "ui-labels.json")
OBS = os.path.join(REPO, "docs", "observations")
SURFACES = os.path.join(OBS, "SURFACES.md")



def _labels_module():
    """`Scripts/locale_labels.py`, which owns the declaration of the current Logic and the rule that
    classifies a cell against it. Loaded from this script's own directory, never from a fixture tree."""
    import importlib.util
    spec = importlib.util.spec_from_file_location(
        "locale_labels_for_ratchets", os.path.join(os.path.dirname(os.path.abspath(__file__)),
                                                    "locale_labels.py"))
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def _derivable_variants(repo: str) -> set:
    """Every variant Apple's own corpus holds up to case, so the ledger does not ask for a reading of one.

    Offline: `docs/canon/ledger/` is committed, so this needs no Logic. A variant absent from
    every corpus is unchanged -- still debt, still needing somebody to have seen it.
    """
    import importlib.util
    spec = importlib.util.spec_from_file_location(
        "logic_canon_for_ledger", os.path.join(repo, "Scripts", "logic_canon.py"))
    try:
        canon = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(canon)
        manifest = canon.load_manifest()
    except Exception:
        return set()                      # no canon axis here: every variant stays countable
    corpora = [(src, loc)
               for src, block in (manifest.get("sources") or {}).items()
               for loc in (block.get("locales") or [])]
    labels = json.load(open(os.path.join(repo, "docs", "locale", "ui-labels.json"),
                            encoding="utf-8")).get("labels") or {}
    # A variant Logic COMPOSES is Apple's too, and asking for a reading of one is asking somebody
    # to confirm a string Apple assembles from two strings it ships. `Show %@` with a noun is the
    # shape: `Afficher Bibliothèque` is in no corpus and is what a French Logic's View menu says.
    # `check-policy-literals-against-canon.py` already decides this and commits the answer, so this
    # reads that decision rather than re-deriving it and drifting from it.
    # The same guard verifies later-build translations against the changed
    # resource key. They are derived readings, never AX observations.
    classified = set()
    try:
        with open(os.path.join(repo, "docs", "canon", "POLICY-LITERALS.json"),
                  encoding="utf-8") as handle:
            classified = {text for text, where in (json.load(handle).get("literals") or {}).items()
                        if where in ("composed_value", "later_strings_value")}
    except (OSError, ValueError):
        classified = set()

    out = set()
    for entry in labels.values():
        for variant in (entry.get("variants") or []):
            if variant in out:
                continue
            if variant in classified:
                out.add(variant)
                continue
            # Up to case, as `locale_labels.py` asks it for coverage (#981): one question read
            # two ways would call a variant Apple's in the ledger and debt here.
            for src, loc in corpora:
                try:
                    if canon.ships_up_to_case(src, loc, variant):
                        out.add(variant)
                        break
                except Exception:
                    continue
    return out


def live_state(repo=REPO):
    """What the ledger does not know, as SETS of identities — not counts.

    A count is defeated by a swap: add one undocumented variant, document a different one, and
    `variants - provenance` is unchanged. The thing that must not grow is the SET, so the ratchet
    holds identities and a new member fails even when the total falls. That also makes the diff say
    which claim appeared, which a number never could.
    """
    labels = json.load(open(os.path.join(repo, "docs", "locale", "ui-labels.json"), encoding="utf-8"))
    entries = labels.get("labels") or {}
    locales = tuple(labels.get("supported_locales") or ())
    # A variant DERIVED from Apple's own data needs no observation record, and demanding one
    # inverts the axis: `Compás de entrada` is not something anybody can measure without a Spanish
    # Logic, and it does not have to be -- Apple ships it, and the citation is the evidence. The
    # ledger counts what nobody has established, so a string the corpus holds was never debt; it
    # only looked like debt because every variant used to arrive by hand.
    derived = _derivable_variants(repo)
    undocumented = set()
    unmeasured = {loc: set() for loc in locales}
    for name, entry in entries.items():
        prov = entry.get("provenance") or {}
        for v in (entry.get("variants") or []):
            if v not in prov and v not in derived:
                undocumented.add(f"{name}\u2192{v}")
        for loc in locales:
            if (entry.get("coverage") or {}).get(loc, "unmeasured") == "unmeasured":
                unmeasured[loc].add(name)

    # WHICH LOGIC EVERY READING DESCRIBES. Records carry a `host` block and label provenance carries the
    # `logic_version`/`logic_build` of the record it cites, and each is compared to the ONE declaration:
    # `AXLocalePolicy.currentLogicVersion`/`currentLogicBuild`. CI has no Logic installed, so the
    # release is declared rather than detected. Bumping it turns every reading taken on the old one
    # into a counted gap, and because these are sets that may only shrink, the bump forces a decision
    # about each reading instead of letting the whole corpus quietly describe a build nobody runs.
    labels_mod = _labels_module()
    swift = os.path.join(repo, "Sources", "LogicProMCP", "Accessibility", "AXLocalePolicy.swift")
    declared = labels_mod.declared_logic(swift) or {}   # ValueError (two declarations) is loud on purpose
    target = (str(declared.get("version") or ""), str(declared.get("build") or ""))

    superseded_labels = set()
    if target != ("", ""):
        for name, entry in entries.items():
            for variant, prov in (entry.get("provenance") or {}).items():
                # A reading whose version is absent or `unknown` is counted too: it cannot be shown
                # to describe the declared release, and "cannot be shown" is the gap.
                prov = prov if isinstance(prov, dict) else {}
                if (str(prov.get("logic_version") or ""), str(prov.get("logic_build") or "")) != target:
                    superseded_labels.add(f"{name}\u2192{variant}")

    # CELLS, per locale: every label x locale with no VERIFIED reading on the declared release. Derived
    # and unmeasured cells are in it by definition -- Apple's corpus is not a reading of this Logic --
    # and so is a `measured` cell whose record is missing, changed or contradicts it (fail closed:
    # unreadable is not absent, and it never reads as measured). Recomputed from the records here, not
    # read from the JSON's own `coverage_currency`, so a hand-edited class changes nothing.
    cells_not_current = {loc: set() for loc in locales}
    if target != ("", ""):
        current = {"version": target[0], "build": target[1]}
        obs_for_cells = os.path.join(repo, "docs", "observations")
        for loc, names in labels_mod.not_current_cells(entries, locales, current, obs_for_cells).items():
            cells_not_current[loc] = set(names)

    # The canon the `derived` cells rest on is pinned to ITS OWN Logic. Behind the declared release it
    # is a counted gap that shrinks when the corpus is re-ingested; ahead of it, the declaration is
    # the thing that is stale and `check-canon-citations.py` refuses.
    canon_behind = set()
    try:
        with open(os.path.join(repo, "docs", "canon", "MANIFEST.json"), encoding="utf-8") as handle:
            pin = json.load(handle).get("logic") or {}
    except (OSError, ValueError):
        pin = {}
    if target != ("", "") and pin and (str(pin.get("version")), str(pin.get("build"))) != target:
        canon_behind.add(f"{pin.get('version')} ({pin.get('build')})")

    obs_dir = os.path.join(repo, "docs", "observations")
    records = [json.load(open(path, encoding="utf-8"))
               for path in sorted(glob.glob(os.path.join(obs_dir, "*.json")))
               if re.match(r"^\d{4}-\d{2}-\d{2}-.*\.json$", os.path.basename(path))]
    # `< 2`, not `!= 2`. Written as inequality first, which counted schema 3 -- the canon axis,
    # which is strictly MORE than schema 2 -- as a record that had not caught up to schema 2. A
    # ratchet whose membership test is equality turns every future schema into a regression.
    schema_v1 = {r.get("id") for r in records if r.get("schema", 1) < 2}
    manual = {r.get("id") for r in records if (r.get("reverify") or {}).get("kind") == "manual"}
    # A record whose readings live only in its own `observations` array cites nothing anyone else
    # can re-open. That is allowed — the schema says so — but it is a GAP, and it was invisible:
    # measured 2026-09-08, 36 of 59 records cite no evidence file at all, and nothing said so.
    #
    # Held as a set for the same reason every dimension here is: a count would let a new uncited
    # record in whenever an old one gained a citation, and the ledger would read as standing still
    # while it learned strictly less about the newer claim.
    #
    # Note what this does NOT check: that a cited file supports the claim. `evidence` entries are
    # already checked to EXIST by check-observation-records.py; whether the bytes in them say what
    # the conclusion says is a different and much heavier rule. This closes the cheap gap — a record
    # that cites nothing — and leaves the expensive one named rather than pretended away.
    uncited = {r.get("id") for r in records if not (r.get("evidence") or [])}
    superseded_records = set()
    if target != ("", ""):
        for r in records:
            host = r.get("host") or {}
            # This existing gap also includes a reading not bound to any historical build.
            if (host.get("binding") == "unknown"
                    or (str(host.get("version") or ""), str(host.get("build") or "")) != target):
                superseded_records.add(r.get("id"))

    surfaces = re.findall(r"\|\s*`([a-z_]+\.[a-z_]+)`",
                          open(os.path.join(obs_dir, "SURFACES.md"), encoding="utf-8").read())
    # Per locale: a surface measured in ko-KR is not measured in ja-JP, and a global count said it was.
    bare = set()
    for loc in locales:
        seen = {r.get("surface") for r in records
                if (r.get("host") or {}).get("binding") != "unknown"
                and (r.get("host") or {}).get("locale") == loc}
        bare |= {f"{loc}\u2192{s}" for s in surfaces if s not in seen}

    return {
        "undocumented_variants": undocumented,
        "unmeasured_coverage": unmeasured,
        "schema_v1_records": schema_v1,
        "manual_reverify": manual,
        "records_without_evidence": uncited,
        "records_from_a_superseded_build": superseded_records,
        "label_readings_from_a_superseded_build": superseded_labels,
        "surfaces_without_records": bare,
        "cells_not_measured_on_current_version": cells_not_current,
        "canon_pinned_to_a_superseded_logic": canon_behind,
    }


def _flatten(d, prefix=""):
    """`{"a": {"b": [...]}}` -> `("a.b", [...])`. Dicts nest; lists and sets are values."""
    for k, v in d.items():
        if isinstance(v, dict):
            yield from _flatten(v, f"{prefix}{k}.")
        else:
            yield f"{prefix}{k}", v


def base_allowed(repo):
    """The ceilings at the merge base, so a raise in the same commit as a regression cannot hide it.

    A file anyone can edit is an obvious "make CI green" knob: add ten undocumented variants,
    raise the ceiling by ten, and a guard that reads only the file passes. Against the base it
    cannot — the base ceiling is still the old number. `LPM_RATCHET_BASE_JSON` is a test seam
    naming a file to use instead of git; `LPM_RATCHET_BASE_REF` picks the ref (default
    origin/main). Returns (ceilings, description) or (None, why) when nothing base-like is readable.

    "Not readable" has two causes that must not be conflated. A merge base that does not RESOLVE is
    a shallow clone, and comparing against the file alone is then the hole this guard exists to
    close. A merge base that resolves but does not CONTAIN the ledger is the commit introducing it,
    where there is no prior ceiling to compare against and never will be again. The second is
    signalled by a `bootstrap:` prefix so the caller can allow one and refuse the other.
    """
    seam = os.environ.get("LPM_RATCHET_BASE_JSON")
    if seam:
        try:
            return dict(_flatten(json.load(open(seam, encoding="utf-8")).get("allowed") or {})), seam
        except (OSError, ValueError) as exc:
            return None, f"{seam}: {exc}"
    ref = os.environ.get("LPM_RATCHET_BASE_REF", "origin/main")

    def git(*args):
        try:
            out = subprocess.run(["git", "-C", repo, *args], capture_output=True, text=True, timeout=30)
        except (OSError, subprocess.TimeoutExpired) as exc:
            return None, str(exc)
        return (out.stdout.strip(), None) if out.returncode == 0 else (None, out.stderr.strip()[:120])

    # The MERGE BASE, not the ref's tip. `git show origin/main:file` reads whatever main has now,
    # which a branch can outrun; the merge base is the state this branch actually departed from.
    merge_base, err = git("merge-base", "HEAD", ref)
    if not merge_base:
        return None, f"git merge-base HEAD {ref}: {err or 'not available'} (a shallow clone has no base)"
    blob, err = git("show", f"{merge_base}:docs/observations/RATCHETS.json")
    if blob is None:
        # The merge base not HAVING the ledger does not make this the commit that introduces it.
        # A delete-then-restore pair reaches this branch too, and treating that as a bootstrap is a
        # laundering cycle: delete the ledger in one commit, restore it in the next with every gap
        # that opened in between written into `allowed`, and the ratchet adopts them as the
        # permanent base. Found by review 2026-09-15 on exactly that shape -- 88 gaps across eight
        # keys would have become the ceiling, and the ledger they were measured against was sitting
        # in an ancestor the whole time.
        #
        # So look for it. The newest ancestor of the merge base that CARRIES the file is the real
        # prior ceiling; only when no ancestor ever carried it is this a first bootstrap.
        # `--full-history`. Without it `git rev-list` simplifies: through a merge that is TREESAME
        # to one parent it follows only that parent, so a delete on a side branch makes the walk
        # skip whatever the OTHER parent did to the ledger. Measured on a fixture where main had
        # closed two gaps after the fork: the walk adopted the pre-fork ceiling, and a branch could
        # have re-admitted both with no `raised` entry because they were "already in the base".
        # A ceiling that lags reality lets the next regression hide under it -- this file's own
        # words, and this was that.
        history, _ = git("rev-list", "--full-history", "--max-count=200", merge_base, "--",
                         "docs/observations/RATCHETS.json")
        for sha in (history or "").split():
            prior, _ = git("show", f"{sha}:docs/observations/RATCHETS.json")
            if prior is None:
                continue          # the deletion commit itself; keep walking back
            try:
                # An `allowed` that is absent or empty is NOT a ceiling of zero: `compare` treats a
                # falsy base as "no base" and silently uses the branch's own file instead, with no
                # note and exit 0. Say it is unreadable so the caller's CI branch can refuse.
                priorAllowed = dict(_flatten(json.loads(prior).get("allowed") or {}))
                if not priorAllowed:
                    return None, (f"{sha[:8]} carries a ledger with no `allowed` sets, so it "
                                  f"cannot serve as a ceiling")
                return (priorAllowed,
                        f"last ancestor carrying the ledger {sha[:8]} (the merge base "
                        f"{merge_base[:8]} does not carry it)")
            except ValueError as exc:
                return None, f"{sha[:8]}: {exc}"
        # Finding nothing is only a bootstrap when the history was ALL THERE to look through. In a
        # shallow clone `git merge-base` still resolves and `rev-list <mb> -- <path>` still exits 0
        # with no output, so the walk concluded the ledger had never existed and the branch became
        # its own ceiling -- silently, and without failing under CI. A clone that cannot see its own
        # past has to say so instead.
        shallow, _ = git("rev-parse", "--is-shallow-repository")
        if shallow == "true":
            return None, (f"history is truncated (shallow clone), so 'no ancestor carries the "
                          f"ledger' is not a reading anyone can trust -- check out with "
                          f"fetch-depth: 0")
        return None, (f"bootstrap: neither the merge base {merge_base[:8]} nor any of its "
                      f"ancestors carries RATCHETS.json, so this is the commit that introduces "
                      f"the ledger and there is no prior ceiling")
    try:
        return dict(_flatten(json.loads(blob).get("allowed") or {})), f"merge-base {merge_base[:8]}"
    except ValueError as exc:
        return None, f"{merge_base[:8]}: {exc}"


def _raise_authorizes(entry, added):
    """Whether a `raised` entry is a real decision that covers exactly these members.

    A raise used to be any truthy reason plus a date-SHAPED string, which let three things through:
    an invisible reason (`"\u200b"` survives `strip()`), an impossible date (`2026-99-99` matches
    the regex), and — the load-bearing one — a raise recorded for one growth authorising every
    later, unrelated growth on the same key. Naming the members is what binds a decision to what it
    decided; anything outside that list is a new decision and needs its own.
    """
    reason = "".join(c for c in str(entry.get("reason") or "")
                     if c.isprintable() and not c.isspace() and unicodedata.category(c) != "Cf")
    if len(reason) < 8:
        return False, "its `reason` is empty or has no substance"
    try:
        datetime.date.fromisoformat(str(entry.get("date") or ""))
    except ValueError:
        return False, f"its `date` {entry.get('date')!r} is not a real calendar date"
    members = entry.get("members")
    if not isinstance(members, list):
        return False, "it names no `members`, so it authorises anything that ever appears"
    # EXACTLY these members, not a superset. `added - members` alone let one raise list members
    # that had not appeared yet, and a later merge adding them passed with no new decision — the
    # documented rule said "exactly what is being allowed in" while the code said "at least".
    # Once a raise lands, its members are in the base and stop being growth, so an entry that still
    # names more than the current additions is authorising something else.
    uncovered = sorted(set(added) - set(members))
    if uncovered:
        return False, (f"{len(uncovered)} of these are outside the members it authorised, "
                       f"first {uncovered[0]!r}")
    unused = sorted(set(members) - set(added))
    if unused:
        return False, (f"it names {len(unused)} member(s) that are not being added here, first "
                       f"{unused[0]!r} — a raise authorises exactly what it lists, or it "
                       f"pre-authorises a gap nobody has decided about yet")
    return True, ""


def compare(live, ratchets, base=None):
    """(grew, shrank, missing, understated): each a list of (key, members, allowed).

    For GROWTH the base is authoritative when it is readable, and the file is not consulted at all:
    unioning them is precisely what a same-commit raise exploits — add the member, add it to the
    file, and a union permits it. A member the base already allowed is therefore never a growth,
    which is what lets a branch drop one from its own file.

    A key the base has never seen is entirely new, and every member of it is a growth — otherwise a
    branch adds an axis pre-populated with its own gaps and nothing asks.

    For LAG the file alone is used: shrinking is the ordinary commit, and the file is where the
    closure gets recorded.

    UNDERSTATEMENT is its own finding, and it is the one a base-vs-file split hides. With base
    {b,c}, a file listing only {b} and live still {b,c}, there is no growth against the base and no
    lag against the file — yet the ceiling now under-reports real debt by one. A ceiling that does
    not name everything live is not a ceiling, so the file must list every live member regardless
    of what the base allowed.
    """
    allowed = dict(_flatten(ratchets.get("allowed") or {}))
    base = base or {}
    grew, shrank, missing, understated = [], [], [], []
    # A dimension the base counted and `live` no longer PRODUCES AT ALL. The loop below walks
    # `live`, so such a key is never looked at: its `allowed` members sit in the file unread and
    # every gap on that axis stops being reported, with no growth, no lag and no understatement.
    #
    # That is not hypothetical. Deleting one locale from `SUPPORTED_LOCALES` removes its
    # `unmeasured_coverage.<locale>` key from `live`; on this tree that silently retires 50-odd
    # counted gaps, and the `allowed` block for the deleted locale can stay behind forever because
    # nothing reads it. A ledger whose debt falls when a column is deleted is measuring the column.
    #
    # An axis that merely reaches ZERO still appears in `live` with an empty set, so this is
    # specifically "stopped being computed", not "finished".
    live_keys = {key for key, _ in _flatten(live)}
    counted = set(base) if base else set(allowed)
    vanished = sorted((key, sorted(counted_members))
                      for key, counted_members in
                      ((k, (set(base[k]) if base else set(allowed.get(k, ()))))
                       for k in counted - live_keys))
    for key, values in _flatten(live):
        if key not in allowed:
            missing.append((key, values))
            continue
        if key in base:
            permitted = set(base[key])
        elif base:
            # The base is readable and has never heard of this key, so every member is new. Adding
            # `unmeasured_coverage.fr-FR` pre-populated with 142 gaps would otherwise pass in
            # silence: the file permits them and the base is not asked. A new axis of ignorance is
            # a decision, and it lands the same way any other growth does — with a dated reason.
            permitted = set()
        else:
            permitted = set(allowed[key])
        added = sorted(set(values) - permitted)
        removed = sorted(set(allowed[key]) - set(values))
        unlisted = sorted(set(values) - set(allowed[key]))
        if added:
            grew.append((key, added, allowed[key]))
        # Independent of growth. These were `elif`s, so one valid raise suppressed the report of
        # everything else on that key: a change could add a member with a reason and silently drop
        # an unrelated closed one from the file in the same commit.
        if removed:
            shrank.append((key, removed, allowed[key]))
        if unlisted:
            understated.append((key, unlisted, allowed[key]))
    return grew, shrank, missing, understated, vanished




def rebaselined(repo, reason, today=None, live=None, base=None):
    """The ratchets document after an EXPLICIT baseline change, or raises ValueError.

    `allowed` becomes what is live, and every member that is growth against the merge base is recorded
    under `raised.<key>` with its date, `reason` and the exact member list -- the same entry
    `_raise_authorizes` demands by hand. This is the one reviewed act a Logic update needs: bumping the
    declared release turns every older reading into growth on several keys at once, and writing those
    entries by hand is how a baseline gets raised carelessly. The diff it produces is the review.
    Closing a gap needs no reason and needs no raise: it only removes the member.
    """
    today = today or datetime.date.today().isoformat()
    if len("".join(c for c in str(reason) if c.isprintable() and not c.isspace())) < 8:
        raise ValueError("a baseline change needs a reason with substance")
    path = os.path.join(repo, "docs", "observations", "RATCHETS.json")
    with open(path, encoding="utf-8") as handle:
        doc = json.load(handle)
    live = live if live is not None else live_state(repo)
    if base is None:
        base, _ = base_allowed(repo)
    file_allowed = dict(_flatten(doc.get("allowed") or {}))
    raised = doc.setdefault("raised", {})
    allowed = {}
    for key, values in _flatten(live):
        parts = key.split(".")
        node = allowed
        for part in parts[:-1]:
            node = node.setdefault(part, {})
        node[parts[-1]] = sorted(values)
        permitted = set((base or {}).get(key, ())) if base else set(file_allowed.get(key, ()))
        added = sorted(set(values) - permitted)
        if added:
            raised[key] = {"date": today, "reason": reason, "members": added}
    doc["allowed"] = allowed
    return doc


def main(argv=None):
    argv = list(sys.argv[1:] if argv is None else argv)
    if argv[:1] == ["--rebaseline"]:
        if len(argv) < 2:
            print("usage: check-observation-ratchets.py --rebaseline \"why this baseline moves\" [repo]")
            return 2
        target = os.path.abspath(argv[2]) if len(argv) > 2 else REPO
        try:
            doc = rebaselined(target, argv[1])
        except (OSError, ValueError) as exc:
            print(f"cannot rebaseline: {exc}")
            return 2
        with open(os.path.join(target, "docs", "observations", "RATCHETS.json"), "w",
                  encoding="utf-8") as handle:
            handle.write(json.dumps(doc, indent=2, ensure_ascii=False, sort_keys=True) + "\n")
        print("RATCHETS.json rewritten: `allowed` now equals the live sets, and every member that is "
              "growth against the merge base is under `raised` with your reason. Review that diff.")
        return 0
    repo = os.path.abspath(argv[0]) if argv else REPO
    try:
        ratchets = json.load(open(os.path.join(repo, "docs", "observations", "RATCHETS.json"), encoding="utf-8"))
        live = live_state(repo)
    except (OSError, ValueError) as exc:
        print(f"could not read the ledger, so the ratchets cannot be checked: {exc}")
        return 2

    base, where = base_allowed(repo)
    if base is None:
        # Fail-open here is the whole hole. CI checks out shallow by default, so the merge base is
        # not in the clone, so the guard silently degrades to comparing the branch against itself —
        # and a commit that adds a gap and adds it to its own `allowed` set passes. Locally the
        # note is enough (a developer sees it); in CI, which is where the claim of enforcement is
        # actually made, an unreadable base is a failure and the fix is `fetch-depth: 0`.
        if where.startswith("bootstrap:"):
            # Refusing this would make the introducing commit unmergeable, and after it lands the
            # branch can never take this path again — the base has the file from then on.
            print(f"note: {where}; the file is its own ceiling for this commit only")
        elif os.environ.get("CI"):
            print(f"base sets unreadable ({where}); comparing against the file alone, which a "
                  f"same-commit edit can defeat.\n  In CI this is a failure, not a note: check out "
                  f"with `fetch-depth: 0` so the merge base is present.")
            return 1
        else:
            print(f"note: base sets unreadable ({where}); comparing against the file alone, which "
                  f"a same-commit edit can defeat")
    grew, shrank, missing, understated, vanished = compare(live, ratchets, base)
    raised = ratchets.get("raised") or {}
    failed = False

    for key, values in missing:
        print(f"{key}: {len(values)} item(s) with no allowed set in RATCHETS.json — add one, or the gap is uncounted")
        failed = True
    for key, was in vanished:
        print(f"{key}: the ledger counted this axis and it is no longer computed at all. "
              f"{len(was)} counted gap(s) stopped being reported without being closed.")
        for v in was[:8]:
            print(f"    ! {v}")
        if len(was) > 8:
            print(f"    … and {len(was) - 8} more")
        print(f"  A gap that disappears because its axis was deleted has not been measured away. "
              f"Restore the axis, or land the deletion the way any other growth lands — with a "
              f"dated reason under `raised.{key}` naming what is being dropped.")
        failed = True
    for key, added, allowed in grew:
        entry = raised.get(key) or {}
        ok, why = _raise_authorizes(entry, added)
        if ok:
            # A raise with a dated reason is a DECISION, and it lands. The diff carries the reason
            # and the new members; refusing it outright made `raised` unusable, because the base
            # could never acquire a ceiling without merging a failing change.
            print(f"{key}: {len(added)} new item(s), raised {entry['date']}: {entry['reason']}")
            for v in added[:8]:
                print(f"    + {v}")
        else:
            print(f"{key}: {len(added)} item(s) the ledger did not know it did not know ({why}):")
            for v in added[:8]:
                print(f"    + {v}")
            if len(added) > 8:
                print(f"    … and {len(added) - 8} more")
            print(f"  Close them, or record why under `raised.{key}` with a real date, a reason, "
                  f"and a `members` list naming exactly what is being allowed in.")
            failed = True
    for key, unlisted, allowed in understated:
        print(f"{key}: {len(unlisted)} item(s) are live but absent from `allowed.{key}`, so the "
              f"ceiling under-reports the real gap:")
        for v in unlisted[:8]:
            print(f"    ? {v}")
        if len(unlisted) > 8:
            print(f"    … and {len(unlisted) - 8} more")
        failed = True
    for key, removed, allowed in shrank:
        print(f"{key}: {len(removed)} item(s) closed — remove them from `allowed.{key}` so the next "
              f"regression cannot hide under the old list:")
        for v in removed[:8]:
            print(f"    - {v}")
        if len(removed) > 8:
            print(f"    … and {len(removed) - 8} more")
        failed = True

    if failed:
        return 1
    print("every ledger gap is within its allowed set: "
          + ", ".join(f"{k}={len(v)}" for k, v in _flatten(live)))
    return 0


if __name__ == "__main__":
    sys.exit(main())
