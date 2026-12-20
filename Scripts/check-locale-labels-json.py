#!/usr/bin/env python3
"""`docs/locale/ui-labels.json` must match the Swift, and measured provenance may only grow.

Two things, and the second is the one that changes behaviour over time.

**Agreement.** The JSON is a projection of `AXLocalePolicy.swift` for every reader that cannot
import Swift — the live harnesses, this repository's own guards, anything outside the build. A
projection nobody checks is just a fourth copy, and this repository already had three: the Swift,
the alias lists in `Scripts/livekit/evidence.py`, and inline literals in thirteen harnesses.
Regenerate with `Scripts/locale_labels.py --write`.

**The ratchet, in two numbers.** `AXLocalePolicy` says of its own variants list, in comment after
comment, that it "grows when a locale is actually observed, not when one is translated". That was
prose, and prose does not fail. `measured` makes it data.

The first shape of this rule tracked one number, `total - documented`, and an outside review
showed it could be held level while the situation got worse: add an undocumented variant AND
document a different one, and the difference is unchanged. So it tracks two — the total may not
rise and the documented count may not fall, and moving either is a reviewed edit. It also accepted
an EMPTY provenance object as documentation, because only the dictionary's length was read; a
block must now name the locale, the date and the string that was observed.

The floor is deliberately not zero. Turning 251 undocumented variants red in one step is how a
guard gets deleted rather than satisfied; `evidence.py` records the same reasoning for
`visual_assertions_without_a_subject`, counted for a release before it was gated. A ratchet that
only moves one way gets there without a flag day.
"""
import datetime
import importlib.util
import json
import os
import re
import sys
import unicodedata

REPO = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))

# Measured 2026-09-04. Two numbers, because one can be held level while both halves move: adding an
# undocumented variant and documenting a different one leaves `total - documented` unchanged.



def _census_evidence():
    """`Scripts/census_evidence.py`, which reads census evidence whether it is JSON Lines or JSON."""
    spec = importlib.util.spec_from_file_location(
        "census_evidence_for_guard", os.path.join(os.path.dirname(os.path.abspath(__file__)), "census_evidence.py"))
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def _module():
    spec = importlib.util.spec_from_file_location(
        "locale_labels", os.path.join(REPO, "Scripts", "locale_labels.py"))
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


DOCUMENTED_KEYS = ("locale", "date", "observed")
# A real calendar date, not a string shaped like one: `2099-99-99` satisfied the pattern.
def _is_real_date(text):
    try:
        datetime.date.fromisoformat(str(text).strip())
        return True
    except (ValueError, TypeError):
        return False


def _is_documented(block, variant=""):
    """A provenance block is a reading, not a placeholder.

    `{}` counted as documentation while only its length was read. Requiring three non-empty strings
    was the next shape, and an outside review showed `{"locale":"x","date":"x","observed":"x"}`
    satisfying it — a fabricated variant could be attached to junk and the totals would not move.

    So: the date has to be a date, and **`observed` has to contain the variant it documents**. That
    last one is the load-bearing part. A reading of a string you did not read cannot contain it,
    and it is the difference between provenance and three characters.

    What this still cannot check is whether the reading happened at all — someone determined to
    fake it can paste the variant into `observed`. The record it names is where a reviewer looks.

    The containment folds case for the reason `carries` does: `observed` quotes what Logic showed,
    and the product matches a label to it case-insensitively. Held case-sensitively, a label whose
    stored form differs only in case from Logic's — `trackContentExplicit` carries `tracks
    contents`, Logic shows `Tracks contents` — could not be documented at all: the quote has to be
    verbatim (checked below, RAW, against what the record carried), and a verbatim quote does not
    contain the variant. Two rules in this file demanded opposite things about the same string.
    """
    if not isinstance(block, dict):
        return False
    if not all(str(block.get(k) or "").strip() for k in DOCUMENTED_KEYS):
        return False
    if not _is_real_date(block.get("date", "")):
        return False
    return not variant or (unicodedata.normalize("NFC", variant).casefold()
                           in unicodedata.normalize("NFC", str(block.get("observed", ""))).casefold())


OBS = os.environ.get("LPM_OBSERVATIONS_DIR") or os.path.join(REPO, "docs", "observations")


def _record(record_id):
    """The observation record a provenance block names, or None."""
    if not record_id or "/" in str(record_id):
        return None
    path = os.path.join(OBS, f"{record_id}.json")
    try:
        with open(path, encoding="utf-8") as stream:
            doc = json.load(stream)
        return doc if isinstance(doc, dict) and doc.get("id") == record_id else None
    except (OSError, ValueError):
        return None


def _records_module():
    """`Scripts/check-observation-records.py`, for its surface taxonomy.

    The list of legal surfaces is parsed out of `docs/observations/SURFACES.md` there, and a second
    parser here would be a second answer to the same question — the drift this file already learned
    about with the containment sets, which were a name-based guess and wrong for 23 of 31 sets.
    """
    spec = importlib.util.spec_from_file_location(
        "observation_records", os.path.join(REPO, "Scripts", "check-observation-records.py"))
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


# `reason` is REQUIRED, and it is read — by the check below, which refuses a scope without one.
# A scope narrows what may ever back a label, and the case it was built for is a retraction: the
# next person to look has to be able to tell "this was measured to be the wrong element" from "this
# was narrowed by somebody guessing". Prose that only a comment carries is prose the tooling can
# strip; this one is in the ledger with the constraint it explains.
SCOPE_KEYS = ("surfaces", "path_contains", "attribute", "reason")
CONSTRAINING_SCOPE_KEYS = ("surfaces", "path_contains")


def evidence_scope(entry):
    """Where this label's evidence may come from, as the label itself declares it.

    `roles` names a KIND of element and `path_contains` on a provenance block names a place, but
    only after a block exists to carry it — so the constraint that would have refused a bad match
    could only be written once the bad match had been made, and a label whose claim had been
    RETRACTED had nowhere at all to record why. Measured 2026-09-06: `markerListDeleteMenuItem`
    means the Delete in Logic's Marker List window; its claim was withdrawn because the census that
    backed it walks the application menu bar, where `Delete` is the Edit menu's. Running the
    proposer again for two unrelated labels re-added the withdrawn block verbatim and flipped the
    locale back to `measured`, and nothing failed.

    A scope is a fact about the label, so it survives a retraction and both halves of this guard
    read it. Empty or malformed is no scope at all; `scope_problems` refuses those separately
    rather than letting them read as a constraint that is silently doing nothing.
    """
    scope = entry.get("evidence_scope")
    return scope if isinstance(scope, dict) else {}


def _path_fragments(path_contains):
    """The path fragments a sighting must satisfy, normalised from one source or several.

    A sighting can be constrained twice: by the LABEL (`evidence_scope.path_contains` — where this
    label's element lives at all) and by the BLOCK (`path_contains` — which reading backs this one
    variant). Both are requirements, so they are ANDed. Passing only one would have let a block
    carrying its own fragment slip out of its label's scope, which is the hole this exists to close
    reappearing one level down.
    """
    if path_contains is None:
        return ()
    if isinstance(path_contains, str):
        return (path_contains,) if path_contains else ()
    try:
        return tuple(f for f in path_contains if isinstance(f, str) and f)
    except TypeError:
        # Unusable, and already REPORTED by `_bad_path_field` at every site that reads this. The
        # extraction only has to avoid crashing after the problem has been named; it must never be
        # the thing that decides a malformed constraint is acceptable.
        return ()


def _bad_path_field(where, value):
    """A `path_contains` that is present but unusable, named rather than dropped.

    Generalising the single fragment into a tuple made a malformed one FALL OUT — `5` or `["a", 2]`
    used to raise on the `in` comparison, and afterwards it filtered to nothing and imposed no
    constraint at all. A guard whose constraint quietly evaporates on bad input is worse than one
    that crashes: the crash is loud and this is a false green. Found reviewing the change that
    introduced it, before it shipped.
    """
    if isinstance(value, str):
        return [] if value.strip() else [f"{where} is empty — a path constraint that matches every "
                                         f"row constrains nothing"]
    if isinstance(value, (list, tuple)) and value and all(
            isinstance(f, str) and f.strip() for f in value):
        return []
    # `None` lands here deliberately. Every caller asks only when the key is PRESENT, and a key
    # written as `null` is a declaration that reads as a constraint and is one — until it is read,
    # when it becomes nothing. Absent is absent; present-and-null is malformed. Named by review
    # 2026-09-07, which added `"path_contains": null` to a real provenance block and watched the
    # whole guard stay green.
    return [f"{where} must be a non-empty AX-path fragment, or a list of them — {value!r} imposes "
            f"no constraint at all once it is read"]


def scope_problems(name, entry, surfaces):
    """`evidence_scope`, if declared, has to be a constraint that can actually refuse something."""
    if "evidence_scope" not in entry:
        return []
    scope = entry.get("evidence_scope")
    if not isinstance(scope, dict):
        return [f"{name}: `evidence_scope` must be an object naming where this label's evidence "
                f"may come from, not {type(scope).__name__}"]
    unknown = sorted(set(scope) - set(SCOPE_KEYS))
    if unknown:
        return [f"{name}: `evidence_scope` carries unknown key(s) {unknown} — one of {SCOPE_KEYS}. "
                f"A key nothing reads is a constraint that looks declared and refuses nothing"]
    out = []
    # `isinstance`, not the truthiness of `str(...)`. `{"why": "track rail"}` stringifies to a
    # non-empty string, so a dict passed as a reason and the scope was accepted — which also let it
    # through the proposer, whose fail-closed check asks this function. Second review, 2026-09-07.
    if not isinstance(scope.get("reason"), str) or not scope["reason"].strip():
        out.append(f"{name}: `evidence_scope` must carry a `reason` — a scope is how a retracted "
                   f"claim is recorded, and one with no reason cannot be told from a guess")
    allowed = scope.get("surfaces")
    if "surfaces" in scope:
        if not isinstance(allowed, list) or not allowed or not all(
                isinstance(x, str) and x for x in allowed):
            out.append(f"{name}: `evidence_scope.surfaces` must be a non-empty list of surface "
                       f"names from docs/observations/SURFACES.md")
        elif surfaces:
            bad = sorted(x for x in allowed if x not in surfaces)
            if bad:
                out.append(f"{name}: `evidence_scope.surfaces` names {bad}, absent from "
                           f"docs/observations/SURFACES.md — add the row before scoping to it")
    if "path_contains" in scope:
        out += _bad_path_field(f"{name}: `evidence_scope.path_contains` is a fragment that",
                               scope.get("path_contains"))
    if "attribute" in scope and scope["attribute"] not in LABEL_ATTRS:
        out.append(f"{name}: evidence_scope.attribute must name one of {LABEL_ATTRS}")
    if not out and not any(scope.get(k) for k in CONSTRAINING_SCOPE_KEYS):
        # A scope that permits everything is worse than none: it reads, in a diff and to the next
        # reader, as the retraction having been recorded.
        out.append(f"{name}: `evidence_scope` names no {CONSTRAINING_SCOPE_KEYS} — it constrains "
                   f"nothing, while reading as though where this label may be read from had been "
                   f"decided")
    return out



MATCH_MODES = ("exact", "exact_strict", "prefix", "contains", "template")


def swift_prefix(repo=REPO):
    """Delegates to Scripts/locale_labels.py, for the same reason the other two do."""
    return _module().swift_prefix(repo)


def swift_template(repo=REPO):
    """Delegates to Scripts/locale_labels.py, for the same reason the other modes do."""
    return _module().swift_template(repo)


def swift_exact_strict(repo=REPO):
    """Delegates to Scripts/locale_labels.py, for the same reason `swift_containment` does."""
    return _module().swift_exact_strict(repo)


def swift_containment(repo=REPO):
    """Delegates to Scripts/locale_labels.py, which is where the derivation lives.

    Both this guard and the generator need to know which sets the product reads with `containsAny`,
    and a rule with two implementations is a rule that drifts — measured 2026-09-05, when the
    campaign proposer kept its own name-based version and was wrong for 23 of the 31 sets.
    """
    return _module().swift_containment(repo)


_containment = swift_containment()
# The sets the product reads with `.exactStrict`, which does NOT trim the observed text. Derived
# from the Swift for the same reason containment is: a mode written from a guess was wrong for 23
# of 31 sets, and a mode the ledger does not know about is one it cannot hold a claim to.
_exact_strict = swift_exact_strict()
# Three of them are read BOTH ways, at different call sites — `barSliderLabel`, `beatSliderLabel`
# and `transportPlayControl` are matched with `containsAny` in `AXValueExtractors` and with
# `.exactStrict` in `AXLogicProElements+Transport`. So "the mode is a property of the LABEL", which
# this file says twice, is false for them, and it was only visible once the ledger learned the
# second mode.
#
# They declare `contains`, the mode that accepts more. A sighting says a string was on an element;
# seeing it inside a longer value is a real sighting for the containment call site, and demanding
# the stricter form would refuse evidence that is valid for one of the two. What that does NOT do
# is evidence the strict site, and the summary says so rather than leaving it implied — an
# unstated limit is the thing this ledger exists to end.
_both_modes = sorted(_exact_strict & _containment)
_exact_strict = _exact_strict - _containment
# The fourth mode. `.prefix` anchors, so it is STRICTER than containment — a set read both ways
# would have the same ambiguity the three above do, and none is, so the subtraction is a guard
# against a future one rather than a live case.
_prefix = swift_prefix() - _containment
# The fifth mode, `.template` (#904): one MenuPath may use it. It is not prefix and not containment,
# so the ledger must hold the label to the product's own rule.
_template = swift_template()
# Which labels the product still reads, for auditing `retired`. Same derivation site as the
# containment sets, because a rule with two implementations is a rule that drifts.
_ledger = _module()
_live_label_uses = _ledger.swift_label_uses()


def provenance_problems(name, entry):
    """Every way a provenance block can be three strings and a fourth string.

    `_is_documented` catches a block that does not contain the string it claims to document. What
    it cannot catch is a block whose `record` was typed rather than measured — so the record is
    RESOLVED: it must exist, and the locale the block claims must be the locale that record was
    measured in. A provenance that names a Korean record for a Japanese string is not a reading.
    """
    label_mode, out = label_match(name, entry)
    if label_mode is None and entry.get("provenance"):
        return out          # without a declared mode there is no rule to check a sighting under
    for variant, block in (entry.get("provenance") or {}).items():
        if variant not in (entry.get("variants") or []):
            out.append(f"{name}: provenance for {variant!r}, which is not one of its variants")
            continue
        if not _is_documented(block, variant):
            out.append(f"{name}: provenance for {variant!r} lacks a real date, a locale, or an "
                       f"`observed` string containing the variant")
            continue
        rec = _record(block.get("record"))
        if rec is None:
            out.append(f"{name}: provenance for {variant!r} names record {block.get('record')!r}, "
                       f"which is not in docs/observations/")
            continue
        rec_locale = (rec.get("host") or {}).get("locale")
        if rec_locale != block.get("locale"):
            out.append(f"{name}: provenance for {variant!r} claims locale {block.get('locale')!r} "
                       f"but its record was measured in {rec_locale!r}")
            continue
        # The load-bearing check. Resolving the record and matching its locale is referential
        # integrity — a dangling id, a typo. It is not evidence: a fabricated variant could cite any
        # same-locale record and paste itself into `observed`. What makes this a READING is that the
        # record itself saw the string: it has to occur verbatim in the record's raw observations or
        # in a file the record lists as evidence. A record that never saw it cannot be cited for it.
        scope = evidence_scope(entry)
        # WHICH SURFACE the reading came from, before anything about the element. A census is taken
        # of one surface at a time, so "this label is read in the Marker List window" is refuted by
        # a citation of the application-menu-bar census whatever the row inside it looks like.
        allowed_surfaces = scope.get("surfaces")
        if allowed_surfaces and rec.get("surface") not in allowed_surfaces:
            out.append(f"{name}: provenance for {variant!r} cites {block.get('record')!r}, measured "
                       f"on surface {rec.get('surface')!r}, which `evidence_scope.surfaces` does "
                       f"not allow ({allowed_surfaces})")
            continue
        # The block's fragment and the label's are both requirements — see `_path_fragments`.
        if "path_contains" in block:
            out += _bad_path_field(f"{name}: provenance for {variant!r} declares a "
                                   f"`path_contains` that", block.get("path_contains"))
        fragments = (_path_fragments(block.get("path_contains"))
                     + _path_fragments(scope.get("path_contains")))
        role = block.get("role")
        attribute = block.get("attribute")
        # The LABEL's mode, not the block's. A block may still carry one — `label_match` reports it
        # when the two disagree — but the sighting is checked under the label's, so the two halves
        # of this guard can never test the same claim under different rules.
        mode = label_mode
        declared = entry.get("roles") or []
        if not declared:
            out.append(f"{name}: has provenance but declares no `roles` — without the set of AX "
                       f"roles this label may be read on, a sighting of a DIFFERENT element that "
                       f"happens to carry the same string backs it (an `Edit` menu-bar item and an "
                       f"`Edit` menu button are not the same label)")
        elif role not in declared:
            out.append(f"{name}: provenance for {variant!r} was read on a {role}, which is not one "
                       f"of this label's declared roles {declared}")
        if scope.get("attribute", attribute) != attribute:
            out.append(f"{name}: provenance for {variant!r} must use the scoped {scope['attribute']} attribute")
        # #1939: a reading on an attribute the product never compares is not evidence for it. The
        # fr-FR Record control was "measured" from the head of its AXHelp ("Enregistrement   R, …")
        # while the finder reads AXTitle/AXDescription ("Enregistrer"), so the label could not match.
        reads = entry.get("reads")
        if not isinstance(reads, list) or not reads or any(a not in SIGHTING_ATTRS for a in reads):
            out.append(f"{name}: has provenance but `reads` does not list the AX attributes the "
                       f"product compares this label against (from {SIGHTING_ATTRS})")
        elif attribute not in reads:
            out.append(f"{name}: provenance for {variant!r} was read on {attribute!r}, but the product "
                       f"compares this label against {reads} — measure it on the attribute the code reads")
        # A word inside a help sentence is not a label. Against help, containment must land on whole
        # words; the Korean `음소거` inside `…콘텐츠를 음소거하고…` is the shape this refuses.
        if (attribute == "help" and label_mode == "contains"
                and not token_in(str(block.get("observed", "")), variant)):
            out.append(f"{name}: provenance for {variant!r} finds it inside the help text "
                       f"{str(block.get('observed'))[:60]!r} only as part of a word — against help, "
                       f"containment must match whole words")
        if not role or attribute not in SIGHTING_ATTRS:
            out.append(f"{name}: provenance for {variant!r} must name the `role` and the `attribute` "
                       f"it was read from — a string with no element is not a sighting")
        elif (seen := sighting_value(rec, variant, role, attribute, mode,
                                     fragments, allowed_surfaces)) is None:
            where = (" at a path containing " + ", ".join(repr(f) for f in fragments)
                     if fragments else "")
            out.append(f"{name}: provenance for {variant!r} cites {block.get('record')!r}, which has "
                       f"no {role} whose {attribute} carried it{where} — a record that never saw it "
                       f"on that element cannot be cited for it")
        elif str(block.get("observed", "")) != seen:
            # `observed` is a QUOTE of the string Logic carried, and the guard now holds it to
            # that, RAW. Stripping both sides was the gap between the rule this file claims and the
            # rule it applied: a padded quote passed while the record held no such value, and the
            # documentation said "character for character" throughout.
            # Checking only that it CONTAINED the variant let the rest of the field be written
            # freely: a real truncated reading was cited while `observed` claimed the untruncated
            # text nobody had read. Whatever the record holds is what may be quoted.
            out.append(f"{name}: provenance for {variant!r} quotes observed "
                       f"{str(block.get('observed'))!r}, but the {attribute} the cited record "
                       f"actually carried on that {role} was {seen!r}")
        if str(block.get("date")) != str(rec.get("date")):
            out.append(f"{name}: provenance for {variant!r} is dated {block.get('date')!r} but its "
                       f"record was measured {rec.get('date')!r}")
    return out


# The attributes that carry a LABEL — what Logic shows a person, and what a LabelSet matches.
LABEL_ATTRS = ("title", "description", "help", "value")
# `identifier` is an AX identifier: not localised, not a label, and searched only when a block names
# it. Folding it into the label search let a canonical be "seen" because some element's identifier
# happened to equal it, which is a sighting of a different kind of thing.
SIGHTING_ATTRS = LABEL_ATTRS + ("identifier",)

# Subtrees a record uses to state what it EXPECTED, predicted or is arguing against. These are
# element-shaped on purpose — a counterexample has to name a role and an attribute to be legible —
# and that shape let them be cited as sightings. A record saying "this is NOT what we see" backed a
# claim that we do see it. Anything under one of these keys is not searched.
HYPOTHESIS_KEYS = {"expected", "expectation", "counterexample", "counter_example", "hypothesis",
                   "hypothetical", "predicted", "prediction", "proposed", "before", "example",
                   "would_be", "if_broken", "negative_control"}


def _rows(rec):
    """A generated record can cite only its own measured surface. Never walk a summary."""
    rows = _ledger._campaign_records().generated_rows(rec, OBS)
    if rows is not None:
        yield from rows
        return

    # Hand-written observations predate the census and can include nested readings.
    def walk(node):
        if isinstance(node, dict):
            if node.get("role") and any(k in node for k in SIGHTING_ATTRS):
                yield node
            for key, v in node.items():
                if str(key).lower() in HYPOTHESIS_KEYS:
                    continue          # a prediction is not a reading — see HYPOTHESIS_KEYS
                yield from walk(v)
        elif isinstance(node, list):
            for v in node:
                yield from walk(v)

    yield from walk(rec.get("observations") or [])
    for rel in rec.get("evidence") or []:
        # Evidence must live under the evidence directory. `../locale/ui-labels.json` would let a
        # record cite the very file whose claims it is meant to back.
        # realpath, not normpath: `normpath` is lexical, so a symlink UNDER evidence/ pointing
        # anywhere on disk passed a `startswith` test while resolving outside the directory.
        root = os.path.realpath(os.path.join(OBS, "evidence"))
        path = os.path.realpath(os.path.join(OBS, rel))
        if not path.startswith(root + os.sep):
            continue
        try:
            yield from walk(_census_evidence().readings(path))
        except (OSError, ValueError):
            continue


def sighting(rec, text, role=None, attribute=None, mode="exact", path_contains=None,
             surfaces=None):
    """Whether the record contains an element of `role` whose `attribute` carried `text`.

    With no `attribute` named, only the LABEL-bearing ones are searched — never `identifier`, which
    is not a localised label and whose accidental equality with a canonical is not a sighting of it.

    This replaces a substring search over `json.dumps(observations)`, which matched KEY names and
    instrument vocabulary: the variant `input` was satisfied by the key `with_input`, and
    `eventListColumnL`'s canonical `L` by any capital L in any path in any reading. A sighting is a
    row, an attribute on that row, and the value that attribute carried — the same three things a
    caller needs to find the element again.
    """
    return sighting_value(rec, text, role, attribute, mode, path_contains, surfaces) is not None


def _spaced_letter(ch):
    """A letter or digit of a script that separates words with spaces (not Han or kana)."""
    if not ch or not ch.isalnum():
        return False
    name = unicodedata.name(ch, "")
    return not any(s in name for s in ("CJK", "HIRAGANA", "KATAKANA"))


def token_in(value, text):
    """Whether `text` occurs in `value` as whole words, case- and NFC-folded like `carries`.

    A word boundary is needed only where both neighbours are spaced-script letters: Han and kana
    have no spaces, so a CJK label inside a CJK sentence is a token by this rule.
    """
    label = unicodedata.normalize("NFC", text.strip()).casefold()
    subject = unicodedata.normalize("NFC", value).casefold()
    if not label:
        return False
    i = subject.find(label)
    while i != -1:
        left = subject[i - 1] if i > 0 else ""
        right = subject[i + len(label)] if i + len(label) < len(subject) else ""
        if not (_spaced_letter(left) and _spaced_letter(label[0])) and \
                not (_spaced_letter(right) and _spaced_letter(label[-1])):
            return True
        i = subject.find(label, i + 1)
    return False


def carries(value, text, mode):
    """Whether an attribute value counts as carrying `text`, under the product's `mode`.

    THREE modes, because the product has three shapes and a ledger with two certifies claims the
    product refuses. `.exact` trims the observed text before comparing; `.exactStrict` does NOT —
    its own comment says it "preserves the raw `desc == label` semantics" the structural locators
    were written with. Held as one `exact`, a record whose AXGroup description reads
    `" 再生ヘッドの位置 "` satisfied the ledger and failed the comparison the element is actually
    read with. Found by review, 2026-09-05.

    The LABEL side is trimmed in every mode, because `LabelSet.labels` trims each stored string
    before any comparison happens — so a padded label never reaches the product either.

    It existed twice — `sighting` stripped before an exact test and the absence branch did not — so
    a value of `" Create "` was a presence to one and an absence to the other, about the same row.

    CASE-INSENSITIVE, because the product is. Every mode of `AXLocalePolicy.LabelSet` folds case:
    `.exact`/`.exactStrict` compare with `caseInsensitiveCompare`, and `containsAny` searches with
    `.caseInsensitive`. This comparison was case-SENSITIVE, so the guard was STRICTER than the
    thing it audits and refused honest readings — measured 2026-09-05: Logic shows the arrange
    canvas as `Tracks contents`, `trackContentExplicit` carries `tracks contents` (the classifier
    lowercases before looking it up), the product matches, and this returned False. A guard that
    refuses what the product accepts does not report a gap in Logic; it reports a gap in itself,
    and the only way to satisfy it was to write a variant Logic does not show.

    The rule is the one `label_match` already states: the evidence rule must be the product's.

    What this still does NOT fold is internal whitespace. `AccessibilityChannel+Regions` collapses
    runs of whitespace before the lookup, so a Logic string with a double space would match there
    and not here. No measured label needs it, and widening on a hypothetical is how a comparison
    stops describing anything.
    """
    # NFC on both sides, because Swift compares with CANONICAL EQUIVALENCE and Python does not.
    # `String.range(of:options:)` without `.literal` and `caseInsensitiveCompare` both treat NFC and
    # NFD forms of the same text as equal — `evidence.py` records this for `containsAny` in its own
    # words, "Omitting `.literal` keeps Hangul NFC/NFD canonical matching". Python's `==`, `in` and
    # `startswith` are code-point comparisons, so a record carrying decomposed Hangul was refused
    # for a label the product matches. Raised by review, 2026-09-05; the same defect was in the
    # two-mode form before this, and in the folded-case form that shipped before that.
    #
    # This normalises for COMPARISON only. The `observed` quote is still held byte-for-byte against
    # what the record carried, because that is a fidelity check and not a matching rule.
    label = unicodedata.normalize("NFC", text.strip()).casefold()
    subject = unicodedata.normalize("NFC", value).casefold()
    if mode == "exact":
        return subject.strip() == label
    if mode == "exact_strict":
        return subject == label
    if mode == "prefix":
        # ANCHORED, and the candidate is trimmed — `.prefix` takes the same trimming path `.exact`
        # does in `LabelSet.matches`; only `.exactStrict` returns before it.
        return subject.strip().startswith(label)
    if mode == "template":
        # `.template` (#904): the label is a title template with ONE `%@`. The text must start
        # with what precedes it, end with what follows it, and keep a non-blank middle. A label
        # with no single `%@` matches nothing, as in `LabelSet.templateMatches`.
        head, sep, tail = label.partition("%@")
        if not sep or "%@" in tail:
            return False
        s = subject.strip()
        return (len(s) > len(head) + len(tail) and s.startswith(head) and s.endswith(tail)
                and s[len(head):len(s) - len(tail)].strip() != "")
    return label in subject



def _row_in_scope(row, fragments, surfaces):
    """Whether this ROW is somewhere the label's scope allows — asked of the row, not the record.

    A record's `surface` is a claim about the record. `_rows` also walks every file the record
    lists as `evidence`, and a census evidence file holds rows from more than one surface, so a
    record headed `arrange.track_headers` can hand back a menu-bar row. Checking only the header
    let a surface scope be laundered through a shared evidence file — found by review 2026-09-07,
    which cited a real en-US track-header record and got the application menu's `Delete` out of it.

    Census rows carry their own `surface`. A row that does not is not admissible under a scope that
    names surfaces: `surfaces` is opt-in, so this only tightens labels that asked to be tightened,
    and the alternative is a scope that means nothing wherever the rows are hand-written.

    WHAT THIS CANNOT CHECK, and the second review said so plainly: a row's `surface` is
    self-reported. A hand-written evidence file may tag a menu-bar row `arrange.track_headers` and
    this admits it. That is the same class as `observed` being pasted rather than read — the limit
    this file already states for provenance — and the answer is the same: the record it names is
    where a reviewer looks. What the check buys is that the census, which writes almost every row
    here, tags them mechanically.
    """
    # `isinstance`, not `str(...)`. A row whose `path` is the LIST `["AXWindow["]` stringifies to
    # `['AXWindow[']`, which contains the fragment — so a row with no usable path satisfied a path
    # constraint. Round four, 2026-09-07. A row that cannot state where it is cannot satisfy a rule
    # about where it is.
    path = row.get("path")
    if fragments and (not isinstance(path, str) or any(f not in path for f in fragments)):
        return False
    if surfaces and row.get("surface") not in surfaces:
        return False
    return True


def _is_a_locator(where):
    """Whether this string names a place in an AX path, structurally.

    `[Other]` and `[左]` and `[1]` are complete bracketed segments. `AXOutline/AXRow` is two
    complete components. `[`, `/`, `//`, `[]` and `/AX` are none of those: each is a piece of a
    path rather than a part of one, and each selects rows it does not name.
    """
    text = str(where)
    # A segment has CONTENT: `[ ]` is a pair of brackets around nothing. The census also writes
    # `{_NS:108}` for elements Logic gives no name, and those are locators too — refusing them made
    # a real component of a real path unusable (round seven, ko-KR census).
    # `[^\W_]` rather than `\w`: Python counts the underscore as a word character, so `[_]`, `{_}`
    # and `_/_` passed a rule that promises a NAME. Named by review, round eight. It still accepts
    # every localized name — CJK, letters, digits — and `{_NS:108}` keeps its `NS` and its digits.
    named = r"[^\W_]"
    if (re.search(r"\[[^\[\]]*" + named + r"[^\[\]]*\]", text)
            or re.search(r"\{[^{}]*" + named + r"[^{}]*\}", text)):
        return True
    # EVERY component, not two of them. Counting the good ones let `AXWindow/   /AXButton` through
    # on the strength of its first and last, and a blank component is not a path component.
    parts = text.split("/")
    return len(parts) >= 2 and all(p.strip() and re.search(named, p) for p in parts)


def _row_definitely_outside(row, fragments, surfaces):
    """True only when the row is KNOWN to be somewhere the scope excludes.

    `_row_in_scope` answers "may this row back a claim", and its default for a row it cannot place
    is NO. That is right for a presence and wrong for an absence, where every row dropped is a
    presence that stops contradicting the claim. This is the third answer: not "in scope", not
    "unknown", but *demonstrably elsewhere*.

    Two rounds of review live in the difference. Round two showed a false ABSENCE passing because
    untagged rows carrying the string fell outside a `surfaces` scope. Round three showed the
    over-correction: a record with two same-path, same-role rows, one tagged with the scope's
    surface and one tagged with another, made an honest absence unprovable — the contradicting row
    was explicitly somewhere the claim was not about, and no narrower `coverage_absent` could
    separate them, because only `surface` differed.
    """
    path = row.get("path")
    # A row whose path is unusable is UNKNOWN, never "definitely outside" — the asymmetry is the
    # whole point of this predicate, and reading a list's repr as a path would break it in the
    # dangerous direction.
    if fragments and isinstance(path, str) and any(f not in path for f in fragments):
        return True
    surface = row.get("surface")
    if surfaces and isinstance(surface, str) and surface not in surfaces:
        return True
    return False


def sighting_value(rec, text, role=None, attribute=None, mode="exact", path_contains=None,
                   surfaces=None):
    """The value the matching attribute actually carried, or None.

    Returning the value rather than a bool is what lets a caller check that a provenance block's
    `observed` is a QUOTE. Before this, `observed` was checked only for containing the variant, so
    a real record could be cited while `observed` carried arbitrary extra text nobody ever read.
    """
    if not text:
        return None
    for row in _rows(rec):
        if role and row.get("role") != role:
            continue
        # WHERE, when the block says where. `roles` distinguishes KINDS of element and says nothing
        # about WHICH — Logic puts an `AXMenuButton` labelled `Edit` in the arrange window, in the
        # mixer AND in the Marker List. Measured 2026-09-05: four labels had a sighting satisfying
        # every rule this guard had — string, role, attribute, locale, real record — and all four
        # were the wrong element, because the label meant a container the sighting was not in.
        if not _row_in_scope(row, _path_fragments(path_contains), surfaces):
            continue
        for attr in ([attribute] if attribute else LABEL_ATTRS):
            value = row.get(attr)
            if not isinstance(value, str):
                continue
            if carries(value, text, mode):
                return value
    return None


def label_match(name, entry):
    """The match mode for a LABEL, as declared — and the problems with declaring it that way.

    The mode is a property of the label, not of one variant's block: whether Logic's string EQUALS
    this label or merely CONTAINS it is the same question for every locale. It lived only on
    provenance blocks, so `coverage_problems` had nothing to read and derived its own answer from
    the Swift — and for the 9 labels the Swift cannot speak about, the two halves of this guard
    disagreed about the same label. `undoMenuItemPrefix` is the clearest: Logic shows
    "Undo <action>", the proposer matched by containment and was right, and coverage demanded
    equality and refused it.

    Returns (mode, problems). `mode` is None when it cannot be trusted.
    """
    out = []
    mode = entry.get("match")
    if mode not in MATCH_MODES:
        return None, [f"{name}: declares no `match` — one of {MATCH_MODES}. Whether Logic's string "
                      f"EQUALS this label or CONTAINS it decides what counts as having seen it, and "
                      f"it is a property of the label rather than of one variant"]
    if name in _containment and mode != "contains":
        out.append(f"{name}: declares match {mode!r}, but the product reads this set with "
                   f"`containsAny` — the evidence rule must be the product's")
    if name in _prefix and mode != "prefix":
        out.append(f"{name}: declares match {mode!r}, but the product reads this set with "
                   f"`.prefix`, which ANCHORS — the evidence rule must be the product's, and "
                   f"`contains` accepts a sighting mid-value that it refuses")
    if name in _template and mode != "template":
        out.append(f"{name}: declares match {mode!r}, but the product reads this set with "
                   f"`.template`, which needs both the text before and the text after the `%@` — "
                   f"the evidence rule must be the product's")
    if name in _exact_strict and mode != "exact_strict":
        out.append(f"{name}: declares match {mode!r}, but the product reads this set with "
                   f"`.exactStrict`, which does not trim the observed text — the evidence rule "
                   f"must be the product's, and `exact` accepts padded readings it refuses")
    for variant, block in (entry.get("provenance") or {}).items():
        if block.get("match") not in (None, mode):
            out.append(f"{name}: provenance for {variant!r} declares match "
                       f"{block.get('match')!r} while the label declares {mode!r} — one label, one "
                       f"rule, or the two halves of this guard test different things")
    return mode, out


def coverage_problems(name, entry, locales, values):
    """`coverage` must name every supported locale, use only the three values, and be backed.

    `measured` means a record in that locale observed the surface this label lives on and its
    observations contain one of the label's strings — a variant with provenance, or the canonical.
    `identifier` means a record in that locale observed the identifier the label is addressed by.
    Both resolve `coverage_records[locale]`; a claim without a record that saw it is refused, so a
    `measured` cannot be typed any more than a variant's provenance can.
    """
    mode, out = label_match(name, entry)
    cov = entry.get("coverage")
    if not isinstance(cov, dict):
        return out + [f"{name}: coverage is missing — every label declares what is known per locale"]
    if mode is None and any(v in ("measured", "identifier") for v in cov.values()):
        return out
    if set(cov) != set(locales):
        out.append(f"{name}: coverage names {sorted(cov)}, expected exactly {sorted(locales)}")
    present_in = {str((b or {}).get("locale")) for b in (entry.get("provenance") or {}).values()}
    cites = entry.get("coverage_records") or {}
    strings = [entry.get("canonical") or ""] + list(entry.get("variants") or [])
    for loc, state in cov.items():
        if state not in values:
            out.append(f"{name}: coverage[{loc}] is {state!r}, not one of {values}")
            continue
        if state == "retired":
            reason = str(((entry.get("retired") or {}).get("reason")) or "").strip()
            if not reason:
                out.append(f"{name}: coverage[{loc}] is 'retired' but the label names no "
                           f"`retired.reason` — a label excused from measurement says why")
            elif name in _live_label_uses:
                out.append(f"{name}: coverage[{loc}] is 'retired', but `AXLocalePolicy.{name}` is "
                           f"still read in Sources/. A label the product uses is not retired, and "
                           f"retiring it drops a real gap out of every ceiling without a raise")
            continue
        if state == "unmeasured":
            if loc in present_in:
                out.append(f"{name}: coverage[{loc}] is 'unmeasured' but a variant with provenance in "
                           f"{loc} exists — it is measured, and the projection derives that")
            continue
        if loc in present_in and state == "measured":
            continue          # derived from a variant's provenance, which was already checked
        if state == "derived":
            # `derived` is not a claim of MEASUREMENT and needs no reading behind it. Its evidence
            # is Apple's own corpus: the string is in `docs/canon/absence/` for that locale, which
            # is what `locale_labels.py` consults to write the state at all. Asking for an
            # observation record here would ask somebody to run a Spanish Logic to confirm a value
            # Apple ships in Spanish -- the exact cost the canon axis exists to remove.
            continue
        rec = _record(cites.get(loc))
        if rec is None:
            out.append(f"{name}: coverage[{loc}] is {state!r} with no record under "
                       f"coverage_records[{loc}] — a claim of measurement needs the reading behind it")
            continue
        if (rec.get("host") or {}).get("locale") != loc:
            out.append(f"{name}: coverage_records[{loc}] names a record measured in "
                       f"{(rec.get('host') or {}).get('locale')!r}, not {loc}")
            continue
        # The coverage half of the scope check in `provenance_problems`, and here for the reason
        # `coverage_paths` exists: of the four claims on 2026-09-05 that satisfied every rule and
        # were still the wrong element, two were coverage. A constraint enforced on one half only
        # leaves the other able to make the same mistake in the same file.
        scope = evidence_scope(entry)
        if loc in (entry.get("coverage_paths") or {}):
            out += _bad_path_field(f"{name}: coverage_paths[{loc}] is a `path_contains` that",
                                   (entry.get("coverage_paths") or {}).get(loc))
        locale_path = _path_fragments((entry.get("coverage_paths") or {}).get(loc))
        fragments = locale_path + _path_fragments(scope.get("path_contains"))
        allowed_surfaces = scope.get("surfaces")
        if allowed_surfaces and rec.get("surface") not in allowed_surfaces:
            out.append(f"{name}: coverage_records[{loc}] names a record measured on surface "
                       f"{rec.get('surface')!r}, which `evidence_scope.surfaces` does not allow "
                       f"({allowed_surfaces})")
            continue
        role = (entry.get("coverage_roles") or {}).get(loc)
        declared = entry.get("roles") or []
        if not role:
            out.append(f"{name}: coverage[{loc}] is {state!r} but names no role under "
                       f"coverage_roles[{loc}] — `Edit` on a menu bar is not `Edit` on a toolbar "
                       f"button, and without the role any record showing either backs both")
        elif not declared:
            out.append(f"{name}: coverage[{loc}] is {state!r} but the label declares no `roles`")
        elif role not in declared:
            out.append(f"{name}: coverage[{loc}] cites a {role}, which is not one of this label's "
                       f"declared roles {declared}")
        elif state == "measured" and (entry.get("coverage_absent") or {}).get(loc) is not None:
            # MEASURED ABSENCE. The ADR always said "this element is unlabelled" was a `measured`
            # whose record says so, but the guard required a sighting CARRYING one of the label's
            # strings — a predicate a record proving absence can never satisfy. So the document
            # promised a state that could not be expressed, and "we looked and Logic shows none of
            # these" collapsed back into "nobody has looked".
            #
            # Both halves are mechanical: the element must have been SEEN (a row of the declared
            # role is in the record) and it must have shown NONE of the strings (no row of that role
            # carries one). Absence claimed about an element nobody found is still refused.
            # The element, not just its ROLE. `true` accepted any row of the declared role
            # anywhere in the cited record, so a mixer reading stood in for a Cancel button nobody
            # had looked at — the record was real, the role matched, and the claim was unrelated to
            # both. `coverage_absent[locale]` is now a fragment of the AX path, which makes the
            # claim something a reader can go and check.
            where = (entry.get("coverage_absent") or {}).get(loc)
            if not isinstance(where, str) or not where.strip():
                out.append(f"{name}: coverage_absent[{loc}] must name the ELEMENT the absence is "
                           f"about — a fragment of its AX path. `true` let any row of this role "
                           f"stand for one nobody looked at")
                continue
            # A DELIMITER is not a locator either, and neither is a fragment of one. Asking for a
            # `/` or a `[` let `"["` through, which matches every bracketed path in the record —
            # `seen` accepted an unrelated `Paste` item and the guard certified an absence nobody
            # had located (round five). Counting word characters instead was wrong in BOTH
            # directions: `/AX` passed and selected the same unrelated row, while the real censuses
            # contain `AXMenuItem[左]` and `AXMenuBarItem[1]`, whose named segments are one
            # character long (round six).
            #
            # So the test is STRUCTURAL, on complete path components rather than on characters: a
            # locator names at least one whole bracketed segment, or at least two whole
            # `/`-separated components. Both are things a path HAS; neither is something a fragment
            # of punctuation can imitate, and neither cares how long a localized name is.
            if not _is_a_locator(where):
                # A bare substring is not a locator. `"AX"` selects every row of the role and the
                # claim collapses back to the one this rule replaced. Requiring the shape of a path
                # — a separator or a named segment, both of which the census writes — refuses that
                # without capping how many rows a genuine path may select, which is what would make
                # an honest claim about identical siblings inexpressible.
                out.append(f"{name}: coverage_absent[{loc}] is {where!r}, which is a substring "
                           f"rather than a path — it must contain `/` or `[` AND a named segment, "
                           f"or it identifies nothing and any row of this role satisfies it")
                continue
            # The label's scope, on BOTH sides of this branch. It selects rows itself rather than
            # calling `sighting`, so adding the scope only where `sighting` is called left measured
            # ABSENCE and `identifier` coverage exempt from it — the same "fixed one half" shape
            # this file already carries a comment about, found by review 2026-09-07 with a real
            # `path_contains: "AXWindow["` declaration and a citation of the application menu.
            # `seen` and `carrying` ask OPPOSITE questions, so they cannot be narrowed the same
            # way. Narrowing `seen` is conservative: fewer rows means the element is harder to claim
            # as found. Narrowing `carrying` is the reverse — every row it drops is a presence that
            # stops contradicting the absence — and the second review of this fix built exactly
            # that: an untagged inline row carrying `Delete` fell outside a `surfaces` scope, a
            # tagged row carrying `Paste` satisfied `seen`, and a FALSE absence passed.
            #
            # So `carrying` keeps every row it cannot PLACE — an untagged row might be the
            # element — and drops only the ones demonstrably somewhere else. Refusing those too was
            # the over-correction round three found: it made an honest absence unprovable whenever a
            # record held a same-path, same-role row from another surface.
            # A row with no usable PATH is not located anywhere, so `where in path` drops it —
            # before the tri-state can say whether it is elsewhere. Round four built the false
            # absence that follows: an untagged, pathless row carrying the string vanished from the
            # comparison entirely while a tagged row supplied `seen`. Unlocatable is `unknown`, and
            # unknown counts as a possible presence here for the same reason untagged does.
            def _at_element(r):
                if r.get("role") != role:
                    return False
                path = r.get("path")
                if isinstance(path, str) and where not in path:
                    return False
                return not _row_definitely_outside(
                    r, fragments, allowed_surfaces)

            at_the_element = [r for r in _rows(rec) if _at_element(r)]
            # `seen` keeps the strict reading: the element has to have been FOUND, and a row that
            # cannot say where it is has not found anything.
            seen = [r for r in at_the_element
                    if isinstance(r.get("path"), str) and where in r["path"]
                    and _row_in_scope(r, fragments,
                                      allowed_surfaces)]
            # Compared the way `sighting` compares, or the two disagree about the same pair:
            # positive sightings strip before an exact test, so `" Create "` counted as a presence
            # there and as an absence here. One rule.
            carrying = [v for t in strings if t
                        for r in at_the_element
                        for v in (r.get(a) for a in LABEL_ATTRS)
                        if isinstance(v, str) and carries(v, t, mode)]
            if not seen:
                scoped_note = ""
                if scope.get("path_contains") or allowed_surfaces:
                    scoped_note = (f" within this label's `evidence_scope` "
                                   f"({scope.get('path_contains') or allowed_surfaces!r})")
                if locale_path:
                    scoped_note += f" within coverage_paths[{loc}] {locale_path!r}"
                out.append(f"{name}: coverage[{loc}] claims measured ABSENCE citing "
                           f"{cites.get(loc)!r}, which contains no {role} whose path carries "
                           f"{where!r}{scoped_note} — absence is a reading of an element that was "
                           f"found, not of one nobody located")
            elif carrying:
                out.append(f"{name}: coverage[{loc}] claims measured ABSENCE, but its record shows "
                           f"a {role} carrying {carrying[0]!r} — that is a presence")
        elif state == "measured":
            # The ATTRIBUTE too, exactly as provenance requires. Without it a string found in ANY
            # attribute backed the claim, and some labels say in their own rationale which attribute
            # is authoritative — `pluginWindowViewSwitcher` records that AXDescription is the
            # readback and AXTitle is not, then accepted a title match as measurement.
            attr = (entry.get("coverage_attributes") or {}).get(loc)
            if attr not in LABEL_ATTRS:
                out.append(f"{name}: coverage[{loc}] is 'measured' but names no readable attribute "
                           f"under coverage_attributes[{loc}] — one of {LABEL_ATTRS}. Which "
                           f"attribute carried the string is part of the reading, not a detail")
            elif scope.get("attribute", attr) != attr:
                out.append(f"{name}: coverage[{loc}] must use the scoped {scope['attribute']} attribute")
            elif not any(sighting(rec, t, role, attr, mode,
                                  fragments,
                                  allowed_surfaces)
                         for t in strings if t):
                # `coverage_paths[locale]` is the coverage half of provenance's `path_contains`, and
                # it exists for the same measured reason. THREE claims on this branch's base cited a
                # real record with the right role and the right attribute about the wrong element,
                # and two of them were coverage rather than provenance — so fixing only the
                # provenance half would have left the other one able to make the same mistake, in
                # the same file, the next time somebody looked.
                where = fragments
                out.append(f"{name}: coverage[{loc}] is 'measured' citing {cites.get(loc)!r}, which "
                           f"has no {role} whose {attr} carried any of this label's strings"
                           + (" at a path containing " + ", ".join(repr(f) for f in where)
                              if where else ""))
        elif state == "identifier":
            ident = (entry.get("coverage_identifiers") or {}).get(loc)
            if not ident:
                out.append(f"{name}: coverage[{loc}] is 'identifier' but names no AXIdentifier under "
                           f"coverage_identifiers[{loc}] — the claim is that an identifier was seen")
            elif not sighting(rec, ident, role, "identifier", "exact",
                              fragments, allowed_surfaces):
                out.append(f"{name}: coverage[{loc}] is 'identifier' citing {cites.get(loc)!r}, "
                           f"which has no {role} whose identifier is {ident!r}"
                           + (f" within coverage_paths[{loc}] {locale_path!r}" if locale_path else "")
                           + (" within this label's `evidence_scope`"
                              if scope.get("path_contains") or allowed_surfaces else ""))
    return out


def main():
    labels = _module()
    on_disk = labels.load_json()
    if not on_disk.get("labels"):
        print("docs/locale/ui-labels.json is missing or unreadable — run Scripts/locale_labels.py --write")
        return 1

    # Bytes first, then claims. A projection is exactly what the generator renders: the JSON carries a
    # declared `logic`, per-locale `currency` counts and every digest, and a hand edit to any of them
    # has to be red even where no label changed.
    unbound = []
    generated = labels.build(existing=on_disk, unbound=unbound)
    expected = generated["labels"]
    try:
        with open(labels.JSON_PATH, encoding="utf-8", newline="") as handle:
            raw = handle.read()
    except OSError:
        raw = ""
    if raw != labels.render(generated) and on_disk["labels"] == expected:
        print("docs/locale/ui-labels.json is not byte-identical to what Scripts/locale_labels.py "
              "generates (top-level fields, ordering or whitespace differ).\n"
              "\n  Regenerate: Scripts/locale_labels.py --write")
        return 1
    if on_disk["labels"] != expected:
        only_json = sorted(set(on_disk["labels"]) - set(expected))
        only_swift = sorted(set(expected) - set(on_disk["labels"]))
        changed = sorted(n for n in set(expected) & set(on_disk["labels"])
                         if on_disk["labels"][n] != expected[n])
        print("docs/locale/ui-labels.json disagrees with AXLocalePolicy.swift:")
        for name in only_swift[:8]:
            print(f"  in Swift, absent from the JSON:  {name}")
        for name in only_json[:8]:
            print(f"  in the JSON, absent from Swift:  {name}")
        for name in changed[:8]:
            print(f"  differs:                         {name}")
        print("\n  Regenerate: Scripts/locale_labels.py --write")
        return 1

    locales = tuple(on_disk.get("supported_locales") or ())
    values = tuple(on_disk.get("coverage_values") or ())
    problems = []
    if on_disk.get("schema") != labels.SCHEMA:
        problems.append(f"schema is {on_disk.get('schema')!r}; this guard reads schema "
                        f"{labels.SCHEMA} — regenerate")
    # THE VERSION AXIS. Every measured cell is bound to a record that exists, whose locale, Logic
    # version and build match the cell and whose bytes (and evidence) hash to the digest the cell
    # carries. Missing, unreadable or changed is a failure, never a quiet demotion.
    problems += [f"unbound: {line}" for line in unbound]
    problems += [f"unbound: {line}" for line in labels.binding_report(on_disk)]
    problems += [f"restated: {line}" for line in labels.restatement_problems()]
    if not locales or not values:
        problems.append("supported_locales / coverage_values missing — regenerate")
    surfaces = _records_module().known_surfaces()
    for name, entry in sorted(on_disk["labels"].items()):
        problems += labels.derived_problems(name, entry)
        problems += scope_problems(name, entry, surfaces)
        problems += provenance_problems(name, entry)
        if locales and values:
            problems += coverage_problems(name, entry, locales, values)
    if problems:
        print("docs/locale/ui-labels.json carries claims its evidence does not support:")
        for line in problems[:20]:
            print(f"  {line}")
        if len(problems) > 20:
            print(f"  … and {len(problems) - 20} more")
        return 1

    documented = sum(len(e.get("provenance") or {}) for e in on_disk["labels"].values())
    total = sum(len(e.get("variants") or []) for e in on_disk["labels"].values())
    print(f"{len(on_disk['labels'])} labels agree with the Swift; {documented} of {total} variants "
          f"trace to a record; coverage declared for {len(locales)} locales "
          f"(ceilings: Scripts/check-observation-ratchets.py)")
    if _both_modes:
        # Said every run, not written once in a comment. These are the labels whose evidence is
        # weaker than one of their call sites requires, and the number is the size of that gap.
        print(f"   {len(_both_modes)} label(s) the product reads BOTH by containment and with "
              f"`.exactStrict`, so their evidence is held to the looser of the two and does not "
              f"establish the strict site: {', '.join(_both_modes)}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
